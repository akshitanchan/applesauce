import AppleSauceCore
import Foundation
import MCP
import Testing

@testable import ModActivity

@Suite struct ActivityStatusTests {
    func module(_ store: FakeActivityStore, timeout: Double = 30) -> ActivityModule {
        ActivityModule(store: store, launches: AppLaunches(), backendTimeout: timeout, sleeper: { _ in })
    }

    func state(_ edit: (inout FakeActivityStore.State) -> Void = { _ in }) -> FakeActivityStore {
        var state = FakeActivityStore.State()
        state.snapshots = [
            ProcessSnapshot(
                timeNs: 0,
                processes: [
                    .make(1, "a", cpuNs: 0, footprint: 10 << 20, energy: 0, diskRead: 0, diskWritten: 0),
                    .make(2, "b", cpuNs: 0, footprint: 30 << 20, energy: 0, diskRead: 0, diskWritten: 0),
                ]),
            ProcessSnapshot(
                timeNs: 1_000_000_000,
                processes: [
                    .make(
                        1, "a", cpuNs: 200_000_000, footprint: 10 << 20, energy: 1_000_000_000, diskRead: 4096,
                        diskWritten: 0),
                    .make(
                        2, "b", cpuNs: 800_000_000, footprint: 30 << 20, energy: 500_000_000, diskRead: 0,
                        diskWritten: 8192),
                ]),
        ]
        edit(&state)
        return FakeActivityStore(state)
    }

    func text(_ module: ActivityModule, _ tool: String, _ args: [String: Value] = [:]) async throws -> String {
        try await output(module, tool, args).text
    }

    // MARK: cpu_status

    @Test func cpuStatusReportsLoadPerCoreWithKinds() async throws {
        let fake = state {
            $0.cpu = [
                CPUSnapshot(
                    timeNs: 0,
                    cores: [
                        CoreTicks(user: 0, system: 0, idle: 0, nice: 0),
                        CoreTicks(user: 0, system: 0, idle: 0, nice: 0),
                    ]),
                CPUSnapshot(
                    timeNs: 1_000_000_000,
                    cores: [
                        CoreTicks(user: 30, system: 10, idle: 60, nice: 0),
                        CoreTicks(user: 0, system: 0, idle: 100, nice: 0),
                    ]),
            ]
            $0.kinds = [.efficiency, .performance]
            $0.thermal = .fair
        }
        let out = try await text(module(fake), "cpu_status")
        #expect(out.contains("cpu: user 15.0% | system 5.0% | idle 80.0%"))
        #expect(out.contains("core 0 (efficiency): user 30.0% | system 10.0% | idle 60.0%"))
        #expect(out.contains("core 1 (performance): user 0.0% | system 0.0% | idle 100.0%"))
        #expect(out.contains("load average (1/5/15 min): 1.00 2.00 3.00"))
        #expect(out.contains("processes: 2 | threads: 4"))
        #expect(out.contains("thermal state: fair"))
        let top = out.components(separatedBy: "top cpu:\n")[1]
        #expect(top.hasPrefix("  2 | b | 80.0%"))
    }

    @Test func cpuStatusWithoutCoreKindsHasNoLabels() async throws {
        let fake = state {
            let zero = CoreTicks(user: 0, system: 0, idle: 0, nice: 0)
            $0.cpu = [
                CPUSnapshot(timeNs: 0, cores: [zero]),
                CPUSnapshot(timeNs: 1, cores: [CoreTicks(user: 1, system: 0, idle: 1, nice: 0)]),
            ]
        }
        let out = try await text(module(fake), "cpu_status")
        #expect(out.contains("core 0: user"))
    }

    // MARK: memory_status

    @Test func memoryStatusMapsThePressureLevels() async throws {
        for (level, name) in [(1, "normal"), (2, "warning"), (4, "critical")] {
            let fake = state { $0.memory.pressureLevel = level }
            let out = try await text(module(fake), "memory_status")
            #expect(out.contains("memory pressure: \(name)"), "level \(level)")
        }
    }

