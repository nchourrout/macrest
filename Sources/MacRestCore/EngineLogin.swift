import Foundation

/// The login MacRest signs in to its own Backrest with. Without one, whatever
/// reaches the port gets the repository password and can add hooks, which run
/// commands: loopback keeps other machines out, but not a web page, since
/// Backrest answers whatever `Host` a request names (DNS rebinding).
public struct EngineLogin: Codable, Sendable, Equatable {
    public static let user = "macrest"
    public var password: String

    public init(password: String = SetupDefaults.password()) { self.password = password }

    /// The `Authorization` header. Backrest ignores it while its login is off.
    public var header: String { "Basic " + Data("\(Self.user):\(password)".utf8).base64EncodedString() }

    /// Backrest answers anyone: its login is off, or has no user.
    public static func isOpen(_ config: JSONValue) -> Bool {
        config["auth"]?["disabled"]?.bool == true || (config["auth"]?["users"]?.array ?? []).isEmpty
    }

    /// `config` with the login on and MacRest's user carrying `hash` (from
    /// Backrest's `HashPassword`). Other users stay.
    public static func enabled(_ config: JSONValue, hash: String) -> JSONValue {
        var config = config
        var auth = config["auth"] ?? .object([:])
        var users = auth["users"]?.array ?? []
        users.removeAll { $0["name"]?.string == user }
        users.append(.object(["name": .string(user), "passwordBcrypt": .string(hash)]))
        auth["users"] = .array(users)
        auth["disabled"] = nil
        config["auth"] = auth
        return config
    }
}
