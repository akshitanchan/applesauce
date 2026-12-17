#if os(macOS)
import AppKit
import AppleSauceCore
import Darwin
import Foundation

/// libproc readings. `proc_pidinfo` and `proc_pid_rusage` work for the processes of the current user.
/// They fail for most processes of root. A failed reading gives nil fields, never zero.
extension DarwinActivityStore {
    static func bsdInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    static func taskInfo(pid: Int32) -> proc_taskinfo? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return info
    }

    /// The newest flavor that this SDK knows (V6). macOS older than 13 would fail it, and the reading is then nil.
    static func rusage(pid: Int32) -> rusage_info_v6? {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return status == 0 ? info : nil
    }

    static func path(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return cText(buffer)
    }

    static func allPIDs() -> [Int32] {
        let bytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bytes > 0 else { return [] }
        // Room for processes that start between the two calls.
        var pids = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.size + 64)
        let written = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, Int32(pids.count * MemoryLayout<Int32>.size))
        guard written > 0 else { return [] }
        return pids.prefix(Int(written) / MemoryLayout<Int32>.size).filter { $0 > 0 }
    }

    /// The text of a C character buffer, up to the first zero byte.
    static func cText(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The text of a fixed C array, which Swift imports as a tuple.
    static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// A fresh app lookup for one pid. `NSWorkspace.runningApplications` is not used, because in this server the
    /// main thread runs no run loop and that list goes stale. A new `NSRunningApplication` for a pid is always current.
    private static func app(pid: Int32) -> NSRunningApplication? {
        NSRunningApplication(processIdentifier: pid)
    }

    private static let systemPrefixes = ["/System/", "/usr/", "/sbin/", "/bin/", "/Library/Apple/", "/private/var/db/"]

    func reading(
        pid: Int32, app: NSRunningApplication?, includeArguments: Bool, energy: EnergySource
    ) -> ProcessReading? {
        guard let bsd = Self.bsdInfo(pid: pid), bsd.pbi_status != UInt32(SZOMB) else { return nil }
        let path = Self.path(pid: pid)
        let name: String
        if let app, app.activationPolicy == .regular, let localized = app.localizedName {
            name = localized
        } else {
            let long = Self.text(bsd.pbi_name)
            name = long.isEmpty ? (path.map { ($0 as NSString).lastPathComponent } ?? Self.text(bsd.pbi_comm)) : long
        }
        let kind: ProcessKind
        if app?.activationPolicy == .regular {
            kind = .app
        } else if bsd.pbi_uid != currentUID || Self.systemPrefixes.contains(where: { path?.hasPrefix($0) == true }) {
            kind = .system
        } else {
            kind = .background
        }
        var reading = ProcessReading(
            pid: pid, parentPID: Int32(bitPattern: bsd.pbi_ppid), uid: bsd.pbi_uid, user: userName(uid: bsd.pbi_uid),
            name: name, path: path, bundleID: app?.bundleIdentifier,
            startTime: Date(timeIntervalSince1970: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1e6),
            kind: kind)
        if let usage = Self.rusage(pid: pid) {
            reading.cpuTimeNs = nanoseconds(machTime: usage.ri_user_time &+ usage.ri_system_time)
            reading.footprint = usage.ri_phys_footprint
            reading.diskReadBytes = usage.ri_diskio_bytesread
            reading.diskWrittenBytes = usage.ri_diskio_byteswritten
            switch energy {
            case .energyNanojoules: reading.energyNanojoules = usage.ri_energy_nj
            case .billedEnergy: reading.energyNanojoules = usage.ri_billed_energy
            case .none: break
            }
        }
        reading.threads = Self.taskInfo(pid: pid).map { Int($0.pti_threadnum) }
        reading.energyImpactTotal = energyImpact.total(pid: pid, ownPID: currentPID)
        if includeArguments { reading.arguments = Self.procArgs(pid: pid)?.arguments }
        return reading
    }

    func processSnapshot(includeArguments: Bool) async throws -> ProcessSnapshot {
        let energy = detectEnergySource()
        let time = nowNs()
        let readings = Self.allPIDs().compactMap {
            reading(pid: $0, app: Self.app(pid: $0), includeArguments: includeArguments, energy: energy)
        }
        return ProcessSnapshot(timeNs: time, processes: readings)
    }

    func processDetail(pid: Int32, includeEnvironment: Bool) async throws -> ProcessDetail? {
        let time = nowNs()
        let app = Self.app(pid: pid)
        guard var reading = reading(pid: pid, app: app, includeArguments: false, energy: detectEnergySource())
        else { return nil }
        let args = Self.procArgs(pid: pid)
        reading.arguments = args?.arguments
        let regions = Self.regionTotals(pid: pid)
        return ProcessDetail(
            reading: reading, executable: args?.executable, environment: includeEnvironment ? args?.environment : nil,
            residentBytes: Self.taskInfo(pid: pid).map { UInt64($0.pti_resident_size) },
            privateBytes: regions?.privateBytes, sharedBytes: regions?.sharedBytes,
            compressedBytes: regions?.swappedBytes, machPorts: nil, timeNs: time)
    }

    /// The raw arguments of a process (`KERN_PROCARGS2`). It works for processes of the current user.
    static func procArgs(pid: Int32) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return ProcArgsParser.parse(Data(buffer.prefix(size)))
    }

    /// Resident private and shared memory and swapped (compressed) memory, from the memory regions of the process.
    /// It walks the regions with `PROC_PIDREGIONINFO`. A region count limit keeps a huge process from taking long.
    static func regionTotals(pid: Int32) -> (privateBytes: UInt64, sharedBytes: UInt64, swappedBytes: UInt64)? {
        var address: UInt64 = 0
        var privatePages: UInt64 = 0
        var sharedPages: UInt64 = 0
        var swappedPages: UInt64 = 0
        var seen = 0
        let size = Int32(MemoryLayout<proc_regioninfo>.size)
        while seen < 200_000 {
            var info = proc_regioninfo()
            guard proc_pidinfo(pid, PROC_PIDREGIONINFO, address, &info, size) == size else { break }
            privatePages += UInt64(info.pri_private_pages_resident)
            sharedPages += UInt64(info.pri_shared_pages_resident)
            swappedPages += UInt64(info.pri_pages_swapped_out)
            let next = info.pri_address &+ info.pri_size
            guard next > address else { break }
            address = next
            seen += 1
        }
        guard seen > 0 else { return nil }
        let page = UInt64(getpagesize())
        return (privatePages * page, sharedPages * page, swappedPages * page)
    }
}
#endif
