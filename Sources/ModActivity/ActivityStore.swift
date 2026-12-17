import AppleSauceCore
import Foundation

/// What kind of process this is. Activity Monitor groups processes in a similar way.
enum ProcessKind: String, Sendable, Codable {
    /// A regular app that can have windows ("Windowed Processes").
    case app
    /// A process of the user that is not a regular app, for example a helper or a command line tool.
    case background
    /// A process of macOS itself, or of another user.
    case system
}

/// One reading of one process. A field is nil when macOS does not give it to this user.
/// A nil field is never shown as zero.
struct ProcessReading: Sendable, Equatable {
    var pid: Int32
    var parentPID: Int32
    var uid: UInt32
    var user: String
    var name: String
    var path: String?
    var bundleID: String?
    var startTime: Date?
    /// The command line. The store fills it only when the caller asks for it.
    var arguments: [String]?
    var kind: ProcessKind
    /// User plus system CPU time, in nanoseconds.
    var cpuTimeNs: UInt64?
    /// Physical footprint (`ri_phys_footprint`). This is the number that Activity Monitor shows as Memory.
    var footprint: UInt64?
    var threads: Int?
    var diskReadBytes: UInt64?
    var diskWrittenBytes: UInt64?
    /// Energy that the kernel measured for this process, in nanojoules. It only grows.
    var energyNanojoules: UInt64?
    /// Apple's own Energy Impact score, summed over the life of the process. Nil when macOS does not give it.
    var energyImpactTotal: Double?

    init(
        pid: Int32, parentPID: Int32 = 0, uid: UInt32 = 0, user: String = "", name: String, path: String? = nil,
        bundleID: String? = nil, startTime: Date? = nil, arguments: [String]? = nil, kind: ProcessKind = .background,
        cpuTimeNs: UInt64? = nil, footprint: UInt64? = nil, threads: Int? = nil, diskReadBytes: UInt64? = nil,
        diskWrittenBytes: UInt64? = nil, energyNanojoules: UInt64? = nil, energyImpactTotal: Double? = nil
    ) {
        self.pid = pid
        self.parentPID = parentPID
        self.uid = uid
        self.user = user
        self.name = name
        self.path = path
        self.bundleID = bundleID
        self.startTime = startTime
        self.arguments = arguments
        self.kind = kind
        self.cpuTimeNs = cpuTimeNs
        self.footprint = footprint
        self.threads = threads
        self.diskReadBytes = diskReadBytes
        self.diskWrittenBytes = diskWrittenBytes
        self.energyNanojoules = energyNanojoules
        self.energyImpactTotal = energyImpactTotal
    }
}

/// All processes at one moment. `timeNs` comes from a clock that only goes forward.
struct ProcessSnapshot: Sendable, Equatable {
    var timeNs: UInt64
    var processes: [ProcessReading]
}

/// Extra detail for one process.
struct ProcessDetail: Sendable, Equatable {
    var reading: ProcessReading
    var executable: String?
    var environment: [EnvironmentVariable]?
    /// Resident memory ("real memory").
    var residentBytes: UInt64?
    var privateBytes: UInt64?
    var sharedBytes: UInt64?
    var compressedBytes: UInt64?
    var machPorts: Int?
    /// When the reading was taken. Used for the CPU rate.
    var timeNs: UInt64
}

struct EnvironmentVariable: Sendable, Equatable {
    var name: String
    var value: String
}

/// Cumulative CPU ticks of one core.
struct CoreTicks: Sendable, Equatable {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64

    var total: UInt64 { user &+ system &+ idle &+ nice }
}

struct CPUSnapshot: Sendable, Equatable {
    var timeNs: UInt64
    var cores: [CoreTicks]
}

enum CoreKind: String, Sendable, Codable {
    case performance
    case efficiency
}

enum ThermalLevel: String, Sendable, Codable {
    case nominal, fair, serious, critical
}

struct MemoryReading: Sendable, Equatable {
    var physicalBytes: UInt64
    /// Anonymous memory that apps use, without purgeable pages.
    var appBytes: UInt64
    var wiredBytes: UInt64
    var compressedBytes: UInt64
    /// File cache and purgeable pages.
    var cachedBytes: UInt64
    var swapUsedBytes: UInt64
    var swapTotalBytes: UInt64
    /// The value of `kern.memorystatus_vm_pressure_level`.
    var pressureLevel: Int
    var pageIns: UInt64
    var pageOuts: UInt64
    var swapIns: UInt64
    var swapOuts: UInt64

    /// The number that Activity Monitor calls "Memory Used".
    var usedBytes: UInt64 { appBytes &+ wiredBytes &+ compressedBytes }
}

struct BatteryReading: Sendable, Equatable {
    var percent: Int
    var charging: Bool
    var onAC: Bool
    /// Minutes until empty or until full. Nil when macOS is still working it out.
    var timeRemainingMinutes: Int?
    var cycleCount: Int?
    var condition: String?
    var maxCapacityPercent: Int?
    var voltageMillivolts: Int?
    /// Positive when the battery charges, negative when it gives power.
    var amperageMilliamps: Int?
}

