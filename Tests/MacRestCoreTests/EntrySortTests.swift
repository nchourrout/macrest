import Foundation
import Testing
@testable import MacRestCore

@Suite struct EntrySortTests {
    private func entry(_ json: String) throws -> SnapshotEntry {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SnapshotEntry.self, from: Data(json.utf8))
    }

    @Test func foldersSortBeforeFilesBySize() throws {
        let folder = try entry(#"{"name":"Docs","type":"dir","path":"/Docs"}"#)
        let empty = try entry(#"{"name":"a","type":"file","path":"/a","size":0}"#)
        let big = try entry(#"{"name":"b","type":"file","path":"/b","size":42}"#)
        let sorted = [big, empty, folder].sorted(using: KeyPathComparator(\SnapshotEntry.sizeKey))
        #expect(sorted.map(\.name) == ["Docs", "a", "b"])
    }

    @Test func foldersStayOnTopInEveryOrder() throws {
        let zeta = try entry(#"{"name":"Zeta","type":"dir","path":"/Zeta"}"#)
        let archive = try entry(#"{"name":"Archive","type":"dir","path":"/Archive"}"#)
        let b = try entry(#"{"name":"b.txt","type":"file","path":"/b.txt","size":5}"#)
        let a = try entry(#"{"name":"a10.txt","type":"file","path":"/a10.txt","size":50}"#)
        let a2 = try entry(#"{"name":"a2.txt","type":"file","path":"/a2.txt","size":1}"#)
        let all = [b, zeta, a, archive, a2]
        let byName = KeyPathComparator(\SnapshotEntry.name, comparator: .localizedStandard)
        #expect(Snapshots.ordered(all, by: byName).map(\.name) == ["Archive", "Zeta", "a2.txt", "a10.txt", "b.txt"])
        var reversed = byName
        reversed.order = .reverse
        #expect(Snapshots.ordered(all, by: reversed).map(\.name) == ["Zeta", "Archive", "b.txt", "a10.txt", "a2.txt"])
        let bigFirst = KeyPathComparator(\SnapshotEntry.sizeKey, order: .reverse)
        let bySize = Snapshots.ordered(all, by: bigFirst).map(\.name)
        #expect(Set(bySize.prefix(2)) == ["Zeta", "Archive"])
        #expect(Array(bySize.suffix(3)) == ["a10.txt", "b.txt", "a2.txt"])
        #expect(Snapshots.ordered(all, by: nil) == all)
    }
}
