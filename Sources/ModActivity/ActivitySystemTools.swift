import AppleSauceCore
import Foundation
import MCP

/// A process with one number, for the "top 5" lists.
struct TopProcess: Sendable, Encodable, Equatable {
    var pid: Int32
    var name: String
    var cpuPercent: Double?
    var memoryBytes: UInt64?
    var powerWatts: Double?
    var energyImpact: Double?
    var diskBytesPerSecond: Double?
    var networkBytesPerSecond: Double?
}

extension ActivityModule {
    /// The `count` rows with the highest value of a sort key. It uses all processes that the user can read.
    func top(_ rows: [ProcessRow], by sort: ProcessSort, count: Int) -> [TopProcess] {
        ProcessTable.sorted(rows, by: sort).prefix(count).map {
            TopProcess(
                pid: $0.pid, name: $0.name, cpuPercent: $0.cpuPercent, memoryBytes: $0.memoryBytes,
                powerWatts: $0.powerWatts, energyImpact: $0.energyImpact, diskBytesPerSecond: $0.diskTotalRate,
                networkBytesPerSecond: $0.networkTotalRate)
        }
    }

    /// Only rows that have the number that the sort uses. A process without it is not "top".
    private func ranked(_ rows: [ProcessRow], by sort: ProcessSort, count: Int) -> [TopProcess] {
        let have: (ProcessRow) -> Bool
        switch sort {
        case .cpu: have = { $0.cpuPercent != nil }
        case .memory: have = { $0.memoryBytes != nil }
        case .energy: have = { $0.powerWatts != nil }
        case .disk: have = { $0.diskTotalRate != nil }
        case .network: have = { $0.networkTotalRate != nil }
        default: have = { _ in true }
        }
        return top(rows.filter(have), by: sort, count: count)
    }

    func topLines(_ list: [TopProcess], value: (TopProcess) -> String) -> [String] {
        list.map { "  \($0.pid) | \($0.name) | \(value($0))" }
    }

    // MARK: cpu_status

    private struct CoreLoad: Encodable {
        let core: Int
        let kind: String?
        let userPercent: Double?
        let systemPercent: Double?
        let idlePercent: Double?
    }
    private struct CPUStatus: Encodable {
        let intervalMs: Int
        let userPercent: Double?
        let systemPercent: Double?
        let idlePercent: Double?
        let cores: [CoreLoad]
        let loadAverages: [Double]
        let processCount: Int
        let threadCount: Int
        let thermalState: String
        let top: [TopProcess]
    }

