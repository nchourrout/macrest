import Foundation

/// A restic snapshot as Backrest's `ListSnapshots` returns it.
public struct ResticSnapshot: Decodable, Sendable, Identifiable, Equatable, Hashable {
    public var id: String
    public var time: Date
    public var paths: [String]
    public var dataAdded: Int64?

    public var shortID: String { Snapshots.shortID(id) }

    enum CodingKeys: String, CodingKey { case id, unixTimeMs, paths, summary }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let ms = (try? c.decode(LenientInt.self, forKey: .unixTimeMs))?.value ?? 0
        time = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        paths = (try? c.decode([String].self, forKey: .paths)) ?? []
        let summary = try? c.decode(JSONValue.self, forKey: .summary)
        dataAdded = summary?["dataAdded"]?.int64
    }
}

/// One file or folder inside a snapshot (`ListSnapshotFiles`).
public struct SnapshotEntry: Decodable, Sendable, Identifiable, Equatable, Hashable {
    public var name: String
    public var type: String
    public var path: String
    public var size: Int64?
    public var modified: Date?

    public var id: String { path }
    public var isDirectory: Bool { type == "dir" }
    /// Sort keys for the file table: folders have no size and sort first.
    public var sizeKey: Int64 { isDirectory ? -1 : size ?? 0 }
    public var modifiedKey: Date { modified ?? .distantPast }

    enum CodingKeys: String, CodingKey { case name, type, path, size, mtime }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = (try? c.decode(String.self, forKey: .type)) ?? "file"
        path = try c.decode(String.self, forKey: .path)
        size = (try? c.decode(LenientInt.self, forKey: .size))?.value
        modified = (try? c.decode(String.self, forKey: .mtime)).flatMap(Snapshots.parseDate)
    }
}

public enum Snapshots {
    /// Newest first.
    public static func decode(_ data: Data) throws -> [ResticSnapshot] {
        struct List: Decodable { var snapshots: [ResticSnapshot]? }
        return (try JSONDecoder().decode(List.self, from: data).snapshots ?? []).sorted { $0.time > $1.time }
    }

    /// A folder's children: folders first, then by name. restic lists the
    /// folder itself as the first entry, which is dropped. nil when the
    /// backup does not hold the folder: Backrest then answers with no entry at
    /// all and no error, where an empty folder still lists itself.
    public static func decodeEntries(_ data: Data, folder: String) throws -> [SnapshotEntry]? {
        struct List: Decodable { var entries: [SnapshotEntry]? }
        let entries = try JSONDecoder().decode(List.self, from: data).entries ?? []
        if entries.isEmpty { return nil }
        return entries.filter { $0.path != folder }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// restic writes nanosecond fractions ("2026-11-09T12:36:32.53385299+01:00"),
    /// which ISO8601DateFormatter does not read, so the fraction is cut to
    /// milliseconds first.
    static func parseDate(_ s: String) -> Date? {
        var text = s
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            let fraction = text[text.index(after: dot)..<zone].prefix(3)
            text = String(text[..<dot]) + "." + fraction.padding(toLength: 3, withPad: "0", startingAt: 0) + String(text[zone...])
        }
        return isoFractional.date(from: text) ?? isoWhole.date(from: text)
    }

    // Built once: a listing parses one date per entry.
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoWhole: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Where "restore next to the original" puts an item: a new folder beside
    /// it, named after it and the snapshot's date, that restic fills with the
    /// item itself. Backrest refuses a target that already exists, so a second
    /// restore of the same version gets a numbered name.
    public static func restoreTarget(for path: String, snapshotTime: Date, exists: (String) -> Bool) -> String {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        let base = "\(url.lastPathComponent) (from \(Format.date(snapshotTime, "yyyy-MM-dd HH.mm")))"
        var candidate = (parent as NSString).appendingPathComponent(base)
        var n = 2
        while exists(candidate) {
            candidate = (parent as NSString).appendingPathComponent("\(base) \(n)")
            n += 1
        }
        return candidate
    }

    /// The first 8 characters, as restic prints a snapshot id.
    public static func shortID(_ id: String) -> String { String(id.prefix(8)) }

    /// The folders from the snapshot root down to `path`, for a breadcrumb:
    /// "/Users/alex/dev" under root "/Users/alex" gives ["/Users/alex", "/Users/alex/dev"].
    /// A folder listing in the order of the clicked column, folders on top
    /// whichever column and direction, as Finder can keep them.
    public static func ordered(_ entries: [SnapshotEntry], by order: KeyPathComparator<SnapshotEntry>?) -> [SnapshotEntry] {
        guard let order else { return entries }
        return entries.sorted { a, b in
            a.isDirectory != b.isDirectory ? a.isDirectory : order.compare(a, b) == .orderedAscending
        }
    }

    public static func breadcrumb(_ path: String, root: String) -> [String] {
        let under = root.hasSuffix("/") ? root : root + "/"
        guard path == root || path.hasPrefix(under) else { return [root] }
        var out = [root]
        var current = root
        for part in path.dropFirst(root.count).split(separator: "/") {
            current += (current.hasSuffix("/") ? "" : "/") + part
            out.append(current)
        }
        return out
    }
}
