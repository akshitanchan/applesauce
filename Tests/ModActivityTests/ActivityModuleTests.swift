import AppleSauceCore
import Foundation
import MCP
import Testing

@testable import ModActivity

@Suite struct ActivityModuleTests {
    let start = Date(timeIntervalSince1970: 1_000_000)

    func module(_ store: FakeActivityStore, launches: AppLaunches = AppLaunches(), timeout: Double = 30)
        -> ActivityModule
    {
        ActivityModule(store: store, launches: launches, backendTimeout: timeout, sleeper: { _ in })
    }

    func failure(_ module: ActivityModule, _ tool: String, _ args: [String: Value]) async -> ToolError? {
        do {
            _ = try await module.call(tool, Arguments(args))
            return nil
        } catch {
            return error as? ToolError
        }
    }

    /// Two snapshots one second apart. Process 10 is busy, 20 is idle, 30 has no readings.
    func twoSnapshots(_ edit: (inout FakeActivityStore.State) -> Void = { _ in }) -> FakeActivityStore {
        var state = FakeActivityStore.State()
        let first = [
            ProcessReading.make(
                10, "Busy", kind: .app, bundle: "com.example.busy", cpuNs: 0, footprint: 100 << 20, energy: 0,
                diskRead: 0, diskWritten: 0),
            ProcessReading.make(20, "idle", cpuNs: 1_000_000, footprint: 300 << 20, energy: 1000),
            ProcessReading.make(
                30, "rootd", uid: 0, cpuNs: nil, footprint: nil, energy: nil, diskRead: nil, diskWritten: nil),
        ]
        let second = [
            ProcessReading.make(
                10, "Busy", kind: .app, bundle: "com.example.busy", cpuNs: 900_000_000, footprint: 120 << 20,
                energy: 4_000_000_000, diskRead: 2048, diskWritten: 1024),
            ProcessReading.make(20, "idle", cpuNs: 2_000_000, footprint: 300 << 20, energy: 2000),
            ProcessReading.make(
                30, "rootd", uid: 0, cpuNs: nil, footprint: nil, energy: nil, diskRead: nil, diskWritten: nil),
        ]
        state.snapshots = [
            ProcessSnapshot(timeNs: 1_000_000_000, processes: first),
            ProcessSnapshot(timeNs: 2_000_000_000, processes: second),
        ]
        edit(&state)
        return FakeActivityStore(state)
    }

    func lines(_ output: ToolOutput) -> [String] { output.text.split(separator: "\n").map(String.init) }

    // MARK: tools and input