    func cpuStatus(_ args: Arguments) async throws -> ToolOutput {
        let interval = try interval(args)
        let processes1 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let cpu1 = try await backend { try await $0.cpuSnapshot() }
        await sleeper(interval)
        let processes2 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let cpu2 = try await backend { try await $0.cpuSnapshot() }
        let kinds = try await backend { await $0.coreKinds() }
        let load = try await backend { await $0.loadAverages() }
        let thermal = try await backend { await $0.thermalLevel() }

        let cores: [CoreLoad] = zip(cpu1.cores, cpu2.cores).enumerated().map { index, pair in
            CoreLoad(
                core: index, kind: index < kinds.count ? kinds[index]?.rawValue : nil,
                userPercent: Self.userShare(pair.0, pair.1),
                systemPercent: ActivityMath.share(pair.0, pair.1, \.system),
                idlePercent: ActivityMath.share(pair.0, pair.1, \.idle))
        }
        let total1 = Self.sum(cpu1.cores)
        let total2 = Self.sum(cpu2.cores)
        let rows = ProcessTable.rows(first: processes1, second: processes2, launches: launches)
        let result = CPUStatus(
            intervalMs: Int(interval * 1000), userPercent: Self.userShare(total1, total2),
            systemPercent: ActivityMath.share(total1, total2, \.system),
            idlePercent: ActivityMath.share(total1, total2, \.idle), cores: cores, loadAverages: load,
            processCount: processes2.processes.count,
            threadCount: processes2.processes.compactMap(\.threads).reduce(0, +),
            thermalState: thermal.rawValue, top: ranked(rows, by: .cpu, count: 5))

        var lines = [
            "cpu: user \(ActivityFormat.percent(result.userPercent)) | system \(ActivityFormat.percent(result.systemPercent)) | idle \(ActivityFormat.percent(result.idlePercent)) (over \(result.intervalMs) ms)"
        ]
        for core in cores {
            let label = core.kind.map { " (\($0))" } ?? ""
            lines.append(
                "core \(core.core)\(label): user \(ActivityFormat.percent(core.userPercent)) | system \(ActivityFormat.percent(core.systemPercent)) | idle \(ActivityFormat.percent(core.idlePercent))"
            )
        }
        lines.append(
            "load average (1/5/15 min): \(load.map { String(format: "%.2f", $0) }.joined(separator: " "))")
        lines.append(
            "processes: \(result.processCount) | threads: \(result.threadCount) (counted for the processes this user can read)"
        )
        lines.append("thermal state: \(result.thermalState)")
        lines.append("top cpu:")
        lines += topLines(result.top) { ActivityFormat.percent($0.cpuPercent) }
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: result)
    }

    /// User time and nice time together, as top shows it.
    private static func userShare(_ first: CoreTicks, _ second: CoreTicks) -> Double? {
        guard let user = ActivityMath.share(first, second, \.user) else { return nil }
        return user + (ActivityMath.share(first, second, \.nice) ?? 0)
    }

    private static func sum(_ cores: [CoreTicks]) -> CoreTicks {
        cores.reduce(CoreTicks(user: 0, system: 0, idle: 0, nice: 0)) {
            CoreTicks(
                user: $0.user &+ $1.user, system: $0.system &+ $1.system, idle: $0.idle &+ $1.idle,
                nice: $0.nice &+ $1.nice)
        }
    }

    // MARK: memory_status

    private struct MemoryStatus: Encodable {
        let physicalBytes: UInt64
        let usedBytes: UInt64
        let appBytes: UInt64
        let wiredBytes: UInt64
        let compressedBytes: UInt64
        let cachedBytes: UInt64
        let swapUsedBytes: UInt64
        let swapTotalBytes: UInt64
        let pressure: String
        let pageIns: UInt64
        let pageOuts: UInt64
        let swapIns: UInt64
        let swapOuts: UInt64
        let top: [TopProcess]
    }

    func memoryStatus() async throws -> ToolOutput {
        let memory = try await backend { try await $0.memory() }
        let snapshot = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let rows = ProcessTable.rows(first: snapshot, second: snapshot, launches: launches)
        let result = MemoryStatus(
            physicalBytes: memory.physicalBytes, usedBytes: memory.usedBytes, appBytes: memory.appBytes,
            wiredBytes: memory.wiredBytes, compressedBytes: memory.compressedBytes, cachedBytes: memory.cachedBytes,
            swapUsedBytes: memory.swapUsedBytes, swapTotalBytes: memory.swapTotalBytes,
            pressure: MemoryPressure.name(level: memory.pressureLevel), pageIns: memory.pageIns,
            pageOuts: memory.pageOuts, swapIns: memory.swapIns, swapOuts: memory.swapOuts,
            top: ranked(rows, by: .memory, count: 5))
        var lines = [
            "physical memory: \(ActivityFormat.bytes(memory.physicalBytes))",
            "memory used: \(ActivityFormat.bytes(memory.usedBytes))",
            "app memory: \(ActivityFormat.bytes(memory.appBytes))",
            "wired: \(ActivityFormat.bytes(memory.wiredBytes))",
            "compressed: \(ActivityFormat.bytes(memory.compressedBytes))",
            "cached files: \(ActivityFormat.bytes(memory.cachedBytes))",
            "swap used: \(ActivityFormat.bytes(memory.swapUsedBytes)) of \(ActivityFormat.bytes(memory.swapTotalBytes))",
            "memory pressure: \(result.pressure)",
            "page ins/outs since boot: \(memory.pageIns) / \(memory.pageOuts)",
            "swap ins/outs since boot: \(memory.swapIns) / \(memory.swapOuts)",
            "top memory (physical footprint):",
        ]
        lines += topLines(result.top) { ActivityFormat.bytes($0.memoryBytes) }
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: result)
    }

    // MARK: energy_status

    private struct EnergyStatus: Encodable {
        let battery: BatteryInfo?
        let lowPowerMode: Bool
        let bootTime: Date?
        let uptimeSeconds: Double?
        let lastSleep: Date?
        let lastWake: Date?
        let plannedEvents: [PowerEvent]?
        let sleepAssertions: [SleepAssertion]?
        let systemPower: String
        let top: [TopProcess]
    }
    private struct BatteryInfo: Encodable {
        let percent: Int
        let charging: Bool
        let onAc: Bool
        let timeRemainingMinutes: Int?
        let cycleCount: Int?
        let condition: String?
        let maxCapacityPercent: Int?
        let powerWatts: Double?
    }

    func energyStatus(_ args: Arguments) async throws -> ToolOutput {
        let interval = try interval(args)
        let first = try await backend { try await $0.processSnapshot(includeArguments: false) }
        await sleeper(interval)
        let second = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let battery = try await backend { await $0.battery() }
        let times = try await backend { await $0.systemTimes() }
        let sched = await command(.pmsetSched)
        let assertions = await command(.pmsetAssertions)
        let rows = ProcessTable.rows(first: first, second: second, launches: launches)

        // Watts from the battery: millivolts times milliamps, in micro watts.
        let batteryWatts: Double? =
            battery.flatMap { reading in
                guard let volts = reading.voltageMillivolts, let amps = reading.amperageMilliamps else { return nil }
                return Double(volts) * Double(amps) / 1_000_000
            }
        let info = battery.map {
            BatteryInfo(
                percent: $0.percent, charging: $0.charging, onAc: $0.onAC,
                timeRemainingMinutes: $0.timeRemainingMinutes,
                cycleCount: $0.cycleCount, condition: $0.condition, maxCapacityPercent: $0.maxCapacityPercent,
                powerWatts: batteryWatts)
        }
        let events = sched.map { PmsetParser.events($0.stdout) }
        let held = assertions.map { PmsetParser.assertions($0.stdout) }
        let now = Date()
        let result = EnergyStatus(
            battery: info, lowPowerMode: times.lowPowerMode, bootTime: times.boot,
            uptimeSeconds: times.boot.map { now.timeIntervalSince($0) }, lastSleep: times.lastSleep,
            lastWake: times.lastWake, plannedEvents: events, sleepAssertions: held,
            systemPower: "not available", top: ranked(rows, by: .energy, count: 5))

        var lines: [String] = []
        if let battery {
            var parts = [
                "battery: \(battery.percent)%", "charging: \(ActivityFormat.yesNo(battery.charging))",
                "on AC: \(ActivityFormat.yesNo(battery.onAC))",
                "time remaining: \(battery.timeRemainingMinutes.map(ActivityFormat.minutes) ?? "calculating")",
            ]
            parts.append("cycles: \(battery.cycleCount.map(String.init) ?? "not available")")
            parts.append("condition: \(battery.condition ?? "not available")")
            parts.append("max capacity: \(battery.maxCapacityPercent.map { "\($0)%" } ?? "not available")")
            lines.append(parts.joined(separator: " | "))
            if let watts = batteryWatts {
                lines.append(
                    "battery power: \(String(format: "%.1f", abs(watts))) W \(watts < 0 ? "out of" : "into") the battery (voltage times current)"
                )
            }
        } else {
            lines.append("battery: no battery")
        }
        lines.append("low power mode: \(times.lowPowerMode ? "on" : "off")")
        lines.append(
            "uptime: \(times.boot.map { ActivityFormat.duration(seconds: now.timeIntervalSince($0)) } ?? "not available") | boot: \(times.boot.map { ISODate.string($0) } ?? "not available")"
        )
        lines.append("last sleep: \(times.lastSleep.map { ISODate.string($0) } ?? "none since boot")")
        lines.append("last wake: \(times.lastWake.map { ISODate.string($0) } ?? "none since boot")")
        if let events {
            lines.append("planned power events (pmset -g sched): \(events.count)")
            lines += events.map { event in
                let when = event.date.map { ISODate.string($0) } ?? event.detail ?? ""
                return "  \(event.kind)\(event.repeating ? " (repeating)" : "") | \(when) | \(event.owner ?? "")"
            }
        } else {
            lines.append("planned power events (pmset -g sched): unavailable")
        }
        if let held {
            lines.append("assertions that keep the Mac awake (pmset -g assertions): \(held.count)")
            lines += held.map { "  \($0.process) (pid \($0.pid)) | \($0.type) | held \($0.held) | \($0.name)" }
        } else {
            lines.append("assertions that keep the Mac awake (pmset -g assertions): unavailable")
        }
        lines.append("system power (SMC): not available")
        lines.append("cpu, gpu and ane power (IOReport): not available")
        lines.append("top power (measured watts, over \(Int(interval * 1000)) ms):")
        lines += topLines(result.top) {
            "\(ActivityFormat.watts($0.powerWatts)) | energy_impact \($0.energyImpact.map { ActivityFormat.number($0) } ?? "")"
        }
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: result)
    }
}
