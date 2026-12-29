import Foundation
import Testing
@testable import MacRestCore

@Suite struct RunHistoryTests {
    func make(_ ops: [String], _ history: RunHistory) throws -> Overview {
        let (flows, scheduled) = Activity.flows(try decodeOps(ops), now: now)
        return Overview.make(flows: flows, scheduled: scheduled, now: now, history: history, calendar: utc)
    }

    @Test func trimmedBackupsStillCountOnce() throws {
        let failed = op(3, "operationBackup", "STATUS_ERROR", hoursAgo: 3)
        let last = op(4, "operationBackup", "STATUS_SUCCESS", hoursAgo: 1)
        var h = RunHistory(storage: "s")
        h.record(try decodeOps([op(1, "operationBackup", "STATUS_SUCCESS", hoursAgo: 5),
                                op(2, "operationBackup", "STATUS_SUCCESS", hoursAgo: 4), failed, last]), now: now)
        // Cleanup removed the first two, and Backrest their entries.
        h.record(try decodeOps([failed, last]), now: now)
        h = try JSONDecoder().decode(RunHistory.self, from: JSONEncoder().encode(h))
        let o = try make([failed, last], h)
        #expect(o.ok == 3)
        #expect(o.failed == 1)
        #expect(o.severity == .ok)
    }

    @Test func failedVerificationOutlivesTheLog() throws {
        let backup = op(9, "operationBackup", "STATUS_SUCCESS", hoursAgo: 1)
        var h = RunHistory(storage: "s")
        h.record(try decodeOps([op(1, "operationCheck", "STATUS_ERROR", hoursAgo: 240, message: "pack abc is damaged")]), now: now)
        h.record(try decodeOps([backup]), now: now)
        #expect(try make([backup], h).failingMaintenance == ["Verification"])
        #expect(h.lastFinished(.check)?.reason == "pack abc is damaged")
        // A later run that worked settles it, even once out of the log too.
        h.record(try decodeOps([op(10, "operationCheck", "STATUS_SUCCESS", hoursAgo: 0.5)]), now: now)
        #expect(try make([backup], h).failingMaintenance.isEmpty)
        // And nothing is remembered forever.
        h.record([], now: now.addingTimeInterval(91 * 86_400))
        #expect(h.lastFinished(.check) == nil)
    }
}
