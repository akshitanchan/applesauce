import AppleSauceCore
import Foundation
import MCP
import Testing

@testable import ModSystem

/// `open` with `app` and `hidden`, `running_apps` and `quit_app`. All on a fake store: no real app starts or quits.
@Suite struct AppLifecycleTests {
    func store(_ edit: (inout FakeSystemStore.State) -> Void = { _ in }) -> FakeSystemStore {
        var state = FakeSystemStore.State()
        edit(&state)
        return FakeSystemStore(state)
    }

    func module(_ store: FakeSystemStore, _ launches: AppLaunches, protected: Set<Int32> = [1]) -> SystemModule {
        SystemModule(store: store, launches: launches, protectedPIDs: protected)
    }

    func call(_ module: SystemModule, _ tool: String, _ args: [String: Value]) async throws -> ToolOutput {
        try await module.call(tool, Arguments(args))
    }

    func failure(_ module: SystemModule, _ tool: String, _ args: [String: Value]) async -> ToolError? {
        do {
            _ = try await module.call(tool, Arguments(args))
            return nil
        } catch {
            return error as? ToolError
        }
    }

    // MARK: open

    @Test func openHiddenOnAStoppedAppRecordsIt() async throws {
        let launches = AppLaunches()
        let fake = store()
        let output = try await call(module(fake, launches), "open", ["app": "TextEdit", "hidden": true])
        #expect(output.text == "opened TextEdit (com.apple.TextEdit, 501) | was_running: no | hidden: yes")
        #expect(launches.contains(pid: 501, bundleID: "com.apple.TextEdit"))
        #expect(fake.read(\.openCalls).first?.hidden == true)
    }

    @Test func openOnARunningAppDoesNotRecordIt() async throws {
        let launches = AppLaunches()
        let fake = store {
            $0.running = [RunningApp(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 77, hidden: false)]
        }
        let output = try await call(module(fake, launches), "open", ["app": "com.apple.TextEdit", "hidden": true])
        #expect(output.text == "opened TextEdit (com.apple.TextEdit, 77) | was_running: yes | hidden: no")
        #expect(launches.count == 0)
    }

    @Test func openAFileWithAHandlerThatStartsRecordsTheHandler() async throws {
        let launches = AppLaunches()
        let fake = store { $0.itemHandler = ("Preview", "com.apple.Preview", 900) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lifecycle-\(UUID()).txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try await call(module(fake, launches), "open", ["path": .string(file.path), "hidden": true])
        #expect(output.text.hasPrefix("Opened \(file.path).\nopened Preview (com.apple.Preview, 900)"))
        #expect(launches.contains(pid: 900, bundleID: "com.apple.Preview"))
    }

    @Test func openNeedsExactlyOneTarget() async throws {
        let fake = store()
        let launches = AppLaunches()
        for args: [String: Value] in [
            [:], ["app": "TextEdit", "url": "https://example.com"], ["app": "  "],
            ["app": "TextEdit", "hidden": "yes"],
        ] {
            let error = await failure(module(fake, launches), "open", args)
            #expect(error?.code == .invalidInput, "\(args)")
        }
        #expect(fake.read(\.calls).isEmpty)
        let missing = await failure(module(fake, launches), "open", ["app": "No Such App"])
        #expect(missing?.code == .notFound)
    }

    // MARK: running_apps

    @Test func runningAppsShowsWhichAppsApplesauceStarted() async throws {
        let launches = AppLaunches()
        let fake = store {
            $0.running = [RunningApp(name: "Safari", bundleID: "com.apple.Safari", pid: 10, hidden: false)]
        }
        let system = module(fake, launches)
        _ = try await call(system, "open", ["app": "TextEdit", "hidden": true])
        let output = try await call(system, "running_apps", [:])
        #expect(
            output.text == """
                Safari | com.apple.Safari | 10 | hidden: no | launched_by_applesauce: no
                TextEdit | com.apple.TextEdit | 501 | hidden: yes | launched_by_applesauce: yes
                """)
    }

    // MARK: quit_app

    @Test func quitsAnAppThatOpenStarted() async throws {
        let launches = AppLaunches()
        let fake = store()
        let system = module(fake, launches)
        _ = try await call(system, "open", ["app": "TextEdit", "hidden": true])
        let output = try await call(system, "quit_app", ["app": "TextEdit"])
        #expect(output.text == "quit TextEdit (501)")
        #expect(fake.read(\.terminated) == [501])
        #expect(launches.count == 0)
    }