struct SystemTimes: Sendable, Equatable {
    var boot: Date?
    var lastWake: Date?
    var lastSleep: Date?
    var lowPowerMode: Bool
}

struct VolumeReading: Sendable, Equatable {
    var name: String
    var mountPoint: String
    var fileSystem: String
    var totalBytes: UInt64
    var freeBytes: UInt64
}

/// Cumulative bytes that all storage drivers moved.
struct DiskCounters: Sendable, Equatable {
    var timeNs: UInt64
    var readBytes: UInt64
    var writtenBytes: UInt64
    var readOps: UInt64
    var writeOps: UInt64
}

struct InterfaceReading: Sendable, Equatable {
    var name: String
    var isUp: Bool
    var isLoopback: Bool
    var addresses: [String]
    var bytesIn: UInt64
    var bytesOut: UInt64
    var packetsIn: UInt64
    var packetsOut: UInt64
}

struct NetworkSnapshot: Sendable, Equatable {
    var timeNs: UInt64
    var interfaces: [InterfaceReading]
}

struct GPUReading: Sendable, Equatable {
    var name: String
    /// Nil when the driver does not give the value.
    var utilizationPercent: Double?
    var memoryInUseBytes: UInt64?
}

/// A program that applesauce runs because no API gives the data. The argument list is fixed.
/// Only a process id (an `Int32` that this code formats) goes into an argument.
enum ExternalCommand: Sendable, Equatable {
    case nettop(seconds: Int)
    case lsofFiles(pid: Int32)
    case lsofSockets(pid: Int32)
    case lsofListening
    case sample(pid: Int32)
    case pmsetSched
    case pmsetAssertions

    var executable: String {
        switch self {
        case .nettop: "/usr/bin/nettop"
        case .lsofFiles, .lsofSockets, .lsofListening: "/usr/sbin/lsof"
        case .sample: "/usr/bin/sample"
        case .pmsetSched, .pmsetAssertions: "/usr/bin/pmset"
        }
    }

    var arguments: [String] {
        switch self {
        case .nettop(let seconds):
            // Two samples. The first one is the base for the rate.
            return ["-P", "-L", "2", "-s", String(max(1, seconds)), "-J", "bytes_in,bytes_out", "-x"]
        case .lsofFiles(let pid): return ["-p", String(pid)]
        case .lsofSockets(let pid): return ["-nP", "-i", "-a", "-p", String(pid)]
        case .lsofListening: return ["-nP", "-iTCP", "-sTCP:LISTEN"]
        // `-file /dev/stdout` keeps `sample` from leaving a report file in /tmp.
        case .sample(let pid): return [String(pid), "1", "-file", "/dev/stdout"]
        case .pmsetSched: return ["-g", "sched"]
        case .pmsetAssertions: return ["-g", "assertions"]
        }
    }

    /// Seconds before the program is ended.
    var timeout: Double {
        switch self {
        case .nettop(let seconds): Double(max(1, seconds)) + 12
        case .lsofFiles, .lsofSockets, .lsofListening: 10
        case .sample: 15
        case .pmsetSched, .pmsetAssertions: 5
        }
    }
}

/// What a program wrote. The store returns nil when the program could not start or ran out of time.
struct CommandOutput: Sendable, Equatable {
    var stdout: String
    var status: Int32
}

/// The only way the activity module reaches the operating system.
/// The real store is `DarwinActivityStore`. Tests use a fake with fixed readings and fixture text.
protocol ActivityStore: Sendable {
    /// The user id, the process id and the parent process id of applesauce itself.
    var currentUID: UInt32 { get }
    var currentPID: Int32 { get }
    var parentPID: Int32 { get }

    func processSnapshot(includeArguments: Bool) async throws -> ProcessSnapshot
    /// Nil when the process does not exist.
    func processDetail(pid: Int32, includeEnvironment: Bool) async throws -> ProcessDetail?
    func cpuSnapshot() async throws -> CPUSnapshot
    /// One entry for each core, in the order of `cpuSnapshot`. Nil when the kind is not known.
    func coreKinds() async -> [CoreKind?]
    func loadAverages() async -> [Double]
    func thermalLevel() async -> ThermalLevel
    func memory() async throws -> MemoryReading
    /// Nil when this Mac has no battery.
    func battery() async -> BatteryReading?
    func systemTimes() async -> SystemTimes
    func volumes() async -> [VolumeReading]
    /// Nil when the storage statistics are not readable.
    func diskCounters() async -> DiskCounters?
    func networkSnapshot() async throws -> NetworkSnapshot
    /// Nil when macOS does not give the name of the Wi-Fi network.
    func wifiName() async -> String?
    func gpus() async -> [GPUReading]

    /// Runs one fixed program. Nil means "unavailable": it could not start, or it did not finish in time.
    func output(of command: ExternalCommand) async -> CommandOutput?

    /// Asks a regular app to quit (`NSRunningApplication.terminate()`). Returns false when macOS refuses.
    func terminateApp(pid: Int32) async -> Bool
    /// Sends SIGTERM, or SIGKILL when `force` is true.
    func sendSignal(pid: Int32, force: Bool) async throws
    /// False when the process is gone or only a zombie.
    func isAlive(pid: Int32) async -> Bool
}
