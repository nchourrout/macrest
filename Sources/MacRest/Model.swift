import AppKit
import Foundation
import MacRestCore
import Observation
import os

/// The panes of the main window. Lives on the model so the menu bar panel can
/// open the window on a given one (Restore… opens Browse).
enum Pane: String, CaseIterable, Identifiable {
    case activity = "Activity", browse = "Browse", schedule = "Schedule", folders = "Folders", storage = "Storage"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .activity: "clock.arrow.circlepath"
        case .browse: "folder.badge.gearshape"
        case .schedule: "calendar"
        case .folders: "folder"
        case .storage: "externaldrive.connected.to.line.below"
        }
    }
}

/// The app's state: Backrest's config with the edits being made to it, the
/// oplog and the verdict drawn from it, and the snapshot being browsed. One
/// instance for the app's lifetime, because the menu bar icon needs the
/// verdict whether or not the window is open.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    /// Kept across launches: the window reopens where it was left.
    var pane: Pane? = Pane(rawValue: UserDefaults.standard.string(forKey: paneKey) ?? "") ?? .activity {
        didSet { UserDefaults.standard.set(pane?.rawValue, forKey: Self.paneKey) }
    }
    private static let paneKey = "pane"

    /// The whole document, as Backrest last returned it.
    private(set) var config: JSONValue?
    private(set) var savedPlan: PlanSettings?
    private(set) var savedRepo: RepoSettings?
    var plan: PlanSettings?
    var repo: RepoSettings?

    private(set) var flows: [ActivityFlow] = []
    private(set) var scheduled: [BackrestOperation] = []
    private(set) var overview: Overview?
    private(set) var stats: (BackrestOperation.Stats, Date)?
    private(set) var loadError: String?
    private(set) var actionError: String? {
        didSet { if let actionError, actionError != oldValue { Announce.post(actionError) } }
    }
    private(set) var saving = false
    private(set) var loadedOnce = false
    /// What was just sent: the poll runs fast until the oplog shows it, or
    /// for 20 s at most, and each button waits on its own kind only.
    private var sent = SentRequests()
    var starting: Bool { sent.any(now: Date()) }
    func isBusy(_ kind: BackrestOperation.Kind) -> Bool { sent.isBusy(kind, flows: flows, now: Date()) }

    /// Bumped to ask for the window from outside a view: `openWindow` exists
    /// only in a view's environment, so the menu bar label carries it out.
    var windowRequests = 0

    /// The window is on screen: poll faster, and the app takes a Dock icon so
    /// it can be reached with Cmd-Tab.
    var windowVisible = false {
        didSet {
            guard windowVisible != oldValue else { return }
            AppDelegate.updateActivationPolicy()
            if windowVisible { wake() }
        }
    }

    /// The menu bar panel is open: it shows progress too, and should not
    /// show a reading up to a minute old.
    var panelVisible = false {
        didSet {
            panelOpenedAt = panelVisible ? Date() : nil
            if panelVisible, !oldValue { wake() }
        }
    }
    /// A panel close SwiftUI failed to report would otherwise keep 2 s reads
    /// going for hours: an open panel counts for 10 minutes at most.
    @ObservationIgnored private var panelOpenedAt: Date?
    private var panelSeen: Bool { panelOpenedAt.map { Date().timeIntervalSince($0) < 600 } ?? false }

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?

    var isDirty: Bool { plan != savedPlan || repo != savedRepo }
    /// Backrest answers but has no repository or plan yet: the setup shows.
    var needsSetup: Bool { config.map(SetupDefaults.needsSetup) ?? false }
    var problems: [String] { (plan?.problems ?? []) + (repo?.problems ?? []) }
    var runningBackup: ActivityFlow? { flows.first { $0.isActive && $0.primary.kind == .backup } }
    var runningAnything: Bool { flows.contains { $0.isActive } }
    /// One rule for the toolbar, the Backup menu and the panel.
    var canBackUp: Bool { savedPlan != nil && runningBackup == nil && !isBusy(.backup) }

    // MARK: Polling

    /// Fast while something runs, so progress moves; every 15 s while the
    /// window is open; once a minute for the menu bar alone.
    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            await self?.reload()
            while !Task.isCancelled, let self {
                // Progress is only worth 2 s reads while someone can see it:
                // with nothing open, a running backup is read every 30 s,
                // enough for the menu bar glyph to follow.
                let seen = windowVisible || panelSeen
                let busy = runningAnything || starting || measuring
                let interval: Duration = busy ? (seen ? .seconds(2) : .seconds(30)) : windowVisible ? .seconds(15) : .seconds(60)
                let nap = Task<Void, Never> { _ = try? await Task.sleep(for: interval, tolerance: interval / 10) }
                sleeper = nap
                await nap.value
                // A first config read that failed (engine still starting)
                // leaves the panes empty: keep trying it.
                if config == nil { await reload() } else { await refreshActivity() }
            }
        }
    }

    /// Cuts the current wait short: the window opened, or an action was sent.
    private func wake() { sleeper?.cancel() }

    func reload() async {
        do {
            let config = try await BackrestClient.getConfig()
            adopt(config, rebasingOn: isDirty ? savedSettings : nil)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        await refreshActivity()
        loadedOnce = true
    }

    /// Bumped by each refresh: a slower, older read that lands after a newer
    /// one is dropped instead of putting the pre-action state back.
    @ObservationIgnored private var refreshGeneration = 0

    /// Returns false when a newer refresh overtook this one and its result
    /// was dropped.
    @discardableResult
    func refreshActivity() async -> Bool {
        refreshGeneration += 1
        let generation = refreshGeneration
        let read: Result<[BackrestOperation], Error>
        // The first read goes further back, for the history alone.
        let deep = !historySeeded
        do { read = .success(try await BackrestClient.operations(lastN: deep ? 5000 : Self.logLength)) } catch { read = .failure(error) }
        guard generation == refreshGeneration else { return false }
        do {
            let all = try read.get()
            let now = Date()
            remember(all, now: now)
            let ops = (deep ? Array(all.sorted { $0.id < $1.id }.suffix(Self.logLength)) : all)
                .filter { !Lookups.isLookup($0, previewRoot: QuickLookCache.root.path) }
            let grouped = Activity.flows(ops, now: now)
            flows = grouped.flows
            scheduled = grouped.scheduled
            if let latest = Activity.latestStats(ops) {
                stats = latest
                rememberStats(latest)
            } else if stats == nil {
                stats = rememberedStats()
            }
            // A size check that failed (storage offline) ends the wait too,
            // and says why rather than fall back to an old figure in silence.
            if let since = measuringSince, let run = Activity.sizeCheck(after: since, in: ops) {
                measuringSince = nil
                measureError = run.outcome.severity == .error ? (run.reason ?? "see Activity") : nil
                measureFailedAt = measureError == nil ? nil : run.finishedAt
            }
            // A later size check that worked makes the failure history.
            if let failedAt = measureFailedAt, let at = stats?.1, at > failedAt {
                measureError = nil
                measureFailedAt = nil
            }
            overview = Overview.make(flows: flows, scheduled: scheduled, now: now, unlockedAt: unlockedAt, history: history)
            // A backup or cleanup finished since the list was read: the
            // timeline and the search scope follow, once the whole flow
            // (backup, then its cleanup) is done and someone can see it.
            oplogStamp = Activity.backupListStamp(ops)
            if snapshotsRead, !snapshotsLoading, windowVisible, !runningAnything, oplogStamp != snapshotsStamp {
                Task { await loadSnapshots(force: true) }
            }
            sent.settle(ops, now: now)
            if loadError != nil, config != nil { loadError = nil }
            await EngineService.shared.answered()
            await requireLogin()
        } catch {
            loadError = error.localizedDescription
            overview = nil
            if error is LoginRefused { EngineService.shared.refused() }
        }
        return true
    }

    /// How much of the log Activity shows and each poll reads.
    private static let logLength = 400

    // MARK: History

    /// Finished runs Backrest's log no longer holds, kept across launches.
    private var history: RunHistory?
    @ObservationIgnored private var historySeeded = false
    private static let historyKey = "runHistory"

    private func remember(_ ops: [BackrestOperation], now: Date) {
        guard let uri = savedRepo?.uri else { return }
        // A demo Backrest shares the defaults: its runs stay in memory.
        let persists = !Links.usesExternalBackrest
        if history == nil, persists, let data = UserDefaults.standard.data(forKey: Self.historyKey) {
            history = try? JSONDecoder().decode(RunHistory.self, from: data)
        }
        var h = history.flatMap { $0.storage == uri ? $0 : nil } ?? RunHistory(storage: uri)
        h.record(ops, now: now)
        historySeeded = true
        guard h != history else { return }
        history = h
        if persists, let data = try? JSONEncoder().encode(h) { UserDefaults.standard.set(data, forKey: Self.historyKey) }
    }

    /// The last finished run of a kind, remembered when the log dropped it.
    func lastFinished(_ kind: BackrestOperation.Kind) -> BackrestOperation? {
        Activity.lastFinished(kind, in: flows) ?? history?.lastFinished(kind)
    }

    // MARK: Config

    private var savedSettings: (PlanSettings, RepoSettings)? {
        guard let savedPlan, let savedRepo else { return nil }
        return (savedPlan, savedRepo)
    }

    /// A fresh config replaces the saved baseline. With `base`, the settings
    /// the edits on screen started from, those edits are carried onto it:
    /// what was edited is kept, and what changed elsewhere meanwhile (the web
    /// UI) comes in rather than being written back over on the next save.
    private func adopt(_ config: JSONValue, rebasingOn base: (PlanSettings, RepoSettings)?) {
        self.config = config
        guard let (p, r) = BackrestConfig.read(config) else {
            savedPlan = nil
            savedRepo = nil
            plan = nil
            repo = nil
            return
        }
        savedPlan = p
        savedRepo = r
        if let base, let plan, let repo, plan != base.0 || repo != base.1 {
            // Removed or renamed elsewhere: nothing to carry the edits onto,
            // so they stay as they are and the save says why it fails.
            if plan.id == p.id, repo.id == r.id,
               let (mp, mr) = BackrestConfig.read(BackrestConfig.applied(plan, repo, to: config, base: base)) {
                self.plan = mp
                self.repo = mr
            }
        } else {
            plan = p
            repo = r
        }
    }

    func revert() {
        plan = savedPlan
        repo = savedRepo
    }

    func save() async {
        guard let config, let plan, let repo, problems.isEmpty else { return }
        saving = true
        defer { saving = false }
        let base = savedSettings
        do {
            let saved = try await BackrestClient.setConfig(BackrestConfig.applied(plan, repo, to: config, base: base))
            // Anything edited while the save was under way stays an edit.
            adopt(saved, rebasingOn: (plan, repo))
            actionError = nil
        } catch {
            // Most likely a modno mismatch: the config changed since it was
            // read. Reload the baseline but keep the edits, so saving again
            // applies them on top of the new version.
            actionError = "Not saved: \(error.localizedDescription). Your changes are kept: click Save to try again."
            if let fresh = try? await BackrestClient.getConfig() { adopt(fresh, rebasingOn: base) }
        }
    }

    // MARK: Login

    /// Tried once per launch: a refusal would only repeat at every poll.
    @ObservationIgnored private var loginTried = false
    @ObservationIgnored private var settingUp = false

    /// Turns Backrest's login on for the engine MacRest runs (see
    /// `EngineLogin`), once, while nothing runs and nothing else is writing
    /// the config. One started elsewhere is its owner's to configure.
    private func requireLogin() async {
        guard !loginTried, let config, EngineLogin.isOpen(config), EngineService.shared.state == .running,
              !Links.usesExternalBackrest, !runningAnything, !starting, !saving, !unlocking, !settingUp else { return }
        loginTried = true
        saving = true
        defer { saving = false }
        let base = savedSettings
        do {
            let login = LoginStore.current ?? EngineLogin()
            let hash = try await BackrestClient.hashPassword(login.password)
            // Kept before it is needed: Backrest ignores it until the save.
            try LoginStore.save(login)
            let fresh = try await BackrestClient.getConfig()
            adopt(try await BackrestClient.setConfig(EngineLogin.enabled(fresh, hash: hash)), rebasingOn: base)
        } catch {
            // Backups are not affected: it stays open until the next launch.
            Logger(subsystem: "com.nchourrout.macrest", category: "engine")
                .error("turning the login on failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Setup

    struct SetupRequest {
        var uri: String
        var password: String
        var env: [String] = []
        var flags: [String] = []
        var instance: String
        var paths: [String]
        var everyHours: Int
        var autoUnlock: Bool
    }

    /// Backrest refuses to touch a repository, even to probe one, until it
    /// has an instance name, so the setup names the Mac before testing. The
    /// name labels nothing until a repository exists, so until then it
    /// follows the setup field: a Test Connection does not settle it.
    @discardableResult
    func ensureInstance(_ name: String) async throws -> JSONValue {
        var config = try await BackrestClient.getConfig()
        let name = name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, config["instance"]?.string != name, !SetupDefaults.instanceSettled(config) {
            config["instance"] = .string(name)
            config = try await BackrestClient.setConfig(config)
            self.config = config
        }
        return config
    }

    /// Creates or connects the repository, adds the plan, and starts the
    /// first backup. Each step re-reads the config, since Backrest bumps its
    /// modno on every write.
    func setUp(_ r: SetupRequest) async throws {
        settingUp = true
        defer { settingUp = false }
        var config = try await ensureInstance(r.instance)
        let repoID = "main", planID = "home"
        config = try await BackrestClient.addRepo(SetupDefaults.repo(id: repoID, uri: r.uri, password: r.password,
                                                                    env: r.env, flags: r.flags, autoUnlock: r.autoUnlock))
        // The storage exists with this password from here on, whatever
        // happens to the plan: keep the copy now.
        Keychain.save(password: r.password, account: r.uri)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var plans = config["plans"]?.array ?? []
        plans.removeAll { $0["id"]?.string == planID }
        plans.append(SetupDefaults.plan(id: planID, repo: repoID, paths: r.paths,
                                        excludes: SetupDefaults.excludes(home: home), everyHours: r.everyHours))
        config["plans"] = .array(plans)
        _ = try await BackrestClient.setConfig(config)
        await reload()
        pane = .activity
        await backupNow()
    }

    // MARK: Actions

    func restartEngine() async {
        await EngineService.shared.restart()
        await reload()
    }

    func backupNow() async {
        guard let id = savedPlan?.id else { return }
        await perform(.backup) { try await BackrestClient.backup(plan: id) }
    }

    func cancel(_ op: BackrestOperation) async {
        await perform(nil) { try await BackrestClient.cancel(operation: op.id) }
    }

    func repoTask(_ task: BackrestClient.RepoTask) async {
        guard let repo = savedRepo?.id else { return }
        await perform(task.kind) { try await BackrestClient.repoTask(task, repo: repo) }
    }

    func log(for op: BackrestOperation) async -> String {
        guard let ref = op.logref else { return op.message ?? "No log was kept for this operation." }
        do {
            let text = try await BackrestClient.log(ref: ref)
            return text.isEmpty ? (op.message ?? "The log is empty.") : text
        } catch {
            return op.message ?? "Could not read the log: \(error.localizedDescription)"
        }
    }

    func dismissError() { actionError = nil }

    // MARK: Size

    /// When Measure was clicked, until its result arrives (or 3 minutes).
    private var measuringSince: Date?
    var measuring: Bool { measuringSince.map { Date().timeIntervalSince($0) < 180 } ?? false }

    /// Why the last Measure failed, until a size check works.
    private(set) var measureError: String?
    private var measureFailedAt: Date?

    func measure() async {
        measuringSince = Date()
        measureError = nil
        await repoTask(.stats)
        if actionError != nil { measuringSince = nil }
    }

    /// The last measurement, kept across launches: a size check is rare, so
    /// it falls out of the fetched log within days.
    private struct RememberedStats: Codable {
        var uri: String
        var stats: BackrestOperation.Stats
        var at: Date
    }

    private func rememberStats(_ s: (BackrestOperation.Stats, Date)) {
        guard let uri = savedRepo?.uri,
              let data = try? JSONEncoder().encode(RememberedStats(uri: uri, stats: s.0, at: s.1)) else { return }
        UserDefaults.standard.set(data, forKey: "lastStats")
    }

    private func rememberedStats() -> (BackrestOperation.Stats, Date)? {
        guard let data = UserDefaults.standard.data(forKey: "lastStats"),
              let r = try? JSONDecoder().decode(RememberedStats.self, from: data),
              r.uri == savedRepo?.uri else { return nil }
        return (r.stats, r.at)
    }

    /// When Unlock last succeeded, kept across launches.
    private(set) var unlockedAt: Date? = UserDefaults.standard.object(forKey: "unlockedAt") as? Date
    /// A confirmation to show once, then dismiss.
    private(set) var notice: String? {
        didSet { if let notice, notice != oldValue { Announce.post(notice) } }
    }

    func dismissNotice() { notice = nil }

    private(set) var unlocking = false

    func unlock() async {
        guard !unlocking else { return }
        unlocking = true
        defer { unlocking = false }
        await removeLeftoverLocks(fromNowOn: false)
    }

    /// `fromNowOn`: clearing leftover locks automatically was just turned
    /// on, which the notice says.
    private func removeLeftoverLocks(fromNowOn: Bool) async {
        let blocked = Activity.blockedByLock(flows, unlockedAt: unlockedAt)
        await repoTask(.unlock)
        guard actionError == nil else { return }
        let later = fromNowOn ? " From now on, the backup engine clears leftover locks on its own before each run." : ""
        // Nothing was failing on a lock: keep the earlier failures as they
        // are rather than grey them as "before unlock".
        guard blocked else {
            notice = "Unlocked. No leftover lock was blocking maintenance, so nothing else changes." + later
            return
        }
        unlockedAt = Date()
        UserDefaults.standard.set(unlockedAt, forKey: "unlockedAt")
        // The notice names the next run: read it from a refresh that landed.
        if !(await refreshActivity()) { await refreshActivity() }
        let next = Activity.next(.backup, in: scheduled)
        notice = "Unlocked. Cleanup, space recovery and verification can run again; cleanup next runs after the backup"
            + (next.map { " \($0.inlineLabel)" } ?? "") + "." + later
    }

    /// The storage does not clear leftover locks on its own, so the
    /// leftover-lock warning also offers to (Always Unlock): a storage set up
    /// without it (a Homebrew Backrest taken over) collects one after every
    /// backup cut off by sleep or a lost connection, and cleanup stays
    /// blocked until someone clicks Unlock.
    var locksStayUntilUnlocked: Bool { savedRepo?.autoUnlock == false }

    /// Turns on `autoUnlock` for the storage, writing that one key (edits
    /// pending in the Storage pane stay edits), then removes the lock now
    /// rather than at the next run.
    func unlockFromNowOn() async {
        guard !unlocking else { return }
        unlocking = true
        defer { unlocking = false }
        let base = savedSettings
        do {
            // A fresh read: the modno on hand may be behind a change made
            // since, and the save would be refused. Already on (the web UI):
            // adopting it is all there is to do.
            var config = try await BackrestClient.getConfig()
            if let on = BackrestConfig.enablingAutoUnlock(config) { config = try await BackrestClient.setConfig(on) }
            adopt(config, rebasingOn: base)
        } catch {
            actionError = "Could not turn on clearing leftover locks automatically: \(error.localizedDescription)"
            return
        }
        await removeLeftoverLocks(fromNowOn: true)
    }

    /// Retention, prune and check all need an exclusive lock, so a lock left
    /// behind by a crashed run fails every one of them while backups (shared
    /// lock) keep succeeding: easy to miss for weeks.
    ///
    /// A failure older than the last unlock no longer counts: the lock it hit
    /// is gone, and the next retention run (after the next backup) is the
    /// first that can say whether it worked.
    var staleLock: StaleLock? { Activity.staleLock(in: flows, unlockedAt: unlockedAt) }

    /// Sends a request; `kind` is the operation it starts in the oplog, if
    /// any. Returns whether it was sent.
    @discardableResult
    private func perform(_ kind: BackrestOperation.Kind?, _ work: () async throws -> Void) async -> Bool {
        if let kind { sent.send(kind, at: Date()) }
        var sentOK = true
        do {
            try await work()
            actionError = nil
        } catch {
            actionError = error.localizedDescription
            if let kind { sent.drop(kind) }
            sentOK = false
        }
        await refreshActivity()
        wake()
        return sentOK
    }

    // MARK: Recovery kit

    var recoveryKit: RecoveryKit? {
        guard let config, let id = savedRepo?.id else { return nil }
        return RecoveryKit.make(config: config, repoID: id)
    }

    /// When a kit was confirmed kept, by its fingerprint: a new storage, or a
    /// rotated key, makes a new kit to keep.
    private(set) var kitSaved: [String: Date] =
        (UserDefaults.standard.dictionary(forKey: "recoveryKitSaved") as? [String: Date]) ?? [:]

    var kitSavedAt: Date? { recoveryKit.flatMap { kitSaved[$0.fingerprint] } }

    func markKitSaved() {
        guard let kit = recoveryKit else { return }
        kitSaved[kit.fingerprint] = Date()
        UserDefaults.standard.set(kitSaved, forKey: "recoveryKitSaved")
    }

    // MARK: Browse

    private(set) var snapshots: [ResticSnapshot] = []
    private(set) var snapshotsLoading = false
    var selectedSnapshot: ResticSnapshot?
    /// The folder shown, kept when the snapshot changes: stepping back in
    /// time stays in the same place, the way Time Machine does.
    private(set) var folder: String?
    private(set) var entries: [SnapshotEntry] = []
    private(set) var entriesLoading = false
    private(set) var browseError: String?
    /// The folder no longer exists in the selected snapshot.
    private(set) var folderMissing = false
    @ObservationIgnored private var listings: [String: [SnapshotEntry]] = [:]
    /// The newest finished backup or cleanup in the oplog, now and when the
    /// backup list was read.
    @ObservationIgnored private var oplogStamp: Int64?
    @ObservationIgnored private var snapshotsStamp: Int64?
    /// Read at least once, even if empty then: a first backup appears too.
    @ObservationIgnored private var snapshotsRead = false
    @ObservationIgnored private var listingTask: Task<Void, Never>?

    /// The storage's host or folder name, for messages: "nas.local".
    var storageName: String {
        let uri = savedRepo?.uri ?? ""
        if uri.hasPrefix("sftp:") { return uri.dropFirst(5).split(separator: ":").first.map(String.init) ?? "the storage" }
        return uri.isEmpty ? "the storage" : (uri as NSString).lastPathComponent
    }

    func retryBrowse() {
        browseError = nil
        if snapshots.isEmpty || selectedSnapshot == nil {
            Task { await loadSnapshots(force: true) }
        } else {
            open(folder ?? snapshotRoot)
        }
    }

    var snapshotRoot: String { selectedSnapshot?.paths.first ?? savedPlan?.paths.first ?? "/" }

    func loadSnapshots(force: Bool = false) async {
        guard force || snapshots.isEmpty, let plan = savedPlan else { return }
        snapshotsStamp = oplogStamp
        snapshotsRead = true
        snapshotsLoading = true
        defer { snapshotsLoading = false }
        do {
            snapshots = try await BackrestClient.snapshots(repo: plan.repo, plan: plan.id)
            browseError = nil
            if selectedSnapshot == nil || !snapshots.contains(where: { $0.id == selectedSnapshot?.id }) {
                select(snapshots.first)
            }
        } catch {
            browseError = error.localizedDescription
        }
    }

    func select(_ snapshot: ResticSnapshot?) {
        selectedSnapshot = snapshot
        open(folder ?? snapshotRoot)
    }

    /// An item to select once its folder is listed: a search result shown in
    /// its backup. The view takes it and clears it.
    var highlight: String?

    /// Shows a found item where it lives, in the newest backup holding that
    /// version.
    func reveal(_ path: String, in snapshotID: String) {
        guard let snapshot = snapshots.first(where: { $0.id == snapshotID }) else { return }
        highlight = path
        selectedSnapshot = snapshot
        open((path as NSString).deletingLastPathComponent)
    }

    // MARK: Search

    private(set) var searchResult: FileSearchResult?
    private(set) var searching: String?
    private(set) var searchError: String?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    var searchScope: [ResticSnapshot] { FileSearch.snapshotsToSearch(snapshots, now: Date()) }
    /// What a search covers, in words: "12 backups from the last 30 days",
    /// or the one older backup it falls back to.
    var searchScopeText: String? { FileSearch.scopeText(searchScope, now: Date()) }
    /// A search is running, or its results or error are on screen.
    var hasSearch: Bool { searching != nil || searchResult != nil || searchError != nil }

    /// Finds files and folders by name in the last 30 days of backups:
    /// restic find, run through Backrest, its output read from the log.
    func search(_ query: String) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let repo = savedPlan?.repo else { return }
        let scope = searchScope
        guard !scope.isEmpty else { return }
        clearSearch()
        searching = query
        searchError = nil
        searchResult = nil
        searchTask = Task {
            do {
                let id = try await BackrestClient.runCommand(repo: repo, command: FileSearch.command(query: query, snapshots: scope.map(\.id)))
                guard let op = try await BackrestClient.operation(id: id), let ref = op.outputLogref else {
                    throw Failure("The search finished but left no output.")
                }
                // A failed find (storage unreachable, a pattern restic
                // rejects) leaves no matches: say why, not "nothing found".
                guard op.outcome == .success || op.outcome == .warning else {
                    throw Failure(op.reason ?? "The search could not read the backups.")
                }
                let log = try await BackrestClient.log(ref: ref)
                let times = Dictionary(scope.map { ($0.id, $0.time) }, uniquingKeysWith: { a, _ in a })
                // Up to 2 MB of output to scan: off the main thread.
                let result = await Task.detached { FileSearch.parse(log, snapshotTimes: times) }.value
                guard !Task.isCancelled else { return }
                searchResult = result
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                // A timeout here leaves restic walking the backups: stop it.
                stopSearchRuns(before: Date())
                searchError = error.localizedDescription
            }
            searching = nil
        }
    }

    /// Backrest names a run only once it ends, so a search given up on is
    /// found in the oplog by its command and stopped there, queued or
    /// running: restic would otherwise keep walking every backup. Only runs
    /// from before `before`, so a search started right after keeps going.
    private func stopSearchRuns(before: Date) {
        Task {
            let runs = try? await BackrestClient.operations(lastN: 40).filter {
                $0.kind == .command && $0.outcome.isUnderway && $0.start < before
                    && $0.command?.hasPrefix(FileSearch.commandPrefix) == true
            }
            for op in runs ?? [] { try? await BackrestClient.cancel(operation: op.id) }
        }
    }

    func clearSearch() {
        searchTask?.cancel()
        if searching != nil { stopSearchRuns(before: Date()) }
        searching = nil
        searchResult = nil
        searchError = nil
    }

    // MARK: Quick Look

    /// The file Quick Look shows; set once it is restored to the cache.
    var previewURL: URL?
    /// The file being fetched for Quick Look.
    private(set) var previewing: SnapshotEntry?
    @ObservationIgnored private var previews: [String: URL] = [:]
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    /// Past this, a preview waits too long on a slow link: restore it instead.
    static let previewLimit: Int64 = 512 * 1024 * 1024

    /// Restores one file from the selected backup into MacRest's cache
    /// through Backrest, then hands it to Quick Look. Kept out of Activity
    /// (see `Lookups`), and cached per backup and path.
    func preview(_ entry: SnapshotEntry) {
        guard !entry.isDirectory, let snapshot = selectedSnapshot, let plan = savedPlan else { return }
        if let size = entry.size, size > Self.previewLimit {
            actionError = "\u{201C}\(entry.name)\u{201D} is \(Format.size(size)), too large to preview. Restore it instead."
            return
        }
        let key = snapshot.id + "\u{0}" + entry.path
        // A fetch still under way would otherwise replace this one when done.
        previewTask?.cancel()
        previewing = nil
        if let url = previews[key], FileManager.default.fileExists(atPath: url.path) {
            previewURL = url
            return
        }
        previewing = entry
        let target = QuickLookCache.root.appending(path: UUID().uuidString).path
        previewTask = Task {
            defer { if !Task.isCancelled { previewing = nil } }
            var started: Int64?
            do {
                guard let id = try await BackrestClient.restore(repo: plan.repo, plan: plan.id, snapshot: snapshot.id,
                                                                path: entry.path, target: target)
                else { throw Failure("The backup engine did not start the preview.") }
                started = id
                // Backrest queues the restore. Behind a running backup it
                // waits for that to end, so the wait slows down until it runs,
                // and gives up after a minute of waiting: a backup can take hours.
                var wait = 0.5
                // Only time spent waiting counts: once the restore runs, a
                // large file may take longer than a minute and still arrive.
                var queuedSince: Date? = Date()
                while true {
                    try await Task.sleep(for: .seconds(wait))
                    let op = try await BackrestClient.operation(id: id)
                    wait = op?.outcome == .running ? 0.5 : min(wait * 2, 4)
                    switch op?.outcome {
                    case .success?:
                        let url = URL(fileURLWithPath: target).appending(path: entry.name)
                        previews[key] = url
                        previewURL = url
                        return
                    case .failed?, .cancelled?, .warning?:
                        throw Failure("Could not preview \u{201C}\(entry.name)\u{201D}: \(op?.reason ?? "the restore failed").")
                    case .running?:
                        queuedSince = nil
                    default:
                        // Waiting again, or gone from the oplog after running:
                        // the minute counts from here, so the wait always ends.
                        if queuedSince == nil { queuedSince = Date() }
                        if let since = queuedSince, Date().timeIntervalSince(since) > 60 {
                            try? await BackrestClient.cancel(operation: id)
                            throw Failure("The backup engine is busy with another task, so \u{201C}\(entry.name)\u{201D} cannot be previewed yet. Try again when it finishes.")
                        }
                    }
                }
            } catch {
                // Given up on: the file is not wanted any more, so the
                // restore it queued should not hold the engine.
                if Task.isCancelled || error is CancellationError {
                    if let started { Task { try? await BackrestClient.cancel(operation: started) } }
                    return
                }
                actionError = error.localizedDescription
            }
        }
    }

    func cancelPreview() {
        previewTask?.cancel()
        previewing = nil
    }

    func open(_ path: String) {
        guard let snapshot = selectedSnapshot, let repo = savedPlan?.repo else { return }
        // A found item waits for its own folder only.
        if let h = highlight, (h as NSString).deletingLastPathComponent != path { highlight = nil }
        folder = path
        let key = snapshot.id + "\u{0}" + path
        // Whatever was being listed is not what is shown any more.
        listingTask?.cancel()
        if let cached = listings[key] {
            entries = cached
            entriesLoading = false
            folderMissing = false
            browseError = nil
            return
        }
        entriesLoading = true
        listingTask = Task {
            defer { if !Task.isCancelled { entriesLoading = false } }
            do {
                let list = try await BackrestClient.files(repo: repo, snapshot: snapshot.id, path: path)
                guard !Task.isCancelled else { return }
                listings[key] = list
                entries = list ?? []
                // An older backup from before the folder existed, say.
                folderMissing = list == nil
                if list == nil { highlight = nil }
                browseError = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                entries = []
                highlight = nil
                folderMissing = false
                browseError = error.localizedDescription
            }
        }
    }

    /// Restores `entry` from the selected snapshot into a new folder at
    /// `target`. Backrest runs it as an operation, so it shows in Activity.
    /// Returns whether Backrest took it: a refused restore never reaches the
    /// oplog, so there is nothing to follow.
    func restore(_ entry: SnapshotEntry, to target: String) async -> Bool {
        guard let snapshot = selectedSnapshot, let plan = savedPlan else { return false }
        return await perform(.restore) {
            try await BackrestClient.restore(repo: plan.repo, plan: plan.id, snapshot: snapshot.id, path: entry.path, target: target)
        }
    }
}
