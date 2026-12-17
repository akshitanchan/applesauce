import AppleSauceCore
import Foundation
import MCP

/// One line of the process table. The numbers are raw. The text output formats them.
struct ProcessRow: Sendable, Encodable, Equatable {
    var pid: Int32
    var name: String
    var bundleId: String?
    var user: String
    var cpuPercent: Double?
    var cpuTimeSeconds: Double?
    var memoryBytes: UInt64?
    var threads: Int?
    var powerWatts: Double?
    var energyImpact: Double?
    var diskReadBytesPerSecond: Double?
    var diskWriteBytesPerSecond: Double?
    var networkInBytesPerSecond: Double?
    var networkOutBytesPerSecond: Double?
    var parentPid: Int32
    var kind: String
    var launchedByApplesauce: Bool

    var diskTotalRate: Double? {
        guard diskReadBytesPerSecond != nil || diskWriteBytesPerSecond != nil else { return nil }
        return (diskReadBytesPerSecond ?? 0) + (diskWriteBytesPerSecond ?? 0)
    }

    var networkTotalRate: Double? {
        guard networkInBytesPerSecond != nil || networkOutBytesPerSecond != nil else { return nil }
        return (networkInBytesPerSecond ?? 0) + (networkOutBytesPerSecond ?? 0)
    }
}

enum ProcessSort: String, CaseIterable {
    case cpu, memory, energy, disk, network, name, pid
}

enum ProcessTable {
    /// Joins two snapshots into rows. A process must be in the second one. It needs the same pid and start time in
    /// the first one to get a rate. Without that, its rate columns are empty.
    static func rows(
        first: ProcessSnapshot, second: ProcessSnapshot, readings: [ProcessReading]? = nil,
        network: [Int32: (bytesIn: Double, bytesOut: Double)] = [:], launches: AppLaunches
    ) -> [ProcessRow] {
        let seconds = ActivityMath.seconds(from: first.timeNs, to: second.timeNs)
        var before: [Int32: ProcessReading] = [:]
        for reading in first.processes { before[reading.pid] = reading }
        return (readings ?? second.processes).map { now in
            var base = before[now.pid]
            if let start = base?.startTime, let nowStart = now.startTime, start != nowStart { base = nil }
            let bytes = network[now.pid]
            let bundle = now.bundleID
            return ProcessRow(
                pid: now.pid, name: now.name, bundleId: bundle, user: now.user,
                cpuPercent: ActivityMath.cpuPercent(base?.cpuTimeNs, now.cpuTimeNs, seconds: seconds),
                cpuTimeSeconds: now.cpuTimeNs.map { Double($0) / 1e9 },
                memoryBytes: now.footprint, threads: now.threads,
                powerWatts: ActivityMath.watts(base?.energyNanojoules, now.energyNanojoules, seconds: seconds),
                energyImpact: ActivityMath.perSecond(base?.energyImpactTotal, now.energyImpactTotal, seconds: seconds),
                diskReadBytesPerSecond: ActivityMath.perSecond(
                    base?.diskReadBytes, now.diskReadBytes, seconds: seconds),
                diskWriteBytesPerSecond: ActivityMath.perSecond(
                    base?.diskWrittenBytes, now.diskWrittenBytes, seconds: seconds),
                networkInBytesPerSecond: bytes?.bytesIn, networkOutBytesPerSecond: bytes?.bytesOut,
                parentPid: now.parentPID, kind: now.kind.rawValue,
                launchedByApplesauce: bundle.map { launches.contains(pid: now.pid, bundleID: $0) } ?? false)
        }
    }

    /// True when the text is in the name, the bundle id, the path or the command line. Case does not matter.
    static func matches(_ reading: ProcessReading, filter: String) -> Bool {
        let needle = filter.lowercased()
        let fields = [reading.name, reading.bundleID, reading.path, reading.arguments?.joined(separator: " ")]
        return fields.contains { $0?.lowercased().contains(needle) == true }
    }

