import AppleSauceCore
import Foundation
import MCP

extension ActivityModule {
    // MARK: disk_status

    private struct VolumeInfo: Encodable {
        let name: String
        let mountPoint: String
        let fileSystem: String
        let totalBytes: UInt64
        let freeBytes: UInt64
        let freePercent: Double
        let warning: Bool
    }
    private struct DiskStatus: Encodable {
        let intervalMs: Int
        let volumes: [VolumeInfo]
        let readBytesPerSecond: Double?
        let writeBytesPerSecond: Double?
        let readOpsPerSecond: Double?
        let writeOpsPerSecond: Double?
        let totalReadBytes: UInt64?
        let totalWrittenBytes: UInt64?
        let top: [TopProcess]
    }

    /// A volume with less free space than this (in percent) gets a warning.
    static let lowDiskPercent = 15.0

    private func volumeInfo(_ volume: VolumeReading) -> VolumeInfo {
        let percent = volume.totalBytes == 0 ? 0 : Double(volume.freeBytes) / Double(volume.totalBytes) * 100
        return VolumeInfo(
            name: volume.name, mountPoint: volume.mountPoint, fileSystem: volume.fileSystem,
            totalBytes: volume.totalBytes, freeBytes: volume.freeBytes, freePercent: percent,
            warning: percent < Self.lowDiskPercent)
    }

