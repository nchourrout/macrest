#if DEBUG
import Foundation
import MacRestCore

/// `MacRest --check-engine` takes a machine with no Backrest from nothing to a
/// backup, then breaks the login and the service definition and has MacRest
/// repair them. It runs the app's own code against launchd and the pinned
/// Backrest, which unit tests cannot. Debug builds only, and only in CI: it
/// installs an engine and rewrites its config.
@MainActor
enum EngineCheck {
    static func run() async -> Int32 {
        let engine = EngineService.shared, model = AppModel.shared, paths = engine.paths
        let agent = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/LaunchAgents/\(EngineAgent.label).plist"
        guard ProcessInfo.processInfo.environment["CI"] == "true", !Links.usesExternalBackrest,
              ![agent, paths.config].contains(where: FileManager.default.fileExists), await status() == 0
        else {
            print("Refused: this needs CI=true and a machine without Backrest.")
            return 2
        }
        do {
            await engine.ensure()
            // The first start also downloads restic, which can outlast MacRest's wait.
            await wait(60) { await model.reload(); return engine.state == .running }
            try expect("a fresh install starts the engine", engine.state == .running, "\(engine.state)")

            await wait(20) { await model.reload(); return await status() == 401 }
            try expect("the login is on: a request without it is refused", await status() == 401, "HTTP \(await status())")
            try expect("MacRest still gets in", model.loadError == nil, model.loadError)

            let work = FileManager.default.temporaryDirectory.appending(path: "engine-check-\(UUID().uuidString)")
            let source = work.appending(path: "source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: source.appending(path: "file"))
            try await model.setUp(.init(uri: work.appending(path: "storage").path, password: "engine-check", instance: "engine-check",
                                        paths: [source.path], everyHours: 24, autoUnlock: true))
            await wait(60) { await model.refreshActivity(); return model.overview?.ok == 1 }
            try expect("the setup makes a first backup", model.overview?.ok == 1, model.overview?.title)

            var before = pid()
            await engine.restart()
            try expect("Restart brings up a new engine", engine.state == .running && pid() != before && pid() != nil, "\(engine.state)")

            // As an update that changes the service definition finds it.
            before = pid()
            let current = NSDictionary(contentsOfFile: agent)
            let stale = NSMutableDictionary(dictionary: current ?? [:])
            stale["ProcessType"] = "Background"
            try stale.write(to: URL(fileURLWithPath: agent))
            await engine.ensure()
            try expect("an outdated service is rewritten and restarted",
                       engine.state == .running && pid() != before && pid() != nil && NSDictionary(contentsOfFile: agent) == current,
                       "\(engine.state)")

            try LoginStore.save(EngineLogin(password: "wrong"))
            await engine.ensure()
            try expect("a wrong login shows as locked", engine.state == .locked, "\(engine.state)")

            await engine.resetLogin()
            await model.reload()
            try expect("Reset Login gets back in", engine.state == .running && model.loadError == nil, "\(engine.state) \(model.loadError ?? "")")
            try expect("the settings survived the reset", model.savedPlan?.paths == [source.path], "\(model.savedPlan?.paths ?? [])")
            try expect("the login is still required", await status() == 401, "HTTP \(await status())")
            return 0
        } catch {
            print("FAILED: \(error.localizedDescription)")
            return 1
        }
    }

    private static func expect(_ what: String, _ ok: Bool, _ found: String?) throws {
        guard ok else { throw Failure("\(what). Found: \(found ?? "nothing")") }
        print("ok: \(what)")
    }

    private static func wait(_ seconds: Double, until done: () async -> Bool) async {
        let end = Date.now.addingTimeInterval(seconds)
        while !(await done()), .now < end { try? await Task.sleep(for: .milliseconds(500)) }
    }

    /// What a client without the login gets, or 0 when nothing answers.
    private static func status() async -> Int {
        var request = URLRequest(url: URL(string: "\(Links.backrestURL)/v1.Backrest/GetConfig")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        return ((try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// The engine's process, from launchd.
    private static func pid() -> String? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(EngineAgent.label)"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("pid = ") }
    }
}
#endif