    @Test func memoryStatusSumsUsedMemoryAndRanksByFootprint() async throws {
        let out = try await text(module(state()), "memory_status")
        #expect(out.contains("physical memory: 16.0 GB"))
        #expect(out.contains("memory used: 7.0 GB"))  // 4 app + 2 wired + 1 compressed
        #expect(out.contains("page ins/outs since boot: 10 / 2"))
        let top = out.components(separatedBy: "top memory (physical footprint):\n")[1]
        #expect(top.hasPrefix("  2 | b | 30.0 MB"))
    }

    // MARK: energy_status

    @Test func energyStatusWithoutABatterySaysSo() async throws {
        let out = try await text(module(state()), "energy_status")
        #expect(out.hasPrefix("battery: no battery"))
        #expect(!out.contains("battery power"))
    }

    @Test func energyStatusForALaptop() async throws {
        let fake = state {
            $0.battery = BatteryReading(
                percent: 40, charging: false, onAC: false, timeRemainingMinutes: 84, cycleCount: 1118,
                condition: "Good",
                maxCapacityPercent: 82, voltageMillivolts: 11_000, amperageMilliamps: -1_500)
            $0.times = SystemTimes(
                boot: Date(timeIntervalSinceNow: -86_400), lastWake: Date(timeIntervalSince1970: 1_790_000_000),
                lastSleep: nil,
                lowPowerMode: true)
            $0.outputs[FakeActivityStore.key(.pmsetSched)] = CommandOutput(stdout: Fixtures.pmsetSched, status: 0)
            $0.outputs[FakeActivityStore.key(.pmsetAssertions)] = CommandOutput(
                stdout: Fixtures.pmsetAssertions, status: 0)
        }
        let out = try await text(module(fake), "energy_status")
        #expect(
            out.contains(
                "battery: 40% | charging: no | on AC: no | time remaining: 1:24 | cycles: 1118 | condition: Good | max capacity: 82%"
            ))
        #expect(out.contains("battery power: 16.5 W out of the battery"))
        #expect(out.contains("low power mode: on"))
        #expect(out.contains("uptime: 1d 0h 0m"))
        #expect(out.contains("last sleep: none since boot"))
        #expect(out.contains("last wake: 2026-"))
        #expect(out.contains("planned power events (pmset -g sched): 2"))
        #expect(out.contains("assertions that keep the Mac awake (pmset -g assertions): 3"))
        #expect(out.contains("caffeinate (pid 8831) | PreventUserIdleSystemSleep"))
        #expect(out.contains("system power (SMC): not available"))
        let top = out.components(separatedBy: "(measured watts, over 1000 ms):\n")[1]
        #expect(top.hasPrefix("  1 | a | 1.00 W | energy_impact "))
    }

    @Test func energyStatusSaysUnavailableWhenPmsetFails() async throws {
        let out = try await text(module(state()), "energy_status")
        #expect(out.contains("(pmset -g sched): unavailable"))
        #expect(out.contains("(pmset -g assertions): unavailable"))
    }

    @Test func energyStatusTopPowerSkipsProcessesWithoutEnergy() async throws {
        let fake = state { state in
            state.snapshots[1].processes[0].energyNanojoules = nil
            state.snapshots[1].processes[1].energyNanojoules = nil
        }
        let out = try await text(module(fake), "energy_status")
        #expect(out.hasSuffix("(measured watts, over 1000 ms):"))
    }

    // MARK: disk_status

    @Test func diskStatusWarnsUnderFifteenPercent() async throws {
        let fake = state {
            $0.volumes = [
                VolumeReading(
                    name: "Macintosh HD", mountPoint: "/", fileSystem: "apfs", totalBytes: 100 << 30,
                    freeBytes: 14 << 30),
                VolumeReading(
                    name: "Backup", mountPoint: "/Volumes/Backup", fileSystem: "exfat", totalBytes: 100 << 30,
                    freeBytes: 15 << 30),
            ]
            $0.disk = [
                DiskCounters(timeNs: 0, readBytes: 1000, writtenBytes: 0, readOps: 0, writeOps: 0),
                DiskCounters(timeNs: 1_000_000_000, readBytes: 3048, writtenBytes: 1024, readOps: 4, writeOps: 2),
            ]
        }
        let out = try await text(module(fake), "disk_status")
        #expect(out.contains("Macintosh HD | / | apfs | total 100.0 GB | free 14.0 GB | 14.0% free | WARNING"))
        let backup = out.split(separator: "\n").first { $0.contains("Backup") }.map(String.init) ?? ""
        #expect(!backup.contains("WARNING"))
        #expect(out.contains("disk read: 2.0 KB/s | disk write: 1.0 KB/s"))
        #expect(out.contains("total read: 3.0 KB | total written: 1.0 KB"))
        let top = out.components(separatedBy: "top disk i/o:\n")[1]
        #expect(top.hasPrefix("  2 | b | 8.0 KB/s"))
    }

    @Test func diskStatusWithoutCountersSaysSo() async throws {
        let out = try await text(module(state()), "disk_status")
        #expect(out.contains("disk i/o: not available"))
    }

    // MARK: network_status

    func iface(_ name: String, up: Bool = true, loopback: Bool = false, _ addresses: [String], _ bytes: UInt64)
        -> InterfaceReading
    {
        InterfaceReading(
            name: name, isUp: up, isLoopback: loopback, addresses: addresses, bytesIn: bytes, bytesOut: bytes / 2,
            packetsIn: bytes / 100, packetsOut: bytes / 200)
    }

    @Test func networkStatusShowsRatesVpnAndTopProcesses() async throws {
        let fake = state {
            $0.networks = [
                NetworkSnapshot(
                    timeNs: 0,
                    interfaces: [
                        iface("en0", ["192.168.0.5"], 1000), iface("utun0", ["100.1.2.3"], 0),
                        iface("utun1", ["fe80::1"], 0), iface("lo0", loopback: true, ["127.0.0.1"], 5),
                    ]),
                NetworkSnapshot(
                    timeNs: 1_000_000_000,
                    interfaces: [
                        iface("en0", ["192.168.0.5"], 3048), iface("utun0", ["100.1.2.3"], 0),
                        iface("utun1", ["fe80::1"], 0), iface("lo0", loopback: true, ["127.0.0.1"], 9000),
                    ]),
            ]
            $0.wifi = "HomeNet"
            $0.outputs[FakeActivityStore.key(.nettop(seconds: 1))] = CommandOutput(stdout: Fixtures.nettop, status: 0)
            $0.outputs[FakeActivityStore.key(.lsofListening)] = CommandOutput(stdout: Fixtures.lsofListening, status: 0)
            $0.snapshots = [
                ProcessSnapshot(timeNs: 0, processes: [.make(420, "mDNSResponder"), .make(42905, "claude")]),
                ProcessSnapshot(
                    timeNs: 1_000_000_000, processes: [.make(420, "mDNSResponder"), .make(42905, "claude")]),
            ]
        }
        let out = try await text(module(fake), "network_status")
        #expect(out.contains("en0 | up | 192.168.0.5 | in 2.0 KB/s out 1.0 KB/s"))
        #expect(out.contains("wifi: HomeNet"))
        #expect(out.contains("vpn interfaces: utun0"))  // utun1 has only an IPv6 link address
        #expect(out.contains("network total: in 2.0 KB/s | out 1.0 KB/s"))  // loopback is left out
        let top = out.components(separatedBy: "top network (nettop):\n")[1]
        // 6534 and 2436 bytes in 1 s
        #expect(top.hasPrefix("  420 | mDNSResponder | 6.4 KB/s\n  42905 | claude | 2.4 KB/s"))
        #expect(out.contains("listening tcp ports: 3"))  // the IPv6 duplicate is dropped
        #expect(out.contains("tunnel-cl (pid 1032) | 127.0.0.1:18765"))
    }

    @Test func networkStatusSaysUnavailableWhenProgramsFail() async throws {
        let fake = state {
            $0.networks = [
                NetworkSnapshot(timeNs: 0, interfaces: []), NetworkSnapshot(timeNs: 1_000_000_000, interfaces: []),
            ]
        }
        let out = try await text(module(fake), "network_status")
        #expect(out.contains("wifi: not available"))
        #expect(out.contains("vpn interfaces: none"))
        #expect(out.contains("top network: unavailable"))
        #expect(out.contains("listening tcp ports: unavailable"))
    }

    // MARK: gpu_status

    @Test func gpuStatusReportsValuesOrNotAvailable() async throws {
        let none = try await text(module(state()), "gpu_status")
        #expect(none == "gpu: not available")
        let fake = state {
            $0.gpus = [
                GPUReading(name: "Apple M2", utilizationPercent: 24, memoryInUseBytes: 145 << 20),
                GPUReading(name: "Other", utilizationPercent: nil, memoryInUseBytes: nil),
            ]
        }
        let out = try await text(module(fake), "gpu_status")
        #expect(out.contains("Apple M2 | utilization: 24.0% | memory in use: 145.0 MB"))
        #expect(out.contains("Other | utilization: not available | memory in use: not available"))
    }

    // MARK: system_overview

    @Test func systemOverviewIsAFewLines() async throws {
        let fake = state {
            let zero = CoreTicks(user: 0, system: 0, idle: 0, nice: 0)
            $0.cpu = [
                CPUSnapshot(timeNs: 0, cores: [zero]),
                CPUSnapshot(timeNs: 1_000_000_000, cores: [CoreTicks(user: 20, system: 10, idle: 70, nice: 0)]),
            ]
            $0.battery = BatteryReading(percent: 80, charging: true, onAC: true, timeRemainingMinutes: 30)
            $0.volumes = [
                VolumeReading(
                    name: "Macintosh HD", mountPoint: "/", fileSystem: "apfs", totalBytes: 200 << 30,
                    freeBytes: 100 << 30)
            ]
            $0.networks = [NetworkSnapshot(timeNs: 0, interfaces: [iface("en0", ["10.0.0.2"], 1)])]
            $0.wifi = "HomeNet"
            $0.times = SystemTimes(
                boot: Date(timeIntervalSinceNow: -7200), lastWake: nil, lastSleep: nil, lowPowerMode: false)
        }
        let out = try await text(module(fake), "system_overview")
        let rows = out.split(separator: "\n").map(String.init)
        #expect(rows.count == 9)
        #expect(rows[0].hasPrefix("cpu: 30.0% busy (user 20.0%, system 10.0%)"))
        #expect(rows[1].contains("pressure normal"))
        #expect(rows[2] == "battery: 80%, charging, on AC, 0:30 to full")
        #expect(rows[3].contains("100.0 GB free of 200.0 GB (50.0% free) on Macintosh HD"))
        #expect(rows[4] == "network: up (en0) | wifi: HomeNet")
        #expect(rows[5].hasPrefix("uptime: 2h 0m"))
        #expect(rows[7].contains("b (pid 2) 80.0%"))
        #expect(rows[8].contains("b (pid 2) 30.0 MB"))
    }

    @Test func systemOverviewForADesktopWithNoNetworkOrBattery() async throws {
        let out = try await text(module(state()), "system_overview")
        #expect(out.contains("battery: no battery"))
        #expect(out.contains("network: down"))
        #expect(out.contains("disk: not available"))
    }

    @Test func systemOverviewUsesOneSharedInterval() async throws {
        let waits = WaitLog()
        let fake = state()
        let activity = ActivityModule(store: fake, launches: AppLaunches(), sleeper: { await waits.add($0) })
        _ = try await output(activity, "system_overview", ["interval_ms": 500])
        #expect(await waits.values == [0.5])
    }
}

actor WaitLog {
    var values: [Double] = []
    func add(_ value: Double) { values.append(value) }
}