    func diskStatus(_ args: Arguments) async throws -> ToolOutput {
        let interval = try interval(args)
        let processes1 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let disk1 = try await backend { await $0.diskCounters() }
        await sleeper(interval)
        let processes2 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let disk2 = try await backend { await $0.diskCounters() }
        let volumes = try await backend { await $0.volumes() }.map(volumeInfo)
        let rows = ProcessTable.rows(first: processes1, second: processes2, launches: launches)

        var seconds = interval
        if let disk1, let disk2 { seconds = ActivityMath.seconds(from: disk1.timeNs, to: disk2.timeNs) }
        let result = DiskStatus(
            intervalMs: Int(interval * 1000), volumes: volumes,
            readBytesPerSecond: ActivityMath.perSecond(disk1?.readBytes, disk2?.readBytes, seconds: seconds),
            writeBytesPerSecond: ActivityMath.perSecond(disk1?.writtenBytes, disk2?.writtenBytes, seconds: seconds),
            readOpsPerSecond: ActivityMath.perSecond(disk1?.readOps, disk2?.readOps, seconds: seconds),
            writeOpsPerSecond: ActivityMath.perSecond(disk1?.writeOps, disk2?.writeOps, seconds: seconds),
            totalReadBytes: disk2?.readBytes, totalWrittenBytes: disk2?.writtenBytes,
            top: rankedByDisk(rows))

        var lines = ["volumes:"]
        for volume in volumes {
            lines.append(
                "  \(volume.name) | \(volume.mountPoint) | \(volume.fileSystem) | total \(ActivityFormat.bytes(volume.totalBytes)) | free \(ActivityFormat.bytes(volume.freeBytes)) | \(String(format: "%.1f", volume.freePercent))% free\(volume.warning ? " | WARNING: under \(Int(Self.lowDiskPercent))% free" : "")"
            )
        }
        if disk2 == nil {
            lines.append("disk i/o: not available")
        } else {
            lines.append(
                "disk read: \(ActivityFormat.rate(result.readBytesPerSecond)) | disk write: \(ActivityFormat.rate(result.writeBytesPerSecond)) (over \(result.intervalMs) ms)"
            )
            lines.append(
                "disk operations: \(ActivityFormat.number(result.readOpsPerSecond)) reads/s | \(ActivityFormat.number(result.writeOpsPerSecond)) writes/s"
            )
            lines.append(
                "total read: \(ActivityFormat.bytes(result.totalReadBytes)) | total written: \(ActivityFormat.bytes(result.totalWrittenBytes))"
            )
        }
        lines.append("top disk i/o:")
        lines += topLines(result.top) { ActivityFormat.rate($0.diskBytesPerSecond) }
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: result)
    }

    private func rankedByDisk(_ rows: [ProcessRow]) -> [TopProcess] {
        top(rows.filter { $0.diskTotalRate != nil }, by: .disk, count: 5)
    }

    // MARK: network_status

    private struct InterfaceInfo: Encodable {
        let name: String
        let up: Bool
        let addresses: [String]
        let bytesInPerSecond: Double?
        let bytesOutPerSecond: Double?
        let packetsInPerSecond: Double?
        let packetsOutPerSecond: Double?
        let totalBytesIn: UInt64
        let totalBytesOut: UInt64
    }
    private struct NetworkStatus: Encodable {
        let intervalMs: Int
        let interfaces: [InterfaceInfo]
        let wifi: String
        let vpnInterfaces: [String]
        let bytesInPerSecond: Double?
        let bytesOutPerSecond: Double?
        let top: [TopProcess]
        let topAvailable: Bool
        let listening: [SocketEntry]?
    }

    static let listeningLimit = 50
    static let vpnPrefixes = ["utun", "ipsec", "ppp", "tun", "tap"]

    func networkStatus(_ args: Arguments) async throws -> ToolOutput {
        let interval = try interval(args)
        let seconds = max(1, Int(interval.rounded(.up)))
        // nettop and lsof take a few seconds. They run while the counters wait for the interval.
        async let nettop = command(.nettop(seconds: seconds))
        async let listening = command(.lsofListening)
        let network1 = try await backend { try await $0.networkSnapshot() }
        let processes1 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        await sleeper(interval)
        let network2 = try await backend { try await $0.networkSnapshot() }
        let processes2 = try await backend { try await $0.processSnapshot(includeArguments: false) }
        let wifi = try await backend { await $0.wifiName() }

        let elapsed = ActivityMath.seconds(from: network1.timeNs, to: network2.timeNs)
        var before: [String: InterfaceReading] = [:]
        for interface in network1.interfaces { before[interface.name] = interface }
        let shown = network2.interfaces.filter { $0.isUp && (!$0.addresses.isEmpty || $0.bytesIn + $0.bytesOut > 0) }
        let infos = shown.map { now -> InterfaceInfo in
            let base = before[now.name]
            return InterfaceInfo(
                name: now.name, up: now.isUp, addresses: now.addresses,
                bytesInPerSecond: ActivityMath.perSecond(base?.bytesIn, now.bytesIn, seconds: elapsed),
                bytesOutPerSecond: ActivityMath.perSecond(base?.bytesOut, now.bytesOut, seconds: elapsed),
                packetsInPerSecond: ActivityMath.perSecond(base?.packetsIn, now.packetsIn, seconds: elapsed),
                packetsOutPerSecond: ActivityMath.perSecond(base?.packetsOut, now.packetsOut, seconds: elapsed),
                totalBytesIn: now.bytesIn, totalBytesOut: now.bytesOut)
        }
        let external = infos.filter { info in !(network2.interfaces.first { $0.name == info.name }?.isLoopback ?? false)
        }
        let totalIn = external.compactMap(\.bytesInPerSecond).reduce(0, +)
        let totalOut = external.compactMap(\.bytesOutPerSecond).reduce(0, +)
        // A utun interface with an IPv4 address is a VPN tunnel. The idle system utun interfaces have only IPv6 link addresses.
        let vpn = shown.filter { interface in
            Self.vpnPrefixes.contains { interface.name.hasPrefix($0) }
                && interface.addresses.contains { !$0.contains(":") }
        }.map(\.name)

        let netText = await nettop
        let rates = netText.flatMap {
            $0.stdout.isEmpty ? nil : NettopParser.rates($0.stdout, seconds: Double(seconds))
        }
        let rows = ProcessTable.rows(
            first: processes1, second: processes2, network: rates ?? [:], launches: launches)
        let topList = rates == nil ? [] : top(rows.filter { $0.networkTotalRate != nil }, by: .network, count: 5)
        let listeningOutput = await listening
        // lsof lists a port that listens on IPv4 and IPv6 twice. Each pid and address shows once.
        var seenPorts = Set<String>()
        let listeningSockets = listeningOutput.map {
            LsofParser.sockets($0.stdout).filter {
                $0.state == "LISTEN" && seenPorts.insert("\($0.pid) \($0.address)").inserted
            }
        }

        let result = NetworkStatus(
            intervalMs: Int(interval * 1000), interfaces: infos, wifi: wifi ?? "not available", vpnInterfaces: vpn,
            bytesInPerSecond: totalIn, bytesOutPerSecond: totalOut, top: topList, topAvailable: rates != nil,
            listening: listeningSockets.map { Array($0.prefix(Self.listeningLimit)) })

        var lines = ["interfaces:"]
        for info in infos {
            lines.append(
                "  \(info.name) | up | \(info.addresses.joined(separator: ", ")) | in \(ActivityFormat.rate(info.bytesInPerSecond)) out \(ActivityFormat.rate(info.bytesOutPerSecond)) | packets in \(ActivityFormat.number(info.packetsInPerSecond))/s out \(ActivityFormat.number(info.packetsOutPerSecond))/s | total in \(ActivityFormat.bytes(info.totalBytesIn)) out \(ActivityFormat.bytes(info.totalBytesOut))"
            )
        }
        lines.append("wifi: \(wifi ?? "not available")")
        lines.append("vpn interfaces: \(vpn.isEmpty ? "none" : vpn.joined(separator: ", "))")
        lines.append(
            "network total: in \(ActivityFormat.rate(totalIn)) | out \(ActivityFormat.rate(totalOut)) (over \(result.intervalMs) ms)"
        )
        if rates == nil {
            lines.append("top network: unavailable (nettop did not answer)")
        } else {
            lines.append("top network (nettop):")
            lines += topLines(result.top) { ActivityFormat.rate($0.networkBytesPerSecond) }
        }
        if let sockets = result.listening {
            lines.append(
                "listening tcp ports: \(sockets.count)\(listeningSockets.map { $0.count > Self.listeningLimit } == true ? " (limited)" : "")"
            )
            lines += sockets.map { "  \($0.command) (pid \($0.pid)) | \($0.address)" }
        } else {
            lines.append("listening tcp ports: unavailable")
        }
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: result)
    }

    // MARK: gpu_status

    private struct GPUInfo: Encodable {
        let name: String
        let utilizationPercent: Double?
        let memoryInUseBytes: UInt64?
    }
    private struct GPUStatus: Encodable {
        let gpus: [GPUInfo]
    }

    func gpuStatus() async throws -> ToolOutput {
        let gpus = try await backend { await $0.gpus() }
        guard !gpus.isEmpty else {
            return try ToolOutput(text: "gpu: not available", payload: GPUStatus(gpus: []))
        }
        let infos = gpus.map {
            GPUInfo(name: $0.name, utilizationPercent: $0.utilizationPercent, memoryInUseBytes: $0.memoryInUseBytes)
        }
        let lines = gpus.map { gpu in
            "\(gpu.name) | utilization: \(gpu.utilizationPercent.map { ActivityFormat.percent($0) } ?? "not available") | memory in use: \(gpu.memoryInUseBytes.map { ActivityFormat.bytes($0) } ?? "not available")"
        }
        return try ToolOutput(text: lines.joined(separator: "\n"), payload: GPUStatus(gpus: infos))
    }
}