    /// Sorts rows. Numbers sort from high to low and a missing number goes last. Ties sort by pid.
    static func sorted(_ rows: [ProcessRow], by sort: ProcessSort) -> [ProcessRow] {
        func byNumber(_ value: (ProcessRow) -> Double?) -> [ProcessRow] {
            rows.sorted { left, right in
                switch (value(left), value(right)) {
                case (let a?, let b?): return a != b ? a > b : left.pid < right.pid
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return left.pid < right.pid
                }
            }
        }
        switch sort {
        case .cpu: return byNumber { $0.cpuPercent }
        case .memory: return byNumber { $0.memoryBytes.map(Double.init) }
        case .energy: return byNumber { $0.powerWatts }
        case .disk: return byNumber { $0.diskTotalRate }
        case .network: return byNumber { $0.networkTotalRate }
        case .name:
            return rows.sorted {
                let order = $0.name.caseInsensitiveCompare($1.name)
                return order == .orderedSame ? $0.pid < $1.pid : order == .orderedAscending
            }
        case .pid: return rows.sorted { $0.pid < $1.pid }
        }
    }

    static let header =
        "pid | name | user | cpu% | cpu_time | memory | threads | power | energy_impact | disk r/w per s | net in/out per s | parent pid | kind | launched_by_applesauce"

    static func line(_ row: ProcessRow) -> String {
        let cpuTime = row.cpuTimeSeconds.map { UInt64($0 * 1e9) }
        let disk =
            row.diskTotalRate == nil
            ? ""
            : "\(ActivityFormat.rate(row.diskReadBytesPerSecond)) / \(ActivityFormat.rate(row.diskWriteBytesPerSecond))"
        let net =
            row.networkTotalRate == nil
            ? ""
            : "\(ActivityFormat.rate(row.networkInBytesPerSecond)) / \(ActivityFormat.rate(row.networkOutBytesPerSecond))"
        return [
            String(row.pid), row.name, row.user, ActivityFormat.percent(row.cpuPercent),
            ActivityFormat.cpuTime(nanoseconds: cpuTime), ActivityFormat.bytes(row.memoryBytes),
            row.threads.map(String.init) ?? "", ActivityFormat.watts(row.powerWatts),
            ActivityFormat.number(row.energyImpact), disk, net, String(row.parentPid), row.kind,
            ActivityFormat.yesNo(row.launchedByApplesauce),
        ].joined(separator: " | ")
    }
}

extension ActivityModule {
    private struct ProcessList: Encodable {
        let sort: String
        let intervalMs: Int
        let matched: Int
        let processes: [ProcessRow]
        let notes: [String]
    }

    /// Two process readings with the wait between them. The network reading, when asked for, runs at the same time.
    struct ProcessSample {
        var first: ProcessSnapshot
        var second: ProcessSnapshot
        var network: [Int32: (bytesIn: Double, bytesOut: Double)]?
    }

    func sampleProcesses(interval: Double, includeArguments: Bool, network: Bool) async throws -> ProcessSample {
        let seconds = max(1, Int(interval.rounded(.up)))
        async let nettop = network ? command(.nettop(seconds: seconds)) : nil
        let first = try await backend { try await $0.processSnapshot(includeArguments: includeArguments) }
        await sleeper(interval)
        let second = try await backend { try await $0.processSnapshot(includeArguments: includeArguments) }
        var rates: [Int32: (bytesIn: Double, bytesOut: Double)]?
        if network {
            if let text = await nettop?.stdout, !text.isEmpty {
                rates = NettopParser.rates(text, seconds: Double(seconds))
            }
        }
        return ProcessSample(first: first, second: second, network: rates)
    }