    @Test func toolNamesAndFlags() {
        let tools = ActivityModule.toolSpecs
        #expect(
            tools.map(\.tool.name) == [
                "processes", "process_info", "cpu_status", "memory_status", "energy_status", "disk_status",
                "network_status", "gpu_status", "system_overview", "signal_process",
            ])
        #expect(tools.filter(\.isWrite).map(\.tool.name) == ["signal_process"])
        #expect(tools.filter { $0.tool.annotations.destructiveHint == true }.map(\.tool.name) == ["signal_process"])
        #expect(ActivityModule.requiredPermissions.isEmpty)
        let description = tools.first { $0.tool.name == "signal_process" }?.tool.description ?? ""
        #expect(description.contains("Use only when the person asks to stop a specific process"))
        #expect(description.contains("Scheduled runs use quit_app for apps they opened, never this"))
        #expect(!tools.contains { $0.tool.name == "quit_app" })
    }

    @Test func badInputNeverReachesTheStore() async throws {
        let fake = twoSnapshots()
        let activity = module(fake)
        let bad: [(String, [String: Value])] = [
            ("processes", ["sort": "speed"]),
            ("processes", ["limit": 0]),
            ("processes", ["limit": 501]),
            ("processes", ["interval_ms": 100]),
            ("processes", ["interval_ms": 6000]),
            ("processes", ["user_only": "yes"]),
            ("processes", ["filter": 3]),
            ("cpu_status", ["interval_ms": 1]),
            ("process_info", [:]),
            ("process_info", ["pid": -1]),
            ("process_info", ["pid": 5, "include": ["everything"]]),
            ("process_info", ["pid": 5, "include": "env"]),
            ("signal_process", [:]),
            ("signal_process", ["pid": -5]),
            ("signal_process", ["pid": 5, "signal": "hup"]),
            ("signal_process", ["pid": 5, "timeout_seconds": 31]),
            ("signal_process", ["pid": 5, "confirm": "yes"]),
        ]
        for (tool, args) in bad {
            let error = await failure(activity, tool, args)
            #expect(error?.code == .invalidInput, "\(tool) \(args)")
        }
        #expect(fake.read(\.calls).isEmpty)
        #expect(await failure(activity, "nope", [:])?.code == .unknownTool)
    }

    // MARK: processes

    @Test func processesComputeRatesFromTwoReadings() async throws {
        let result = try await output(module(twoSnapshots()), "processes")
        let rows = lines(result)
        #expect(rows[0].hasPrefix("pid | name | user | cpu%"))
        let busy = rows[1].components(separatedBy: " | ")
        #expect(busy[0] == "10")
        #expect(busy[3] == "90.0%")  // 0.9 s of CPU in 1 s
        #expect(busy[5] == "120.0 MB")  // the footprint, not a resident size
        #expect(busy[7] == "4.00 W")  // 4 billion nJ in 1 s
        #expect(busy[8] == "")  // energy_impact is empty, not zero
        #expect(busy[9] == "2.0 KB/s / 1.0 KB/s")
        #expect(busy[10] == "")  // no network column unless sort is network
        #expect(busy[12] == "app")
        #expect(busy[13] == "no")
        #expect(rows.last?.hasPrefix("processes: 2 of 2") == true)  // the root process is not the user's
    }

    @Test func processesPayloadHasRawNumbers() async throws {
        let result = try await output(module(twoSnapshots()), "processes", ["limit": 1])
        let first = result.structured?.objectValue?["processes"]?.arrayValue?.first?.objectValue
        #expect(first?["pid"]?.intValue == 10)
        #expect(first?["memory_bytes"]?.intValue == 120 << 20)
        #expect(first?["energy_impact"] == nil)
        let cpu: Value? = first?["cpu_percent"]
        let whole: Double? = cpu?.intValue.map { Double($0) }
        let percent: Double = cpu?.doubleValue ?? whole ?? 0
        #expect(abs(percent - 90) < 0.001)
    }

    @Test func memoryIsTheFootprintOfTheSecondReading() async throws {
        let result = try await output(module(twoSnapshots()), "processes", ["sort": "memory"])
        let rows = lines(result)
        #expect(rows[1].hasPrefix("20 | idle"))
        #expect(rows[1].contains("300.0 MB"))
    }

    @Test func processesSortAndLimit() async throws {
        let activity = module(twoSnapshots())
        func pids(_ args: [String: Value]) async throws -> [String] {
            let result = try await output(activity, "processes", args)
            return lines(result).dropFirst().dropLast().map { $0.components(separatedBy: " | ")[0] }
        }
        #expect(try await pids(["sort": "cpu"]) == ["10", "20"])
        #expect(try await pids(["sort": "energy"]) == ["10", "20"])
        #expect(try await pids(["sort": "disk"]) == ["10", "20"])
        #expect(try await pids(["sort": "name"]) == ["10", "20"])
        #expect(try await pids(["sort": "pid"]) == ["10", "20"])
        #expect(try await pids(["sort": "memory", "limit": 1]) == ["20"])
        #expect(try await pids(["sort": "name", "limit": 1]) == ["10"])
    }

    @Test func processesFilterByNameBundleAndCommand() async throws {
        let fake = twoSnapshots { state in
            let args = ["/usr/bin/sleepy", "--mode", "deep"]
            state.snapshots[1].processes[1].arguments = args
        }
        let activity = module(fake)
        func pids(_ filter: String) async throws -> [String] {
            let result = try await output(activity, "processes", ["filter": .string(filter)])
            return lines(result).dropFirst().dropLast().map { $0.components(separatedBy: " | ")[0] }
        }
        #expect(try await pids("BUSY") == ["10"])  // name, case does not matter
        #expect(try await pids("com.example") == ["10"])  // bundle id
        #expect(try await pids("--mode deep") == ["20"])  // command line
        #expect(try await pids("nothing") == [])
        #expect(fake.read(\.calls).contains("processSnapshot(arguments: true)"))
    }

    @Test func userOnlyAndAppsOnly() async throws {
        let activity = module(twoSnapshots())
        let all = try await output(activity, "processes", ["user_only": false])
        #expect(lines(all).last?.hasPrefix("processes: 3 of 3") == true)
        let apps = try await output(activity, "processes", ["apps_only": true])
        #expect(lines(apps).last?.hasPrefix("processes: 1 of 1") == true)
    }

    @Test func missingNumbersSortLastAndStayEmpty() async throws {
        let result = try await output(module(twoSnapshots()), "processes", ["user_only": false, "sort": "memory"])
        let rows = lines(result)
        #expect(rows[3].hasPrefix("30 | rootd"))
        let root = rows[3].components(separatedBy: " | ")
        #expect(root[3] == "" && root[5] == "" && root[7] == "")  // cpu, memory and power are empty, not zero
    }

    @Test func aProcessThatRestartedGetsNoRate() async throws {
        let fake = twoSnapshots { state in
            state.snapshots[1].processes[0].startTime = Date(timeIntervalSince1970: 2_000_000)
        }
        let result = try await output(module(fake), "processes", ["sort": "pid"])
        let busy = lines(result)[1].components(separatedBy: " | ")
        #expect(busy[3] == "")
    }

    @Test func energyImpactShowsOnlyWhenTheStoreGivesIt() async throws {
        let fake = twoSnapshots { state in
            state.snapshots[0].processes[0].energyImpactTotal = 10
            state.snapshots[1].processes[0].energyImpactTotal = 60
        }
        let result = try await output(module(fake), "processes", ["sort": "pid"])
        #expect(lines(result)[1].components(separatedBy: " | ")[8] == "50.0")
        #expect(lines(result)[2].components(separatedBy: " | ")[8] == "")
    }

    @Test func launchedByApplesauceReadsTheSharedList() async throws {
        let launches = AppLaunches()
        launches.record(LaunchRecord(pid: 10, bundleID: "com.example.busy", name: "Busy"))
        let result = try await output(module(twoSnapshots(), launches: launches), "processes", ["sort": "pid"])
        #expect(lines(result)[1].hasSuffix("| yes"))
        let other = AppLaunches()
        other.record(LaunchRecord(pid: 10, bundleID: "com.other", name: "Other"))
        let again = try await output(module(twoSnapshots(), launches: other), "processes", ["sort": "pid"])
        #expect(lines(again)[1].hasSuffix("| no"))
    }

    @Test func networkColumnsFillOnlyForSortNetwork() async throws {
        let fake = twoSnapshots { state in
            state.outputs[FakeActivityStore.key(.nettop(seconds: 1))] = CommandOutput(
                stdout:
                    ",bytes_in,bytes_out,\nBusy.10,1000,0,\nidle.20,0,0,\n,bytes_in,bytes_out,\nBusy.10,3000,500,\nidle.20,0,0,\n",
                status: 0)
        }
        let result = try await output(module(fake), "processes", ["sort": "network"])
        let busy = lines(result)[1].components(separatedBy: " | ")
        #expect(busy[0] == "10")
        #expect(busy[10] == "2.0 KB/s / 500 B/s")
        #expect(fake.read(\.calls).contains("output(nettop(seconds: 1))"))
        let cpuSorted = twoSnapshots()
        _ = try await output(module(cpuSorted), "processes")
        #expect(!cpuSorted.read(\.calls).contains { $0.hasPrefix("output(") })
    }

    @Test func nettopFailureLeavesNetworkEmptyWithANote() async throws {
        let result = try await output(module(twoSnapshots()), "processes", ["sort": "network"])
        #expect(result.text.contains("network: unavailable"))
    }

    @Test func aSlowNettopGivesUnavailableAndDoesNotHang() async throws {
        // The fake nettop takes 60 s. A call that ends well before that did not wait for it.
        // The bound is wide, because a busy CI Mac can be slow.
        let fake = twoSnapshots { $0.outputDelay = 60 }
        let started = Date()
        let result = try await output(module(fake, timeout: 0.2), "processes", ["sort": "network"])
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(result.text.contains("network: unavailable"))
    }

    // MARK: process_info

    func infoStore(env: [EnvironmentVariable]? = nil) -> FakeActivityStore {
        var state = FakeActivityStore.State()
        var first = ProcessReading.make(
            10, "Busy", kind: .app, bundle: "com.example.busy", path: "/Applications/Busy.app/Contents/MacOS/Busy",
            cpuNs: 0, footprint: 50 << 20, energy: 0, arguments: ["Busy", "-x"])
        var second = first
        second.cpuTimeNs = 500_000_000
        second.energyNanojoules = 2_000_000_000
        first.parentPID = 1
        state.details[10] = ProcessDetail.make(first, timeNs: 1_000_000_000, environment: env)
        state.details[10]?.privateBytes = nil
        state.details[10]?.residentBytes = 60 << 20
        // The module reads detail twice. The fake gives the same object, so the CPU rate is checked in the real store tests.
        state.details[1] = ProcessDetail.make(ProcessReading.make(1, "launchd", uid: 0))
        state.outputs[FakeActivityStore.key(.lsofFiles(pid: 10))] = CommandOutput(stdout: Fixtures.lsofFiles, status: 0)
        state.outputs[FakeActivityStore.key(.lsofSockets(pid: 10))] = CommandOutput(
            stdout: Fixtures.lsofSockets, status: 0)
        state.outputs[FakeActivityStore.key(.sample(pid: 10))] = CommandOutput(stdout: Fixtures.sample, status: 0)
        return FakeActivityStore(state)
    }

    @Test func processInfoShowsTheBasicsAndNothingElseByDefault() async throws {
        let fake = infoStore(env: [EnvironmentVariable(name: "HOME", value: "/x")])
        let result = try await output(module(fake), "process_info", ["pid": 10])
        #expect(result.text.contains("name: Busy"))
        #expect(result.text.contains("bundle_id: com.example.busy"))
        #expect(result.text.contains("arguments: Busy -x"))
        #expect(result.text.contains("parent: 1 (launchd)"))
        #expect(result.text.contains("memory_footprint: 50.0 MB"))
        #expect(result.text.contains("real_memory: 60.0 MB"))
        #expect(result.text.contains("mach_ports: not available"))
        #expect(!result.text.contains("open_files"))
        #expect(!result.text.contains("env:"))
        #expect(!fake.read(\.calls).contains { $0.hasPrefix("output(") })
    }

    @Test func processInfoRedactsSecretEnvironmentValues() async throws {
        let env = [
            EnvironmentVariable(name: "HOME", value: "/Users/aki"),
            EnvironmentVariable(name: "OPENAI_API_KEY", value: "sk-live-123"),
            EnvironmentVariable(name: "gh_token", value: "ghp_abc"),
        ]
        let result = try await output(module(infoStore(env: env)), "process_info", ["pid": 10, "include": ["env"]])
        #expect(result.text.contains("HOME=/Users/aki"))
        #expect(result.text.contains("OPENAI_API_KEY=<redacted>"))
        #expect(result.text.contains("gh_token=<redacted>"))
        #expect(!result.text.contains("sk-live-123"))
        #expect(!result.text.contains("ghp_abc"))
        let payload = result.structured?.objectValue?["environment"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(!payload.joined().contains("sk-live-123"))
    }

    @Test func processInfoIncludesFilesPortsAndSample() async throws {
        let result = try await output(
            module(infoStore()), "process_info", ["pid": 10, "include": ["open_files", "ports", "sample"]])
        #expect(result.text.contains("open_files: 5"))
        #expect(result.text.contains("cwd | DIR | /private/tmp/scratch dir"))
        #expect(result.text.contains("ports: 2"))
        #expect(result.text.contains("TCP | 192.168.0.185:58028->160.79.104.10:443 | ESTABLISHED"))
        #expect(result.text.contains("sample:"))
        #expect(result.text.contains("Thread_6412331"))
    }

    @Test func processInfoSaysUnavailableWhenAProgramFails() async throws {
        var state = infoStore().read { $0 }
        state.outputs = [:]
        let result = try await output(
            module(FakeActivityStore(state)), "process_info",
            ["pid": 10, "include": ["open_files", "ports", "sample"]])
        #expect(result.text.contains("unavailable:"))
        #expect(result.text.contains("open files"))
        #expect(result.text.contains("sample"))
    }

    @Test func processInfoForAMissingPidIsNotFound() async throws {
        let error = await failure(module(infoStore()), "process_info", ["pid": 4242])
        #expect(error?.code == .notFound)
    }

    @Test func processInfoSampleIsCappedAtTheLineLimit() async throws {
        var state = infoStore().read { $0 }
        let many =
            "Call graph:\n" + (0..<400).map { "    \($0) frame" }.joined(separator: "\n")
            + "\n\nTotal number in stack\n"
        state.outputs[FakeActivityStore.key(.sample(pid: 10))] = CommandOutput(stdout: many, status: 0)
        let result = try await output(
            module(FakeActivityStore(state)), "process_info", ["pid": 10, "include": ["sample"]])
        let sample = result.structured?.objectValue?["sample_lines"]?.arrayValue ?? []
        #expect(sample.count == 151)  // 150 lines and the [truncated] marker
        #expect(sample.last?.stringValue == "[truncated]")
    }
}