    @Test func refusesAnAppThatApplesauceDidNotStart() async throws {
        let launches = AppLaunches()
        let fake = store {
            $0.running = [RunningApp(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 77, hidden: false)]
        }
        let system = module(fake, launches)
        // `open` on the running app does not make it applesauce's.
        _ = try await call(system, "open", ["app": "TextEdit", "hidden": true])
        let error = await failure(system, "quit_app", ["app": "TextEdit"])
        #expect(error?.code == .refused)
        #expect(error?.message == "refused: TextEdit was not opened by applesauce.")
        #expect(fake.read(\.terminated).isEmpty)
        // The person can ask for it.
        let output = try await call(system, "quit_app", ["app": "TextEdit", "only_if_launched_by_applesauce": false])
        #expect(output.text == "quit TextEdit (77)")
    }

    @Test func aPidThatMacOSGaveToAnotherAppDoesNotCount() async throws {
        let launches = AppLaunches()
        launches.record(LaunchRecord(pid: 77, bundleID: "com.apple.Notes", name: "Notes"))
        let fake = store {
            $0.running = [RunningApp(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 77, hidden: false)]
        }
        let error = await failure(module(fake, launches), "quit_app", ["app": "TextEdit"])
        #expect(error?.code == .refused)
    }

    @Test func refusesProtectedApps() async throws {
        let launches = AppLaunches()
        let protectedApps: [(String, String, Int32)] = [
            ("Finder", "com.apple.finder", 20), ("Dock", "com.apple.dock", 21),
            ("Claude", "com.anthropic.claudefordesktop", 22), ("Control Center", "com.apple.controlcenter", 23),
            ("Host", "com.example.host", 1),
        ]
        let fake = store {
            $0.running = protectedApps.map { RunningApp(name: $0.0, bundleID: $0.1, pid: $0.2, hidden: false) }
        }
        for app in protectedApps { launches.record(LaunchRecord(pid: app.2, bundleID: app.1, name: app.0)) }
        let system = module(fake, launches, protected: [1])
        for name in ["Finder", "com.apple.dock", "Claude", "Control Center", "Host", "loginwindow", "WindowServer"] {
            let error = await failure(
                system, "quit_app", ["app": .string(name), "only_if_launched_by_applesauce": false])
            #expect(error?.code == .refused, "\(name)")
            #expect(error?.message.hasSuffix("is protected.") == true, "\(name)")
        }
        #expect(fake.read(\.terminated).isEmpty)
    }

    @Test func notRunningAndStillRunning() async throws {
        let launches = AppLaunches()
        let gone = try await call(module(store(), launches), "quit_app", ["app": "TextEdit"])
        #expect(gone.text == "not running: TextEdit")

        launches.record(LaunchRecord(pid: 501, bundleID: "com.apple.TextEdit", name: "TextEdit"))
        let fake = store {
            $0.running = [RunningApp(name: "TextEdit", bundleID: "com.apple.TextEdit", pid: 501, hidden: true)]
            $0.stubborn = [501]
        }
        let error = await failure(module(fake, launches), "quit_app", ["app": "TextEdit", "timeout_seconds": 2])
        #expect(error?.code == .timeout)
        #expect(error?.message == "still running after 2s: TextEdit")
        // It stays recorded, so a later quit may try again.
        #expect(launches.count == 1)
    }

    @Test func quitAppChecksItsInput() async throws {
        let fake = store()
        for args: [String: Value] in [
            [:], ["app": ""], ["app": "TextEdit", "timeout_seconds": 31], ["app": "TextEdit", "timeout_seconds": 0],
            ["app": "TextEdit", "only_if_launched_by_applesauce": "no"],
        ] {
            let error = await failure(module(fake, AppLaunches()), "quit_app", args)
            #expect(error?.code == .invalidInput, "\(args)")
        }
        #expect(fake.read(\.calls).isEmpty)
    }

    @Test func theStoreHasNoForceQuit() {
        // A force quit would lose unsaved work. The store protocol offers only terminate.
        let source = try? String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../Sources/ModSystem/AppKitSystemStore.swift"), encoding: .utf8)
        #expect(source?.contains("forceTerminate") == false)
    }
}
