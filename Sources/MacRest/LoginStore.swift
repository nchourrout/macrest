import Foundation
import MacRestCore

/// Where the engine's login is kept: a file only this account can read, like
/// Backrest's own config beside which it adds no exposure. Not the keychain:
/// MacRest is ad-hoc signed, so each update is a new app to the keychain and
/// macOS would ask before letting it read the entry.
enum LoginStore {
    private static let file = URL.applicationSupportDirectory.appending(path: "MacRest/engine-login.json")
    private static let cache = Cache()

    /// nil for another Backrest (`MACREST_BACKREST_URL`), which must not be
    /// sent this one's password.
    static var current: EngineLogin? {
        Links.usesExternalBackrest ? nil : cache.value { try? JSONDecoder().decode(EngineLogin.self, from: Data(contentsOf: file)) }
    }

    static func save(_ login: EngineLogin) throws {
        try PrivateFile.write(try JSONEncoder().encode(login), to: file)
        cache.set(login)
    }

    /// Every request asks for the login: the file is read once.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var login: EngineLogin?

        func value(_ read: () -> EngineLogin?) -> EngineLogin? {
            lock.withLock {
                if login == nil { login = read() }
                return login
            }
        }

        func set(_ new: EngineLogin) { lock.withLock { login = new } }
    }
}

enum PrivateFile {
    /// Replaces `url` in one step, never readable by another account, not
    /// even while it is being written.
    static func write(_ data: Data, to url: URL) throws {
        // A config kept elsewhere through a symlink stays one.
        let url = url.resolvingSymlinksInPath()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw Failure("Could not write to \(dir.path).")
        }
        guard rename(temp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw Failure("Could not write \(url.path).")
        }
    }
}
