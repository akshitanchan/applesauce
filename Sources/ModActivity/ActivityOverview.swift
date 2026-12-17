import AppleSauceCore
import Foundation
import MCP

extension ActivityModule {
    private struct Overview: Encodable {
        let cpuBusyPercent: Double?
        let cpuUserPercent: Double?
        let cpuSystemPercent: Double?
        let loadAverages: [Double]
        let memoryPressure: String
        let memoryUsedBytes: UInt64
        let physicalBytes: UInt64
        let swapUsedBytes: UInt64
        let battery: String
        let diskFreeBytes: UInt64?
        let diskTotalBytes: UInt64?
        let diskName: String?
        let networkUp: Bool
        let networkInterface: String?
        let wifi: String
        let uptimeSeconds: Double?
        let lastWake: Date?
        let thermalState: String
        let topCpu: [TopProcess]
        let topMemory: [TopProcess]
    }

    func systemOverview(_ args: Arguments) async throws -> ToolOutput {
        let interval = try interval(args)
        // One shared wait. The CPU ticks and the process readings use the same interval.
        let processes1 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let cpu1 = try await backend { try await $0.cpuSnapshot() }
        await sleeper(interval)
        let processes2 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let cpu2 = try await backend { try await $0.cpuSnapshot() }
        let memory = try await backend { try await $0.memory() }
        let load = try await backend { await $0.loadAverages() }
        let thermal = try await backend { await $0.thermalLevel() }
        let battery = try await backend { await $0.battery() }
        let times = try await backend { await $0.systemTimes() }
        let volumes = try await backend { await $0.volumes() }
        let network = try await backend { try await $0.networkSnapshot() }
        let wifi = try await backend { await $0.wifiName() }

        let busy = zip(cpu1.cores, cpu2.cores).reduce((used: UInt64(0), total: UInt64(0))) { sum, pair in
            let total = pair.1.total >= pair.0.total ? pair.1.total - pair.0.total : 0
            let idle = pair.1.idle >= pair.0.idle ? pair.1.idle - pair.0.idle : 0
            return (sum.used + (total - min(idle, total)), sum.total + total)
        }
        let busyPercent: Double? = busy.total == 0 ? nil : Double(busy.used) / Double(busy.total) * 100
        let totalFirst = cpu1.cores.reduce(CoreTicks(user: 0, system: 0, idle: 0, nice: 0)) { $0.adding($1) }
        let totalSecond = cpu2.cores.reduce(CoreTicks(user: 0, system: 0, idle: 0, nice: 0)) { $0.adding($1) }
        let user = ActivityMath.share(totalFirst, totalSecond, \.user)
        let system = ActivityMath.share(totalFirst, totalSecond, \.system)

        let rows = ProcessTable.rows(first: processes1, second: processes2, launches: launches)
        let topCPU = top(rows.filter { $0.cpuPercent != nil }, by: .cpu, count: 3)
        let topMemory = top(rows.filter { $0.memoryBytes != nil }, by: .memory, count: 3)
        let root = volumes.first { $0.mountPoint == "/" } ?? volumes.first
        let active = network.interfaces.first {
            $0.isUp && !$0.isLoopback && $0.addresses.contains { !$0.contains(":") }
        }
        let now = Date()

        let batteryText: String
        if let battery {
            let left =
                battery.timeRemainingMinutes.map {
                    ", \(ActivityFormat.minutes($0)) \(battery.charging ? "to full" : "left")"
                } ?? ""
            batteryText =
                "\(battery.percent)%, \(battery.charging ? "charging" : "not charging"), \(battery.onAC ? "on AC" : "on battery")\(left)"
        } else {
            batteryText = "no battery"
        }
        let pressure = MemoryPressure.name(level: memory.pressureLevel)
        let result = Overview(
            cpuBusyPercent: busyPercent, cpuUserPercent: user, cpuSystemPercent: system, loadAverages: load,
            memoryPressure: pressure, memoryUsedBytes: memory.usedBytes, physicalBytes: memory.physicalBytes,
            swapUsedBytes: memory.swapUsedBytes, battery: batteryText, diskFreeBytes: root?.freeBytes,
            diskTotalBytes: root?.totalBytes, diskName: root?.name, networkUp: active != nil,
            networkInterface: active?.name, wifi: wifi ?? "not available",
            uptimeSeconds: times.boot.map { now.timeIntervalSince($0) }, lastWake: times.lastWake,
            thermalState: thermal.rawValue, topCpu: topCPU, topMemory: topMemory)

        let diskText: String
        if let root {
            let percent = root.totalBytes == 0 ? 0 : Double(root.freeBytes) / Double(root.totalBytes) * 100
            diskText =
                "\(ActivityFormat.bytes(root.freeBytes)) free of \(ActivityFormat.bytes(root.totalBytes)) (\(String(format: "%.1f", percent))% free) on \(root.name)"
        } else {
            diskText = "not available"
        }
        let lines = [
            "cpu: \(ActivityFormat.percent(busyPercent)) busy (user \(ActivityFormat.percent(user)), system \(ActivityFormat.percent(system))) | load \(load.map { String(format: "%.2f", $0) }.joined(separator: " "))",
            "memory: pressure \(pressure) | used \(ActivityFormat.bytes(memory.usedBytes)) of \(ActivityFormat.bytes(memory.physicalBytes)) | swap used \(ActivityFormat.bytes(memory.swapUsedBytes))",
            "battery: \(batteryText)",
            "disk: \(diskText)",
            "network: \(active.map { "up (\($0.name))" } ?? "down") | wifi: \(wifi ?? "not available")",
            "uptime: \(times.boot.map { ActivityFormat.duration(seconds: now.timeIntervalSince($0)) } ?? "not available") | last wake: \(times.lastWake.map { ISODate.string($0) } ?? "none since boot")",
            "thermal state: \(thermal.rawValue)",
            "top cpu: \(topCPU.map { "\($0.name) (pid \($0.pid)) \(ActivityFormat.percent($0.cpuPercent))" }.joined(separator: ", "))",
            "top memory: \(topMemory.map { "\($0.name) (pid \($0.pid)) \(ActivityFormat.bytes($0.memoryBytes))" }.joined(separator: ", "))",
        ]
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: result)
    }
}

extension CoreTicks {
    func adding(_ other: CoreTicks) -> CoreTicks {
        CoreTicks(
            user: user &+ other.user, system: system &+ other.system, idle: idle &+ other.idle,
            nice: nice &+ other.nice)
    }
}