    func processes(_ args: Arguments) async throws -> ToolOutput {
        let sortText = try args.string("sort") ?? "cpu"
        guard let sort = ProcessSort(rawValue: sortText) else {
            throw ToolError.invalidInput(
                "'sort' must be one of: \(ProcessSort.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let limit = try args.int("limit", default: 25, range: 1...500)
        let filter = try args.string("filter").flatMap { $0.isEmpty ? nil : $0 }
        let userOnly = try args.bool("user_only") ?? true
        let appsOnly = try args.bool("apps_only") ?? false
        let interval = try interval(args)

        let sample = try await sampleProcesses(
            interval: interval, includeArguments: filter != nil, network: sort == .network)
        let uid = store.currentUID
        let kept = sample.second.processes.filter { reading in
            (!userOnly || reading.uid == uid) && (!appsOnly || reading.kind == .app)
                && (filter.map { ProcessTable.matches(reading, filter: $0) } ?? true)
        }
        let rows = ProcessTable.rows(
            first: sample.first, second: sample.second, readings: kept, network: sample.network ?? [:],
            launches: launches)
        let top = Array(ProcessTable.sorted(rows, by: sort).prefix(limit))

        var notes: [String] = []
        if sort == .network, sample.network == nil {
            notes.append("network: unavailable (nettop did not answer)")
        }
        var lines = [ProcessTable.header] + top.map(ProcessTable.line)
        lines.append(
            "processes: \(top.count) of \(rows.count) (sorted by \(sort.rawValue), interval \(Int(interval * 1000)) ms)"
        )
        lines += notes
        return try ToolOutput(
            text: lines.joined(separator: "\n"),
            payload: ProcessList(
                sort: sort.rawValue, intervalMs: Int(interval * 1000), matched: rows.count, processes: top, notes: notes
            ))
    }

    // MARK: process_info

    private struct ProcessInfoPayload: Encodable {
        var pid: Int32
        var name: String
        var bundleId: String?
        var path: String?
        var arguments: [String]?
        var user: String
        var parentPid: Int32
        var parentName: String?
        var startTime: Date?
        var uptimeSeconds: Double?
        var cpuPercent: Double?
        var cpuTimeSeconds: Double?
        var threads: Int?
        var machPorts: Int?
        var memoryFootprintBytes: UInt64?
        var realMemoryBytes: UInt64?
        var privateMemoryBytes: UInt64?
        var sharedMemoryBytes: UInt64?
        var compressedMemoryBytes: UInt64?
        var diskReadBytes: UInt64?
        var diskWrittenBytes: UInt64?
        var powerWatts: Double?
        var energyImpact: Double?
        var openFiles: [OpenFile]?
        var openFilesTruncated: Bool?
        var sockets: [SocketEntry]?
        var environment: [String]?
        var sampleLines: [String]?
        var unavailable: [String]
    }

    static let openFileLimit = 200
    static let sampleLineLimit = 150

    func processInfo(_ args: Arguments) async throws -> ToolOutput {
        guard let pidValue = try args.int("pid") else { throw ToolError.invalidInput("'pid' is required.") }
        guard pidValue >= 0, pidValue <= Int(Int32.max) else {
            throw ToolError.invalidInput("'pid' must be a process id, a number from 0 to \(Int32.max).")
        }
        let pid = Int32(pidValue)
        let include = Set(try args.stringArray("include") ?? [])
        let allowed: Set<String> = ["open_files", "ports", "env", "sample"]
        if let bad = include.subtracting(allowed).sorted().first {
            throw ToolError.invalidInput(
                "'include' has an unknown part '\(bad)'. Use open_files, ports, env or sample.")
        }
        let interval = try interval(args)

        let notFound = ToolError(
            .notFound, "There is no process with pid \(pid), or macOS does not let this user read it.",
            fix: "Call 'processes' to see the running processes. Processes of root and of other users are not readable."
        )
        guard
            let first = try await backend({
                try await $0.processDetail(pid: pid, includeEnvironment: include.contains("env"))
            })
        else { throw notFound }
        await sleeper(interval)
        guard let second = try await backend({ try await $0.processDetail(pid: pid, includeEnvironment: false) })
        else { throw notFound }

        let seconds = ActivityMath.seconds(from: first.timeNs, to: second.timeNs)
        let now = second.reading
        var unavailable: [String] = []
        func note(_ label: String, _ present: Bool) { if !present { unavailable.append(label) } }

        let parent = try await backend({ try await $0.processDetail(pid: now.parentPID, includeEnvironment: false) })
        let cpu = ActivityMath.cpuPercent(first.reading.cpuTimeNs, now.cpuTimeNs, seconds: seconds)
        let power = ActivityMath.watts(first.reading.energyNanojoules, now.energyNanojoules, seconds: seconds)
        let impact = ActivityMath.perSecond(
            first.reading.energyImpactTotal, now.energyImpactTotal, seconds: seconds)

        var payload = ProcessInfoPayload(
            pid: pid, name: now.name, bundleId: now.bundleID, path: second.executable ?? now.path,
            arguments: first.reading.arguments ?? second.reading.arguments, user: now.user, parentPid: now.parentPID,
            parentName: parent?.reading.name, startTime: now.startTime,
            uptimeSeconds: now.startTime.map { Date().timeIntervalSince($0) }, cpuPercent: cpu,
            cpuTimeSeconds: now.cpuTimeNs.map { Double($0) / 1e9 }, threads: now.threads, machPorts: second.machPorts,
            memoryFootprintBytes: now.footprint, realMemoryBytes: second.residentBytes,
            privateMemoryBytes: second.privateBytes, sharedMemoryBytes: second.sharedBytes,
            compressedMemoryBytes: second.compressedBytes, diskReadBytes: now.diskReadBytes,
            diskWrittenBytes: now.diskWrittenBytes, powerWatts: power, energyImpact: impact, unavailable: [])
        note("cpu", cpu != nil)
        note("mach ports", second.machPorts != nil)
        note("memory", now.footprint != nil)
        note("private and shared memory", second.privateBytes != nil)
        note("compressed memory", second.compressedBytes != nil)
        note("power", power != nil)
        note("energy impact", impact != nil)
        if include.contains("env") {
            payload.environment = first.environment.map(EnvironmentRedaction.lines)
            note("environment", first.environment != nil)
        }

        if include.contains("open_files") {
            if let output = await command(.lsofFiles(pid: pid)) {
                let parsed = LsofParser.files(output.stdout, limit: Self.openFileLimit)
                payload.openFiles = parsed.files
                payload.openFilesTruncated = parsed.truncated
            } else {
                unavailable.append("open files")
            }
        }
        if include.contains("ports") {
            if let output = await command(.lsofSockets(pid: pid)) {
                payload.sockets = LsofParser.sockets(output.stdout)
            } else {
                unavailable.append("ports")
            }
        }
        if include.contains("sample") {
            if let output = await command(.sample(pid: pid)),
                let tree = SampleParser.callTree(output.stdout, limit: Self.sampleLineLimit)
            {
                payload.sampleLines = tree.lines + (tree.truncated ? ["[truncated]"] : [])
            } else {
                unavailable.append("sample")
            }
        }
        payload.unavailable = unavailable
        return try ToolOutput(text: Self.infoText(payload, interval: interval), payload: payload)
    }

    private static func infoText(_ info: ProcessInfoPayload, interval: Double) -> String {
        func value(_ text: String) -> String { text.isEmpty ? "not available" : text }
        var lines = [
            "name: \(info.name)",
            "bundle_id: \(value(info.bundleId ?? ""))",
            "path: \(value(info.path ?? ""))",
            "arguments: \(value(info.arguments?.joined(separator: " ") ?? ""))",
            "user: \(value(info.user))",
            "parent: \(info.parentPid)\(info.parentName.map { " (\($0))" } ?? "")",
            "start_time: \(value(info.startTime.map { ISODate.string($0) } ?? ""))",
            "uptime: \(value(info.uptimeSeconds.map { ActivityFormat.duration(seconds: $0) } ?? ""))",
            "cpu: \(value(ActivityFormat.percent(info.cpuPercent))) (over \(Int(interval * 1000)) ms)",
            "cpu_time: \(value(ActivityFormat.cpuTime(nanoseconds: info.cpuTimeSeconds.map { UInt64($0 * 1e9) })))",
            "threads: \(value(info.threads.map(String.init) ?? ""))",
            "mach_ports: \(value(info.machPorts.map(String.init) ?? ""))",
            "memory_footprint: \(value(ActivityFormat.bytes(info.memoryFootprintBytes)))",
            "real_memory: \(value(ActivityFormat.bytes(info.realMemoryBytes)))",
            "private_memory: \(value(ActivityFormat.bytes(info.privateMemoryBytes)))",
            "shared_memory: \(value(ActivityFormat.bytes(info.sharedMemoryBytes)))",
            "compressed_memory: \(value(ActivityFormat.bytes(info.compressedMemoryBytes)))",
            "disk_read_total: \(value(ActivityFormat.bytes(info.diskReadBytes)))",
            "disk_written_total: \(value(ActivityFormat.bytes(info.diskWrittenBytes)))",
            "power: \(value(ActivityFormat.watts(info.powerWatts)))",
            "energy_impact: \(value(ActivityFormat.number(info.energyImpact)))",
        ]
        if let files = info.openFiles {
            lines.append("open_files: \(files.count)\(info.openFilesTruncated == true ? " (limited)" : "")")
            lines += files.map { "  \($0.descriptor) | \($0.type) | \($0.name)" }
        }
        if let sockets = info.sockets {
            lines.append("ports: \(sockets.count)")
            lines += sockets.map { "  \($0.proto) | \($0.address) | \($0.state ?? "")" }
        }
        if let environment = info.environment {
            lines.append("env: \(environment.count)")
            lines += environment.map { "  \($0)" }
        }
        if let sample = info.sampleLines {
            lines.append("sample:")
            lines += sample
        }
        if !info.unavailable.isEmpty { lines.append("unavailable: \(info.unavailable.joined(separator: ", "))") }
        return lines.joined(separator: "\n")
    }
}
