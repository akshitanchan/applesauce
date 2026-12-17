#if os(macOS)
import Darwin
import Foundation

/// Apple's Energy Impact score, from the private libpmsample and libpmenergy libraries.
///
/// The functions are loaded at run time with `dlopen` and `dlsym`. Without the symbols, there is no score.
/// The functions need a task port. A normal user gets one only for its own process, so the score is read
/// for applesauce itself, and for every process when applesauce runs as root. For all other processes the
/// score stays nil. The code never calls `task_for_pid` on another process of a normal user, because that
/// can open a security prompt.
///
/// The call follows Chromium's old use of the same functions: `pm_sample_task(task, buffer, mach_time, flags)`
/// fills a buffer, and `pm_energy_impact(buffer)` turns it into one number that only grows.
/// The buffer is opaque and its size is private. Chromium found 384 bytes. This code gives 4096 zeroed bytes.
final class EnergyImpactReader: @unchecked Sendable {
    private typealias SampleFunction = @convention(c) (mach_port_t, UnsafeMutableRawPointer, UInt64, UInt8) -> Int32
    private typealias ImpactFunction = @convention(c) (UnsafeMutableRawPointer) -> Double

    private let sample: SampleFunction?
    private let impact: ImpactFunction?
    /// Everything except network use. Reading the network use can hang.
    private static let flags: UInt8 = 0xff & ~0x8
    private static let bufferSize = 4096

    init() {
        let sampleLibrary = dlopen("/usr/lib/libpmsample.dylib", RTLD_NOW)
        let energyLibrary = dlopen("/usr/lib/libpmenergy.dylib", RTLD_NOW)
        if let sampleLibrary, let energyLibrary, let sampleSymbol = dlsym(sampleLibrary, "pm_sample_task"),
            let impactSymbol = dlsym(energyLibrary, "pm_energy_impact")
        {
            sample = unsafeBitCast(sampleSymbol, to: SampleFunction.self)
            impact = unsafeBitCast(impactSymbol, to: ImpactFunction.self)
        } else {
            sample = nil
            impact = nil
        }
    }

    var symbolsFound: Bool { sample != nil && impact != nil }

    /// The raw number of `pm_energy_impact` is not the number that Activity Monitor and `top` show.
    /// On the Mac of the first test it was about 32 times bigger, and the ratio was not exact enough to trust.
    /// A scale that applesauce found by itself would be a guess, so the score stays off until the scale is known.
    /// TODO: turn this on after a check against Activity Monitor with the real scale from Apple's headers,
    /// or from a run as root. Until then the column is empty.
    static let scaleIsVerified = false

    var statusText: String {
        guard symbolsFound else { return "not available (the private symbols were not found)" }
        guard Self.scaleIsVerified else {
            return
                "not available (the symbols exist, but the scale of the score is not verified, so the column stays empty)"
        }
        return "available for applesauce itself, and for all processes when applesauce runs as root"
    }

    /// The summed score of one process, or nil when the symbols or the task port are missing.
    func total(pid: Int32, ownPID: Int32) -> Double? {
        guard Self.scaleIsVerified, let sample, let impact else { return nil }
        var port: mach_port_t = 0
        var owned = false
        if pid == ownPID {
            port = task_self_trap()
        } else if geteuid() == 0 {
            guard task_for_pid(task_self_trap(), pid, &port) == KERN_SUCCESS else { return nil }
            owned = true
        } else {
            return nil
        }
        defer { if owned { mach_port_deallocate(task_self_trap(), port) } }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: Self.bufferSize)
        guard sample(port, buffer, mach_absolute_time(), Self.flags) == 0 else { return nil }
        let value = impact(buffer)
        return value.isFinite ? value : nil
    }
}
#endif
