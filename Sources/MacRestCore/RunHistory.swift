import Foundation

/// What MacRest remembers of finished runs, because Backrest's log forgets
/// them. Backrest deletes a backup's entries once cleanup removed that
/// backup, yet keeps the failures, so a day of six good runs and one failure
/// ends up as one of each. And MacRest reads only the newest entries, so a
/// monthly verification that failed can scroll out of what it reads while
/// nothing has fixed it.
public struct RunHistory: Codable, Sendable, Equatable {
    /// A finished run, cut down to what the verdict and the chart ask of it.
    struct Run: Codable, Sendable, Equatable {
        var id: Int64
        var status: String
        var start: Date
        var end: Date?
        var reason: String?
        var unreachable: Bool
        var errors: Int?
        var permissionDenied: Int?

        init(_ op: BackrestOperation) {
            id = op.id
            status = op.status
            start = op.start
            end = op.end
            reason = op.reason
            unreachable = op.storageUnreachable
            errors = op.backup.map(\.errors)
            permissionDenied = op.backup.map(\.permissionDenied)
        }

        func operation(_ kind: BackrestOperation.Kind) -> BackrestOperation {
            var op = BackrestOperation(id: id, kind: kind, status: status, start: start, end: end)
            op.message = reason
            op.storageUnreachable = unreachable
            if let errors {
                var backup = BackrestOperation.BackupProgress()
                backup.errors = errors
                backup.permissionDenied = permissionDenied ?? 0
                op.backup = backup
            }
            return op
        }
    }

    /// The storage the runs belong to: another one starts a new history.
    public private(set) var storage: String
    private var backups: [Run] = []
    private var check: Run?
    private var prune: Run?
    private var forget: Run?

    /// The chart's window, with a day to spare.
    static let backupDays = Overview.windowDays + 1
    /// A maintenance result older than this says nothing any more.
    static let maintenanceDays = 90

    public init(storage: String) { self.storage = storage }

    /// Takes in the finished runs of a fresh log and drops the expired ones.
    public mutating func record(_ operations: [BackrestOperation], now: Date) {
        let since = now.addingTimeInterval(-Double(Self.backupDays) * 86_400)
        // Known by id and start: a reset Backrest counts from 1 again.
        var known: [String: Run] = [:]
        let key = { (r: Run) in "\(r.id)|\(r.start.timeIntervalSince1970)" }
        for run in backups { known[key(run)] = run }
        for op in operations where op.kind == .backup && !op.outcome.isUnderway {
            let run = Run(op)
            known[key(run)] = run
        }
        backups = known.values.filter { $0.start >= since }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }

        func latest(_ kind: BackrestOperation.Kind, _ old: Run?) -> Run? {
            let seen = operations.filter { $0.kind == kind && !$0.outcome.isUnderway && !$0.storageUnreachable }
                .max { $0.start < $1.start }.map { Run($0) }
            let newest = [old, seen].compactMap { $0 }.max { $0.start < $1.start }
            return newest.flatMap { now.timeIntervalSince($0.start) < Double(Self.maintenanceDays) * 86_400 ? $0 : nil }
        }
        check = latest(.check, check)
        prune = latest(.prune, prune)
        forget = latest(.forget, forget)
    }

    /// Every remembered backup of the chart's window.
    var backupRuns: [BackrestOperation] { backups.map { $0.operation(.backup) } }

    /// The last finished run of a maintenance job that reached the storage.
    public func lastFinished(_ kind: BackrestOperation.Kind) -> BackrestOperation? {
        switch kind {
        case .check: check?.operation(kind)
        case .prune: prune?.operation(kind)
        case .forget: forget?.operation(kind)
        default: nil
        }
    }
}
