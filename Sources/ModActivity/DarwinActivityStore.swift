// The real activity store. libproc, IOKit and AppKit exist on macOS only.
#if os(macOS)
import AppKit
import AppleSauceCore
import Darwin
import Foundation

/// The real store. It reads the process list with libproc, the machine state with sysctl, the Mach host
/// calls and IOKit, and it runs nettop, lsof, sample and pmset only through `runProcess`.
final class DarwinActivityStore: ActivityStore, @unchecked Sendable {
    let currentUID = getuid()
    let currentPID = getpid()
    var parentPID: Int32 { getppid() }

    /// Names of users, by uid. `getpwuid` is not thread safe, so a lock guards the cache.
    private let lock = NSLock()
    private var userNames: [UInt32: String] = [:]
    private var energySource: EnergySource?
    private let timebase: (numer: UInt64, denom: UInt64)
    let energyImpact = EnergyImpactReader()

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebase = (UInt64(info.numer), UInt64(max(info.denom, 1)))
    }

    // MARK: clocks and units

    /// A clock that only goes forward, in nanoseconds. It stops while the Mac sleeps, as the CPU time does.
    func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Mach time units to nanoseconds. On Apple silicon one unit is not one nanosecond.
    func nanoseconds(machTime: UInt64) -> UInt64 {
        let (high, low) = machTime.multipliedFullWidth(by: timebase.numer)
        return timebase.denom == 1 ? low : timebase.denom.dividingFullWidth((high, low)).quotient
    }

    func userName(uid: UInt32) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let name = userNames[uid] { return name }
        let name = getpwuid(uid).map { String(cString: $0.pointee.pw_name) } ?? String(uid)
        userNames[uid] = name
        return name
    }

    // MARK: energy source

    /// The field of `rusage_info` that gives measured energy on this Mac.
    enum EnergySource: String {
        case energyNanojoules = "ri_energy_nj"
        case billedEnergy = "ri_billed_energy"
        case none
    }

    /// Finds out once which field the OS fills. The probe burns CPU for a short time in this process and
    /// checks which counter grew. A field that stays zero for a busy process is not used.
    func detectEnergySource() -> EnergySource {
        lock.lock()
        if let known = energySource {
            lock.unlock()
            return known
        }
        lock.unlock()
        let before = Self.rusage(pid: currentPID)
        let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 60_000_000
        var sink = 0.0
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline { sink += sin(sink + 1) }
        _ = sink
        let after = Self.rusage(pid: currentPID)
        let found: EnergySource
        if let before, let after, after.ri_energy_nj > before.ri_energy_nj {
            found = .energyNanojoules
        } else if let before, let after, after.ri_billed_energy > before.ri_billed_energy {
            found = .billedEnergy
        } else {
            found = .none
        }
        lock.lock()
        energySource = found
        lock.unlock()
        return found
    }

    static func doctorLines() -> [String] {
        let store = DarwinActivityStore()
        let source = store.detectEnergySource()
        let lines = [
            "energy source: \(source == .none ? "not available (the kernel gave no energy for a busy process)" : source.rawValue)"
        ]
        return lines + ["energy impact: \(store.energyImpact.statusText)"]
    }

    // MARK: external programs

    func output(of command: ExternalCommand) async -> CommandOutput? {
        guard
            let result = try? await runProcess(
                executable: command.executable, arguments: command.arguments, timeout: command.timeout,
                outputLimit: 20 * 1024 * 1024, stopAtOutputLimit: true)
        else { return nil }
        return CommandOutput(stdout: result.stdoutText, status: result.status)
    }

    // MARK: actions

    func terminateApp(pid: Int32) async -> Bool {
        // A fresh lookup. A kept object can be stale, so `isTerminated` is not used.
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.terminate()
    }

    func sendSignal(pid: Int32, force: Bool) async throws {
        if kill(pid, force ? SIGKILL : SIGTERM) == 0 { return }
        let code = errno
        if code == ESRCH {
            throw ToolError(
                .notFound, "There is no process with pid \(pid).", fix: "Call 'processes' to see the running processes."
            )
        }
        throw ToolError(
            code == EPERM ? .permissionDenied : .internalError,
            "macOS refused the signal for pid \(pid): \(String(cString: strerror(code))).",
            fix: "Only processes of the current user can be stopped.")
    }

    func isAlive(pid: Int32) async -> Bool {
        guard let info = Self.bsdInfo(pid: pid) else { return false }
        // A zombie has ended. Only its parent has not collected the exit status yet.
        return info.pbi_status != UInt32(SZOMB)
    }
}
#endif
