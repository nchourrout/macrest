import Foundation
import Testing
@testable import MacRestCore

@Suite struct EngineLoginTests {
    @Test func turnsOnAndKeepsEverythingElse() throws {
        var c = try config()
        #expect(EngineLogin.isOpen(c))
        c["auth"] = .object(["disabled": .bool(true), "users": .array([
            .object(["name": .string("alex"), "passwordBcrypt": .string("a")]),
            .object(["name": .string(EngineLogin.user), "passwordBcrypt": .string("old")]),
        ])])
        #expect(EngineLogin.isOpen(c))
        let on = EngineLogin.enabled(c, hash: "new")
        #expect(!EngineLogin.isOpen(on))
        #expect(on["auth"]?["users"]?.array?.compactMap { $0["passwordBcrypt"]?.string } == ["a", "new"])
        var rest = on
        rest["auth"] = c["auth"]
        #expect(rest == c)
        // No auth at all, or no user, is open too.
        c["auth"] = nil
        #expect(EngineLogin.isOpen(c))
        #expect(!EngineLogin.isOpen(EngineLogin.enabled(c, hash: "h")))
    }

    @Test func basicHeader() {
        #expect(EngineLogin(password: "pw").header == "Basic bWFjcmVzdDpwdw==")
    }
}
