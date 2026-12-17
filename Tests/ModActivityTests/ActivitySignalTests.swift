import AppleSauceCore
import Foundation
import MCP
import Testing

@testable import ModActivity

@Suite struct ActivitySignalTests {
    /// The clock of the term memory. A test moves it.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return date
        }
        func advance(_ seconds: TimeInterval) {
            lock.lock()
            date.addTimeInterval(seconds)
            lock.unlock()
        }
    }

    func module(_ store: FakeActivityStore, launches: AppLaunches = AppLaunches(), clock: Clock = Clock())
        -> ActivityModule
    {
        ActivityModule(store: store, launches: launches, sleeper: { _ in }, now: { clock.now() })
    }

    func fake(_ readings: [ProcessReading], dies: Set<String> = []) -> FakeActivityStore {
        var state = FakeActivityStore.State()
        for reading in readings {
            state.details[reading.pid] = ProcessDetail.make(reading)
            state.alive.insert(reading.pid)
        }
        state.diesOn = dies
        return FakeActivityStore(state)
    }

    func refusal(_ module: ActivityModule, _ args: [String: Value]) async -> ToolError? {
        do {
            _ = try await module.call("signal_process", Arguments(args))
            return nil
        } catch {
            return error as? ToolError
        }
    }

    // MARK: refusals

    @Test func refusesPidZeroAndOneWithoutLookingAtTheProcess() async {
        let store = fake([])
        for pid in [0, 1] {
            let error = await refusal(module(store), ["pid": .int(pid)])
            #expect(error?.code == .refused)
            #expect(error?.message.hasPrefix("refused: ") == true)
        }
        #expect(store.read(\.calls).isEmpty)
        #expect(store.read(\.signals).isEmpty)
    }

    @Test func refusesOtherUsersProcesses() async {
        let store = fake([.make(500, "someone", uid: 0)])
        let error = await refusal(module(store), ["pid": 500])
        #expect(error?.code == .refused)
        #expect(error?.message == "refused: someone (pid 500) belongs to another user.")
        #expect(store.read(\.signals).isEmpty && store.read(\.terminated).isEmpty)
    }

    @Test func refusesProtectedNamesPathsAndBundles() async {
        let protected: [ProcessReading] = [
            .make(200, "launchd"), .make(201, "kernel_task"), .make(202, "WindowServer"), .make(203, "loginwindow"),
            .make(204, "Finder", kind: .app), .make(205, "Dock"), .make(206, "SystemUIServer"),
            .make(207, "ControlCenter"),
            .make(208, "Claude", kind: .app, bundle: "com.anthropic.claudefordesktop"),
            .make(209, "Claude Helper", bundle: "com.anthropic.claudefordesktop.helper.Renderer"),
            .make(210, "renamed", path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"),
            .make(
                211, "helper",
                path: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/helper"),
            .make(212, "dock"),
        ]
        let store = fake(protected)
        let activity = module(store)
        for reading in protected {
            let error = await refusal(activity, ["pid": .int(Int(reading.pid))])
            #expect(error?.code == .refused, "\(reading.name)")
            #expect(error?.message.contains("protected") == true, "\(reading.name)")
        }
        #expect(store.read(\.signals).isEmpty && store.read(\.terminated).isEmpty)
    }

    @Test func refusesApplesauceItselfAndItsParent() async {
        let store = fake([.make(100, "applesauce"), .make(90, "node")])
        let own = await refusal(module(store), ["pid": 100])
        #expect(own?.message == "refused: pid 100 is applesauce itself.")
        let parent = await refusal(module(store), ["pid": 90])
        #expect(parent?.message == "refused: pid 90 is the parent process of applesauce.")
        #expect(store.read(\.signals).isEmpty)
    }

    @Test func killNeedsConfirm() async {
        let store = fake([.make(300, "stuck")])
        for args: [String: Value] in [
            ["pid": 300, "signal": "kill"], ["pid": 300, "signal": "kill", "confirm": false],
        ] {
            let error = await refusal(module(store), args)
            #expect(error?.code == .refused)
            #expect(error?.message.contains("confirm") == true)
        }
        #expect(store.read(\.signals).isEmpty)
    }

    @Test func killNeedsAPriorFailedTerm() async {
        let store = fake([.make(300, "stuck")])
        let error = await refusal(module(store), ["pid": 300, "signal": "kill", "confirm": true])
        #expect(error?.code == .refused)
        #expect(error?.message.contains("send term first") == true)
        #expect(store.read(\.signals).isEmpty)
    }

    @Test func aProcessThatIsGoneIsNotFound() async {
        let error = await refusal(module(fake([])), ["pid": 4242])
        #expect(error?.code == .notFound)
    }

    // MARK: term and kill

    @Test func termOnABackgroundProcessSendsSigtermAndReportsTheEnd() async throws {
        let store = fake([.make(300, "worker")], dies: ["term 300"])
        let launches = AppLaunches()
        let result = try await module(store, launches: launches).call("signal_process", Arguments(["pid": 300]))
        #expect(result.text == "terminated worker (300)")
        #expect(store.read(\.signals) == ["term 300"])
        #expect(store.read(\.terminated).isEmpty)
    }

    @Test func termOnARegularAppAsksTheAppToQuit() async throws {
        let store = fake([.make(400, "Notes", kind: .app, bundle: "com.apple.Notes")], dies: ["term 400"])
        let result = try await module(store).call("signal_process", Arguments(["pid": 400]))
        #expect(result.text == "terminated Notes (400)")
        #expect(store.read(\.terminated) == [400])
        #expect(store.read(\.signals).isEmpty)  // an app never gets a raw signal for term
    }

    @Test func aTermThatDoesNotWorkSaysStillRunning() async throws {
        let store = fake([.make(300, "stubborn")])
        let result = try await module(store).call("signal_process", Arguments(["pid": 300, "timeout_seconds": 3]))
        #expect(result.text == "still running after 3s: stubborn (300)")
        #expect(store.read(\.signals) == ["term 300"])
    }

    @Test func killWorksAfterAFailedTermAndNeverSoonerThanTheWindowAllows() async throws {
        let clock = Clock()
        let store = fake([.make(300, "stubborn")], dies: ["kill 300"])
        let activity = module(store, clock: clock)
        _ = try await activity.call("signal_process", Arguments(["pid": 300]))  // term fails
        clock.advance(30)
        let result = try await activity.call(
            "signal_process", Arguments(["pid": 300, "signal": "kill", "confirm": true]))
        #expect(result.text == "terminated stubborn (300)")
        #expect(store.read(\.signals) == ["term 300", "kill 300"])
        // The memory is gone after the kill worked.
        let again = fake([.make(300, "stubborn")])
        let error = await refusal(module(again, clock: clock), ["pid": 300, "signal": "kill", "confirm": true])
        #expect(error?.message.contains("send term first") == true)
    }

    @Test func aTermOlderThanSixtySecondsDoesNotCount() async throws {
        let clock = Clock()
        let store = fake([.make(300, "stubborn")], dies: ["kill 300"])
        let activity = module(store, clock: clock)
        _ = try await activity.call("signal_process", Arguments(["pid": 300]))
        clock.advance(61)
        let error = await refusal(activity, ["pid": 300, "signal": "kill", "confirm": true])
        #expect(error?.message.contains("send term first") == true)
        #expect(store.read(\.signals) == ["term 300"])
    }

    @Test func aTermForOnePidDoesNotAllowAKillOfAnotherOrOfANewProcessWithTheSamePid() async throws {
        let clock = Clock()
        let store = fake([.make(300, "a"), .make(301, "b")])
        let activity = module(store, clock: clock)
        _ = try await activity.call("signal_process", Arguments(["pid": 300]))
        let other = await refusal(activity, ["pid": 301, "signal": "kill", "confirm": true])
        #expect(other?.message.contains("send term first") == true)
        // The pid 300 now belongs to a new process, which started later.
        store.update {
            $0.details[300] = ProcessDetail.make(.make(300, "newcomer", start: Date(timeIntervalSince1970: 2_000_000)))
        }
        let reused = await refusal(activity, ["pid": 300, "signal": "kill", "confirm": true])
        #expect(reused?.message.contains("send term first") == true)
    }

    @Test func aRefusedQuitRequestIsAnError() async {
        var state = fake([.make(400, "Notes", kind: .app, bundle: "com.apple.Notes")]).read { $0 }
        state.appRefusesQuit = true
        let error = await refusal(module(FakeActivityStore(state)), ["pid": 400])
        #expect(error?.code == .internalError)
    }

    @Test func aSuccessfulStopForgetsTheLaunchRecord() async throws {
        let launches = AppLaunches()
        launches.record(LaunchRecord(pid: 400, bundleID: "com.apple.Notes", name: "Notes"))
        let store = fake([.make(400, "Notes", kind: .app, bundle: "com.apple.Notes")], dies: ["term 400"])
        _ = try await module(store, launches: launches).call("signal_process", Arguments(["pid": 400]))
        #expect(launches.count == 0)
    }
}
