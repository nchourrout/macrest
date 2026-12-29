import CryptoKit
import Foundation
import MacRestCore
import Observation
import os

private let log = Logger(subsystem: "com.nchourrout.macrest", category: "engine")

/// Backrest, the engine, as MacRest's own background service: downloaded
/// from the pinned release, checksum-verified, and kept running by a
/// per-user LaunchAgent. Installing MacRest is then the whole install.
///
/// A Backrest already answering that MacRest did not start (Homebrew's
/// service, typically) is left alone until the user takes it over: stopping a
/// service someone set up is their call. The takeover keeps the same config
/// and data folders, so nothing is lost: repository, history, restic.
@MainActor
@Observable
final class EngineService {
    static let shared = EngineService()

    enum State: Equatable {
        case checking
        /// Ours, answering.
        case running
        /// Answering, but started by something else (Homebrew).
        case external(label: String?)
        case installing(String)
        /// Ours, answering, but it refuses MacRest's login: the file holding
        /// it is gone, or someone changed the login in the web interface.
        /// Scheduled backups still run.
        case locked
        case failed(String)
    }

    private(set) var state: State = .checking

    var isRunning: Bool {
        switch state {
        case .running, .external: true
        default: false
        }
    }

    let paths: EngineAgent.Paths

    /// The Backrest binary this MacRest runs, the one Full Disk Access goes
    /// on. A Backrest started some other way (Homebrew) lives wherever that
    /// put it.
    var ownBinary: String? {
        guard state == .running, !Links.usesExternalBackrest, FileManager.default.fileExists(atPath: paths.binary) else { return nil }
        return paths.binary
    }
    private let agentPlist: String
    private let uid = getuid()

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "MacRest").path
        paths = EngineAgent.Paths(home: home, support: support)
        agentPlist = home + "/Library/LaunchAgents/\(EngineAgent.label).plist"
    }

    /// At launch: adopt whatever is running, or bring ours up. Installs the
    /// pinned release when it is missing, and moves our service to it when
    /// MacRest was updated with a new pin.
    func ensure() async {
        if Links.usesExternalBackrest {
            state = await answers() ? .running : .failed("No Backrest answers at \(Links.backrestURL).")
            return
        }
        let ours = await isLoaded(EngineAgent.label)
        if await answers() {
            if ours {
                if !FileManager.default.fileExists(atPath: paths.binary) || agentIsStale {
                    // A newer pin, or a service definition from an older
                    // MacRest: same folders, rewritten agent, restarted.
                    await install()
                } else {
                    await settle()
                    // A start that once outlasted install's wait left these.
                    Self.removeOldVersions(keeping: (paths.binary as NSString).deletingLastPathComponent)
                }
            } else {
                var homebrew: String?
                for label in EngineAgent.homebrewLabels where await isLoaded(label) { homebrew = label; break }
                state = .external(label: homebrew)
            }
            return
        }
        // Ours, current, but not answering yet: at login launchd starts it
        // as MacRest opens, and a restart here would kill it mid-start (or
        // mid-backup, when it is just slow). Give it the time to come up.
        if ours, FileManager.default.isExecutableFile(atPath: paths.binary), !agentIsStale {
            state = .installing("Starting the backup engine…")
            if await waitFor(answering: true) { await settle(); return }
        }
        await install()
    }

    /// Stops Homebrew's Backrest for good and starts ours on the same folders.
    func takeOver() async {
        state = .installing("Stopping Homebrew's Backrest…")
        // `brew services stop` unloads it and removes its plist, so it does
        // not come back at the next login; bootout covers a machine without brew.
        if let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first(where: FileManager.default.isExecutableFile) {
            await Self.run(brew, ["services", "stop", "backrest"])
        }
        for label in EngineAgent.homebrewLabels where await isLoaded(label) {
            await Self.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
        }
        // The port has to be free before ours binds it. Still answering:
        // something other than Homebrew's service runs it, and installing
        // ours would crash-loop on the busy port while that one passed for ours.
        guard await waitFor(answering: false) else {
            state = .failed("Another Backrest is still running on port 9898, started outside Homebrew. Quit it, then click Take Over again.")
            return
        }
        await install()
    }

    /// Whether MacRest runs the engine, so Restart is its to do: a Backrest
    /// started elsewhere (Homebrew, a demo URL) is left alone, or installing
    /// ours beside it would crash-loop on the busy port.
    var canRestart: Bool {
        guard !Links.usesExternalBackrest else { return false }
        switch state {
        case .running, .failed, .locked: return true
        case .checking, .external, .installing: return false
        }
    }

    func restart() async {
        guard canRestart else { return }
        state = .installing("Restarting the backup engine…")
        guard await isLoaded(EngineAgent.label) else { await install(); return }
        await Self.run("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/\(EngineAgent.label)"])
        await startedOrFailed()
    }

    // MARK: Install

    private func install() async {
        if !FileManager.default.isExecutableFile(atPath: paths.binary) {
            state = .installing("Downloading Backrest \(BackrestRelease.version)…")
            do {
                try await Self.download(to: paths.binary)
            } catch {
                log.error("download failed: \(error.localizedDescription, privacy: .public)")
                // An update that could not be fetched (offline) leaves the
                // current engine running: it still backs up, and the update
                // is tried again at the next launch.
                if await answers() { await settle() } else { state = .failed(error.localizedDescription) }
                return
            }
        }
        state = .installing("Starting the backup engine…")
        do {
            try await writeAgent()
        } catch {
            log.error("install failed: \(error.localizedDescription, privacy: .public)")
            state = .failed(error.localizedDescription)
            return
        }
        // Earlier versions go only once this one runs: until then they are
        // what is left to fall back on.
        if await startedOrFailed() { Self.removeOldVersions(keeping: (paths.binary as NSString).deletingLastPathComponent) }
    }

    /// Off the main actor: hashing and unpacking a 30 MB archive is not UI work.
    nonisolated private static func download(to binary: String) async throws {
        guard let expected = BackrestRelease.checksum() else { throw Failure("No Backrest build for \(BackrestRelease.arch).") }
        let (file, response) = try await URLSession.shared.download(from: BackrestRelease.url())
        // The download is left for the caller to remove.
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("The backup engine could not be downloaded. Check the internet connection and try again.") }
        let data = try Data(contentsOf: file)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == expected else {
            throw Failure("The Backrest download did not match its published checksum, so it was not installed.")
        }
        let work = FileManager.default.temporaryDirectory.appending(path: "macrest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let archive = work.appending(path: BackrestRelease.asset())
        try data.write(to: archive)
        guard await Self.run("/usr/bin/tar", ["-xzf", archive.path, "-C", work.path]) == 0,
              FileManager.default.fileExists(atPath: work.appending(path: "backrest").path)
        else { throw Failure("Could not unpack the backup engine download.") }

        let dir = (binary as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: binary)
        try FileManager.default.moveItem(at: work.appending(path: "backrest"), to: URL(fileURLWithPath: binary))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
    }

    /// Earlier pinned versions, once the new one is in place.
    nonisolated private static func removeOldVersions(keeping dir: String) {
        let parent = (dir as NSString).deletingLastPathComponent
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
        where name.hasPrefix("backrest-") && (parent as NSString).appendingPathComponent(name) != dir {
            try? FileManager.default.removeItem(atPath: (parent as NSString).appendingPathComponent(name))
        }
    }

    /// The plist on disk differs from what this MacRest would write.
    private var agentIsStale: Bool {
        guard let onDisk = FileManager.default.contents(atPath: agentPlist),
              let current = try? PropertyListSerialization.propertyList(from: onDisk, format: nil) as? NSDictionary
        else { return true }
        return current != EngineAgent.plist(paths) as NSDictionary
    }

    private func writeAgent() async throws {
        for dir in [(agentPlist as NSString).deletingLastPathComponent, (paths.log as NSString).deletingLastPathComponent,
                    (paths.config as NSString).deletingLastPathComponent, paths.data] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        try EngineAgent.plistData(paths).write(to: URL(fileURLWithPath: agentPlist), options: .atomic)
        // Reload so a changed binary path or environment takes effect.
        await unloadAgent()
        try await loadAgent()
    }

    private func unloadAgent() async {
        // bootout returns before the engine has exited, and a bootstrap until
        // then fails with "Input/output error", leaving nothing running.
        if await isLoaded(EngineAgent.label) {
            await Self.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(EngineAgent.label)"])
            // launchd kills a service that takes over 20 s to exit.
            for _ in 0..<150 where await isLoaded(EngineAgent.label) { try? await Task.sleep(for: .milliseconds(200)) }
        }
    }

    private func loadAgent() async throws {
        guard await Self.run("/bin/launchctl", ["bootstrap", "gui/\(uid)", agentPlist]) == 0 else {
            throw Failure("macOS would not start the backup engine. Check that MacRest is allowed in System Settings > General > Login Items.")
        }
    }

    /// Polls the port for up to 20 s until it answers, or stops answering.
    private func waitFor(answering: Bool) async -> Bool {
        for _ in 0..<100 {
            if await answers() == answering { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    @discardableResult
    private func startedOrFailed() async -> Bool {
        let up = await waitFor(answering: true)
        if up { await settle() } else { state = .failed("The backup engine did not start. Its log is at \(paths.log).") }
        return up
    }

    /// The engine just answered a request. One that took longer to start
    /// than `waitFor` allows was marked failed: it runs after all. Ours only,
    /// since a takeover fails because another Backrest answers.
    func answered() async {
        guard isDown, !Links.usesExternalBackrest, await isLoaded(EngineAgent.label), isDown else { return }
        state = .running
    }

    private var isDown: Bool {
        switch state {
        case .failed, .locked: true
        default: false
        }
    }

    // MARK: Login

    /// Our engine is up: running, or locked when it refuses MacRest's login.
    private func settle() async { state = await probe() == .refused ? .locked : .running }

    /// A request was refused for its login. Only ours can be reset from here.
    func refused() {
        if state == .running, !Links.usesExternalBackrest { state = .locked }
    }

    /// Gives MacRest a new login by writing it to the stopped engine's config:
    /// a running one takes changes only from someone signed in.
    func resetLogin() async {
        guard state == .locked else { return }
        state = .installing("Resetting the backup engine's login…")
        do {
            let login = EngineLogin()
            let hash = try await BackrestClient.hashPassword(login.password)
            await unloadAgent()
            // Whatever happens to the file, the engine comes back.
            let written = Result {
                let url = URL(fileURLWithPath: paths.config)
                let config = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
                try LoginStore.save(login)
                try PrivateFile.write(try JSONEncoder().encode(EngineLogin.enabled(config, hash: hash)), to: url)
            }
            try await loadAgent()
            try written.get()
            await startedOrFailed()
        } catch {
            log.error("login reset failed: \(error.localizedDescription, privacy: .public)")
            state = .failed("The login could not be reset: \(error.localizedDescription)")
        }
    }

    // MARK: Probes

    /// The dashboard rather than GetConfig: a liveness probe has no business
    /// fetching the config, which carries the repository passwords. Refusing
    /// the login is answering.
    private func answers() async -> Bool { await probe() != .down }

    private enum Probe { case down, refused, ok }

    private func probe() async -> Probe {
        do {
            _ = try await BackrestClient.call("GetSummaryDashboard", JSONValue.object([:]), timeout: 2)
            return .ok
        } catch is LoginRefused {
            return .refused
        } catch {
            return .down
        }
    }

    private func isLoaded(_ label: String) async -> Bool {
        await Self.run("/bin/launchctl", ["print", "gui/\(uid)/\(label)"], quiet: true) == 0
    }

    /// A tool run to completion off the main actor, so a slow one (`brew
    /// services stop` takes seconds) never stalls the UI.
    @discardableResult
    nonisolated private static func run(_ tool: String, _ args: [String], quiet: Bool = false) async -> Int32 {
        await Task.detached { runBlocking(tool, args, quiet: quiet) }.value
    }

    nonisolated private static func runBlocking(_ tool: String, _ args: [String], quiet: Bool) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        if !quiet, p.terminationStatus != 0 {
            log.notice("\(tool, privacy: .public) \(args.joined(separator: " "), privacy: .public) exited \(p.terminationStatus)")
        }
        return p.terminationStatus
    }
}
