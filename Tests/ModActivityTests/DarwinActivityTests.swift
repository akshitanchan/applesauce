// These tests start short-lived child processes of their own and read the real machine.
// They never signal a process that they did not start. Every child is ended in `defer`.
#if os(macOS)
import AppleSauceCore
import Darwin
import Foundation
import MCP
import Testing

@testable import ModActivity

@Suite(.serialized) struct DarwinActivityTests {
    /// A child process that the test ends at the end of `body`.
    func withChild(
        _ executable: String, _ arguments: [String], environment: [String: String]? = nil,
        _ body: (Process) async throws -> Void
    ) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { Self.end(process.processIdentifier) }
        try await body(process)
    }

    /// Ends a child and reaps it, for 2 seconds at most. `Process.waitUntilExit()` is not used: it can wait forever
    /// in a test process, because no run loop delivers the exit.
    static func end(_ pid: Int32) {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        for _ in 0..<100 {
            let reaped = waitpid(pid, &status, WNOHANG)
            // The pid, or -1 when Foundation reaped the child first.
            if reaped == pid || reaped == -1 { return }
            usleep(20_000)
        }
    }

    static let busy = ["-c", "while :; do :; done"]

    func row(_ output: ToolOutput, pid: Int32) -> [String]? {
        output.text.split(separator: "\n").map(String.init).first { $0.hasPrefix("\(pid) | ") }?.components(
            separatedBy: " | ")
    }

    /// Reads the real store twice, one second apart, and gives the CPU and power of one process.
    func measure(_ pid: Int32, seconds: Double = 1) async throws -> (cpu: Double, watts: Double) {
        let store = DarwinActivityStore()
        let first = try await store.processSnapshot(includeArguments: false)
        try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        let second = try await store.processSnapshot(includeArguments: false)
        let rows = ProcessTable.rows(first: first, second: second, launches: AppLaunches())
        let mine = try #require(rows.first { $0.pid == pid })
        return (mine.cpuPercent ?? -1, mine.powerWatts ?? -1)
    }

    @Test func busyLoopShowsClearlyMorePowerAndCPUThanAnIdleProcess() async throws {
        try await withChild("/bin/sh", Self.busy) { busy in
            try await withChild("/bin/sleep", ["60"]) { idle in
                try await Task.sleep(nanoseconds: 300_000_000)
                let first = try await measure(busy.processIdentifier)
                let second = try await measure(busy.processIdentifier)
                let quiet = try await measure(idle.processIdentifier)
                if first.watts < 0 {
                    // Some Macs, for example the virtual Macs of CI, report no energy. The column is then empty
                    // for every process, never a made-up number.
                    #expect(second.watts < 0 && quiet.watts < 0)
                } else {
                    #expect(first.watts > 0.3, "busy power \(first.watts)")
                    #expect(second.watts > 0.3, "busy power \(second.watts)")
                    #expect(quiet.watts >= 0 && quiet.watts < 0.2, "idle power \(quiet.watts)")
                    #expect(first.watts > quiet.watts * 5)
                    // The same loop twice gives about the same power.
                    #expect(first.watts / second.watts > 0.4 && first.watts / second.watts < 2.5)
                }
                // One busy thread is about 100 percent of one core.
                #expect(first.cpu > 50 && first.cpu < 130, "busy cpu \(first.cpu)")
                #expect(quiet.cpu >= 0 && quiet.cpu < 20, "idle cpu \(quiet.cpu)")
            }
        }
    }

    @Test func memoryIsThePhysicalFootprintFromTheKernel() async throws {
        let store = DarwinActivityStore()
        try await withChild("/bin/sleep", ["60"]) { child in
            let pid = child.processIdentifier
            let snapshot = try await store.processSnapshot(includeArguments: false)
            let reading = try #require(snapshot.processes.first { $0.pid == pid })
            let direct = try #require(DarwinActivityStore.rusage(pid: pid))
            let footprint = try #require(reading.footprint)
            let difference =
                footprint > direct.ri_phys_footprint
                ? footprint - direct.ri_phys_footprint : direct.ri_phys_footprint - footprint
            #expect(difference < 512 * 1024)
            #expect(reading.energyImpactTotal == nil)  // empty, never zero, while the scale is not verified
            #expect(reading.kind != .app)
            #expect(reading.uid == getuid())
        }
    }

    @Test func processInfoRedactsTheEnvironmentOfARealProcess() async throws {
        let activity = ActivityModule(store: DarwinActivityStore())
        var environment = ProcessInfo.processInfo.environment
        environment["APPLESAUCE_TEST_API_KEY"] = "super-secret-value-123"
        environment["APPLESAUCE_TEST_PLAIN"] = "plain-value-456"
        try await withChild("/bin/sleep", ["60"], environment: environment) { child in
            try await Task.sleep(nanoseconds: 200_000_000)
            let args: [String: Value] = [
                "pid": .int(Int(child.processIdentifier)), "include": ["env"], "interval_ms": 250,
            ]
            let result = try await activity.call("process_info", Arguments(args))
            #expect(result.text.contains("APPLESAUCE_TEST_API_KEY=<redacted>"))
            #expect(result.text.contains("APPLESAUCE_TEST_PLAIN=plain-value-456"))
            #expect(!result.text.contains("super-secret-value-123"))
            #expect(result.text.contains("arguments: /bin/sleep 60"))
            #expect(result.text.contains("name: sleep"))
        }
    }

    @Test func processInfoWithoutEnvNeverShowsTheEnvironment() async throws {
        let activity = ActivityModule(store: DarwinActivityStore())
        try await withChild("/bin/sleep", ["60"], environment: ["APPLESAUCE_TEST_PLAIN": "plain-value-456"]) { child in
            let args: [String: Value] = ["pid": .int(Int(child.processIdentifier)), "interval_ms": 250]
            let result = try await activity.call("process_info", Arguments(args))
            #expect(!result.text.contains("plain-value-456"))
        }
    }

    @Test func sampleReturnsWithinItsTimeout() async throws {
        let activity = ActivityModule(store: DarwinActivityStore())
        try await withChild("/bin/sh", Self.busy) { child in
            let started = Date()
            let args: [String: Value] = [
                "pid": .int(Int(child.processIdentifier)), "include": ["sample"], "interval_ms": 250,
            ]
            let result = try await activity.call("process_info", Arguments(args))
            #expect(Date().timeIntervalSince(started) < 25)
            // The sample works for own child processes. If macOS refuses it here, the answer says "unavailable".
            #expect(result.text.contains("sample:") || result.text.contains("unavailable: sample"))
            #expect(result.text.split(separator: "\n").count < 250)
        }
    }

    @Test func signalProcessStopsAChildItStarted() async throws {
        let activity = ActivityModule(store: DarwinActivityStore())
        try await withChild("/bin/sleep", ["60"]) { child in
            let pid = Int(child.processIdentifier)
            let result = try await activity.call("signal_process", Arguments(["pid": .int(pid), "timeout_seconds": 5]))
            #expect(result.text == "terminated sleep (\(pid))")
            #expect(!(await DarwinActivityStore().isAlive(pid: Int32(pid))))
        }
    }

    @Test func signalProcessRefusesItselfItsParentAndRootProcesses() async throws {
        let activity = ActivityModule(store: DarwinActivityStore())
        for pid in [Int(getpid()), Int(getppid()), 1, 0] {
            do {
                _ = try await activity.call("signal_process", Arguments(["pid": .int(pid)]))
                Issue.record("pid \(pid) was not refused")
            } catch let error as ToolError {
                // pid 1 and 0 are refused by number. The parent of the test run can be refused as the parent or as another user's process.
                #expect(error.code == .refused || error.code == .notFound, "pid \(pid): \(error.message)")
            }
        }
    }

    @Test func systemOverviewAnswersQuicklyWithTheDefaultInterval() async throws {
        let activity = ActivityModule(store: DarwinActivityStore())
        let started = Date()
        let result = try await activity.call("system_overview", Arguments([:]))
        // On a normal Mac it takes about 1.2 s (the 1 s interval plus the reads). The bound is wider, because
        // a busy CI Mac is slow. The 2 s target is checked by hand on a real Mac.
        #expect(Date().timeIntervalSince(started) < 8, "took \(Date().timeIntervalSince(started)) s")
        #expect(result.text.split(separator: "\n").count == 9)
    }

    @Test func doctorLinesNameTheEnergySource() {
        let lines = ActivityModule.doctorLines()
        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix("energy source: "))
        #expect(lines[1].hasPrefix("energy impact: "))
    }

    @Test func realStoreReadsThisMachine() async throws {
        let store = DarwinActivityStore()
        let memory = try await store.memory()
        #expect(memory.physicalBytes > 1 << 30)
        #expect([1, 2, 4].contains(memory.pressureLevel))
        let cpu = try await store.cpuSnapshot()
        #expect(cpu.cores.count == ProcessInfo.processInfo.activeProcessorCount)
        let kinds = await store.coreKinds()
        #expect(kinds.count == cpu.cores.count)
        #expect(!(await store.volumes()).isEmpty)
        #expect(try await !store.networkSnapshot().interfaces.isEmpty)
    }
}
#endif
