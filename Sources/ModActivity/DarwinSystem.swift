#if os(macOS)
import AppleSauceCore
import CoreWLAN
import Darwin
import Foundation
import IOKit
import IOKit.ps

/// Machine readings: CPU ticks, memory, battery, time, disks, network and GPU.
extension DarwinActivityStore {
    // MARK: sysctl helpers

    static func sysctlValue<T>(_ name: String, as type: T.Type) -> T? {
        var value = [UInt8](repeating: 0, count: MemoryLayout<T>.size)
        var size = value.count
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<T>.size else { return nil }
        return value.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
    }

    // MARK: CPU

    func cpuSnapshot() async throws -> CPUSnapshot {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let time = nowNs()
        let status = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount)
        guard status == KERN_SUCCESS, let info else {
            throw ToolError(
                .internalError, "macOS did not give the CPU load (host_processor_info status \(status)).",
                fix: "Try again. If this stays, report it.")
        }
        defer {
            vm_deallocate(
                task_self_trap(), vm_address_t(UInt(bitPattern: info)),
                vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        let states = Int(CPU_STATE_MAX)
        let cores = (0..<Int(cpuCount)).map { core in
            func ticks(_ state: Int32) -> UInt64 { UInt64(UInt32(bitPattern: info[core * states + Int(state)])) }
            return CoreTicks(
                user: ticks(CPU_STATE_USER), system: ticks(CPU_STATE_SYSTEM), idle: ticks(CPU_STATE_IDLE),
                nice: ticks(CPU_STATE_NICE))
        }
        return CPUSnapshot(timeNs: time, cores: cores)
    }

    /// The kind of each logical CPU, from the `cluster-type` property in the device tree (`E` or `P`).
    /// Intel Macs have no such property, so every kind is nil there.
    func coreKinds() async -> [CoreKind?] {
        let count = Int(Self.sysctlValue("hw.logicalcpu", as: Int32.self) ?? 0)
        var kinds = [CoreKind?](repeating: nil, count: count)
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return kinds }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return kinds }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let id = Self.property(entry, "cpu-id") as? Data, id.count >= 4,
                let type = Self.property(entry, "cluster-type") as? Data
            else { continue }
            let index = Int(id[0]) | Int(id[1]) << 8 | Int(id[2]) << 16 | Int(id[3]) << 24
            let letter = String(decoding: type.prefix { $0 != 0 }, as: UTF8.self)
            if index < kinds.count { kinds[index] = letter == "E" ? .efficiency : letter == "P" ? .performance : nil }
        }
        return kinds
    }

    func loadAverages() async -> [Double] {
        var load = [Double](repeating: 0, count: 3)
        return getloadavg(&load, 3) == 3 ? load : []
    }

    func thermalLevel() async -> ThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
    }

    // MARK: memory

    func memory() async throws -> MemoryReading {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else {
            throw ToolError(
                .internalError, "macOS did not give the memory statistics (host_statistics64 status \(status)).",
                fix: "Try again. If this stays, report it.")
        }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = UInt64(pageSize)
        // Activity Monitor: App Memory = anonymous pages minus purgeable. Cached Files = file pages plus purgeable.
        let appPages = UInt64(stats.internal_page_count) &- UInt64(stats.purgeable_count)
        let cachedPages = UInt64(stats.external_page_count) &+ UInt64(stats.purgeable_count)
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        let haveSwap = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0
        return MemoryReading(
            physicalBytes: Self.sysctlValue("hw.memsize", as: UInt64.self) ?? 0, appBytes: appPages * page,
            wiredBytes: UInt64(stats.wire_count) * page, compressedBytes: UInt64(stats.compressor_page_count) * page,
            cachedBytes: cachedPages * page, swapUsedBytes: haveSwap ? swap.xsu_used : 0,
            swapTotalBytes: haveSwap ? swap.xsu_total : 0,
            pressureLevel: Int(Self.sysctlValue("kern.memorystatus_vm_pressure_level", as: Int32.self) ?? 0),
            pageIns: stats.pageins, pageOuts: stats.pageouts, swapIns: stats.swapins, swapOuts: stats.swapouts)
    }

    // MARK: IOKit helpers

    /// One property of a registry entry as a Foundation value.
    static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// The number from a registry value. Amperage is stored as an unsigned 64 bit number that wraps below zero.
    static func signed(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        return Int(Int64(bitPattern: number.uint64Value))
    }

    // MARK: battery and time

    func battery() async -> BatteryReading? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard
                let description = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
            else { continue }
            let percent = description[kIOPSCurrentCapacityKey] as? Int ?? 0
            let charging = description[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
            let minutes = description[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
            var reading = BatteryReading(
                percent: percent, charging: charging, onAC: onAC,
                timeRemainingMinutes: (minutes ?? -1) >= 0 ? minutes : nil, condition: Self.condition(description))
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
            if service != 0 {
                defer { IOObjectRelease(service) }
                reading.cycleCount = Self.signed(Self.property(service, "CycleCount"))
                reading.voltageMillivolts = Self.signed(Self.property(service, "Voltage"))
                reading.amperageMilliamps = Self.signed(Self.property(service, "Amperage"))
                // Apple silicon gives the health in NominalChargeCapacity. Intel Macs give AppleRawMaxCapacity.
                let design = Self.signed(Self.property(service, "DesignCapacity"))
                let full =
                    Self.signed(Self.property(service, "NominalChargeCapacity"))
                    ?? Self.signed(Self.property(service, "AppleRawMaxCapacity"))
                if let design, design > 0, let full {
                    reading.maxCapacityPercent = Int((Double(full) / Double(design) * 100).rounded())
                }
            }
            return reading
        }
        return nil
    }

    /// The health from the power source, for example `Good`. A note such as `Check Battery` follows it.
    static func condition(_ description: [String: Any]) -> String? {
        guard let health = description[kIOPSBatteryHealthKey] as? String else { return nil }
        guard let note = description["BatteryHealthCondition"] as? String, !note.isEmpty else { return health }
        return "\(health) (\(note))"
    }

    func systemTimes() async -> SystemTimes {
        func date(_ name: String) -> Date? {
            guard let value = Self.sysctlValue(name, as: timeval.self), value.tv_sec > 0 else { return nil }
            return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_usec) / 1e6)
        }
        return SystemTimes(
            boot: date("kern.boottime"), lastWake: date("kern.waketime"), lastSleep: date("kern.sleeptime"),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    // MARK: disk

    func volumes() async -> [VolumeReading] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ]
        let urls =
            FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes])
            ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), let total = values.volumeTotalCapacity,
                total > 0
            else { return nil }
            var stats = statfs()
            let type = statfs(url.path, &stats) == 0 ? Self.text(stats.f_fstypename) : ""
            // Finder shows space that macOS can free, so free space here includes it.
            let free = values.volumeAvailableCapacityForImportantUsage ?? 0
            return VolumeReading(
                name: values.volumeName ?? url.lastPathComponent, mountPoint: url.path, fileSystem: type,
                totalBytes: UInt64(total), freeBytes: UInt64(max(0, free)))
        }
    }

    /// Bytes and operations of all `IOBlockStorageDriver` entries, summed.
    func diskCounters() async -> DiskCounters? {
        var iterator: io_iterator_t = 0
        let time = nowNs()
        guard
            IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator)
                == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var totals = DiskCounters(timeNs: time, readBytes: 0, writtenBytes: 0, readOps: 0, writeOps: 0)
        var found = false
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let stats = Self.property(entry, "Statistics") as? [String: Any] else { continue }
            found = true
            func value(_ key: String) -> UInt64 { (stats[key] as? NSNumber)?.uint64Value ?? 0 }
            totals.readBytes &+= value("Bytes (Read)")
            totals.writtenBytes &+= value("Bytes (Write)")
            totals.readOps &+= value("Operations (Read)")
            totals.writeOps &+= value("Operations (Write)")
        }
        return found ? totals : nil
    }

    // MARK: network

    func networkSnapshot() async throws -> NetworkSnapshot {
        let time = nowNs()
        var addresses: [String: [String]] = [:]
        var flags: [String: UInt32] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else {
            throw ToolError(.internalError, "macOS did not give the network interfaces.", fix: "Try again.")
        }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let name = String(cString: entry.pointee.ifa_name)
            flags[name] = entry.pointee.ifa_flags
            if let address = entry.pointee.ifa_addr,
                address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6)
            {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                    == 0
                {
                    // An IPv6 link address has a `%en0` suffix. It is dropped.
                    let text = Self.cText(host)
                    addresses[name, default: []].append(text.split(separator: "%").first.map(String.init) ?? text)
                }
            }
            cursor = entry.pointee.ifa_next
        }
        let counters = Self.interfaceCounters()
        let interfaces = counters.map { name, value in
            let flag = flags[name] ?? 0
            return InterfaceReading(
                name: name, isUp: flag & UInt32(IFF_UP) != 0 && flag & UInt32(IFF_RUNNING) != 0,
                isLoopback: flag & UInt32(IFF_LOOPBACK) != 0, addresses: addresses[name] ?? [],
                bytesIn: value.bytesIn, bytesOut: value.bytesOut, packetsIn: value.packetsIn,
                packetsOut: value.packetsOut)
        }.sorted { $0.name < $1.name }
        return NetworkSnapshot(timeNs: time, interfaces: interfaces)
    }

    /// 64 bit counters from `sysctl NET_RT_IFLIST2`. The 32 bit counters of `getifaddrs` wrap after 4 GB.
    static func interfaceCounters() -> [String: (
        bytesIn: UInt64, bytesOut: UInt64, packetsIn: UInt64, packetsOut: UInt64
    )] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return [:] }
        var result: [String: (UInt64, UInt64, UInt64, UInt64)] = [:]
        buffer.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= size {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let length = Int(header.ifm_msglen)
                if length <= 0 { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= size {
                    let message = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(message.ifm_index), &name) != nil {
                        let data = message.ifm_data
                        result[Self.cText(name)] = (
                            data.ifi_ibytes, data.ifi_obytes, data.ifi_ipackets, data.ifi_opackets
                        )
                    }
                }
                offset += length
            }
        }
        return result.mapValues { (bytesIn: $0.0, bytesOut: $0.1, packetsIn: $0.2, packetsOut: $0.3) }
    }

    /// The Wi-Fi name. macOS hides it from a process that has no Location permission, and then it is nil.
    func wifiName() async -> String? {
        guard let name = CWWiFiClient.shared().interface()?.ssid(), !name.isEmpty else { return nil }
        return name
    }

    // MARK: GPU

    func gpus() async -> [GPUReading] {
        var iterator: io_iterator_t = 0
        guard
            IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator)
                == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var gpus: [GPUReading] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard let stats = Self.property(entry, "PerformanceStatistics") as? [String: Any] else { continue }
            var name = "GPU"
            if let model = Self.property(entry, "model") as? String {
                name = model
            } else if let data = Self.property(entry, "model") as? Data {
                name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            }
            gpus.append(
                GPUReading(
                    name: name, utilizationPercent: (stats["Device Utilization %"] as? NSNumber)?.doubleValue,
                    memoryInUseBytes: (stats["In use system memory"] as? NSNumber)?.uint64Value))
        }
        return gpus
    }
}
#endif
