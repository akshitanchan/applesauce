import AppleSauceCore
import Foundation
import MCP

@testable import ModActivity

/// An activity store in memory. It never reads the real machine and never signals a real process.
/// A list of readings gives one answer for each call. The last answer repeats.
final class FakeActivityStore: ActivityStore, @unchecked Sendable {
    struct State {
        var uid: UInt32 = 501
        var pid: Int32 = 100
        var parent: Int32 = 90
        var snapshots: [ProcessSnapshot] = []
        var details: [Int32: ProcessDetail] = [:]
        var cpu: [CPUSnapshot] = []
        var kinds: [CoreKind?] = []
        var load: [Double] = [1, 2, 3]
        var thermal: ThermalLevel = .nominal
        var memory = MemoryReading(
            physicalBytes: 16 << 30, appBytes: 4 << 30, wiredBytes: 2 << 30, compressedBytes: 1 << 30,
            cachedBytes: 3 << 30, swapUsedBytes: 0, swapTotalBytes: 0, pressureLevel: 1, pageIns: 10, pageOuts: 2,
            swapIns: 3, swapOuts: 4)
        var battery: BatteryReading?
        var times = SystemTimes(boot: nil, lastWake: nil, lastSleep: nil, lowPowerMode: false)
        var volumes: [VolumeReading] = []
        var disk: [DiskCounters?] = []
        var networks: [NetworkSnapshot] = []
        var wifi: String?
        var gpus: [GPUReading] = []
        /// The answer for a command. A command that is not here, or has nil, is unavailable.
        var outputs: [String: CommandOutput] = [:]
        var outputDelay: Double = 0
        var alive: Set<Int32> = []
        /// A signal that ends the process: "term" or "kill" with the pid.
        var diesOn: Set<String> = []
        var appRefusesQuit = false
        var snapshotIndex = 0
        var cpuIndex = 0
        var diskIndex = 0
        var networkIndex = 0
        var calls: [String] = []
        var terminated: [Int32] = []
        var signals: [String] = []
    }

    private let lock = NSLock()
    private var state: State

    init(_ state: State = State()) { self.state = state }

    func read<T>(_ body: (State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(state)
    }

    private func write<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    func update(_ body: (inout State) -> Void) { write { body(&$0) } }

    static func key(_ command: ExternalCommand) -> String { String(describing: command) }

    var currentUID: UInt32 { read(\.uid) }
    var currentPID: Int32 { read(\.pid) }
    var parentPID: Int32 { read(\.parent) }

    private static func pick<T>(_ list: [T], _ index: inout Int) -> T? {
        guard !list.isEmpty else { return nil }
        defer { index += 1 }
        return list[min(index, list.count - 1)]
    }

    func processSnapshot(includeArguments: Bool) async throws -> ProcessSnapshot {
        write { state in
            state.calls.append("processSnapshot(arguments: \(includeArguments))")
            return Self.pick(state.snapshots, &state.snapshotIndex)
        } ?? ProcessSnapshot(timeNs: 0, processes: [])
    }

    func processDetail(pid: Int32, includeEnvironment: Bool) async throws -> ProcessDetail? {
        write { $0.calls.append("processDetail(\(pid))") }
        return read { $0.details[pid] }
    }

    func cpuSnapshot() async throws -> CPUSnapshot {
        write { state in Self.pick(state.cpu, &state.cpuIndex) } ?? CPUSnapshot(timeNs: 0, cores: [])
    }

    func coreKinds() async -> [CoreKind?] { read(\.kinds) }
    func loadAverages() async -> [Double] { read(\.load) }
    func thermalLevel() async -> ThermalLevel { read(\.thermal) }
    func memory() async throws -> MemoryReading { read(\.memory) }
    func battery() async -> BatteryReading? { read(\.battery) }
    func systemTimes() async -> SystemTimes { read(\.times) }
    func volumes() async -> [VolumeReading] { read(\.volumes) }

    func diskCounters() async -> DiskCounters? {
        write { state in Self.pick(state.disk, &state.diskIndex) } ?? nil
    }

    func networkSnapshot() async throws -> NetworkSnapshot {
        write { state in Self.pick(state.networks, &state.networkIndex) } ?? NetworkSnapshot(timeNs: 0, interfaces: [])
    }

    func wifiName() async -> String? { read(\.wifi) }
    func gpus() async -> [GPUReading] { read(\.gpus) }

    func output(of command: ExternalCommand) async -> CommandOutput? {
        write { $0.calls.append("output(\(Self.key(command)))") }
        let delay = read(\.outputDelay)
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        return read { $0.outputs[Self.key(command)] }
    }

    func terminateApp(pid: Int32) async -> Bool {
        write { state in
            state.terminated.append(pid)
            if state.diesOn.contains("term \(pid)") { state.alive.remove(pid) }
        }
        return !read(\.appRefusesQuit)
    }

    func sendSignal(pid: Int32, force: Bool) async throws {
        write { state in
            state.signals.append("\(force ? "kill" : "term") \(pid)")
            if state.diesOn.contains("\(force ? "kill" : "term") \(pid)") { state.alive.remove(pid) }
        }
    }

    func isAlive(pid: Int32) async -> Bool { read { $0.alive.contains(pid) } }
}

// MARK: builders

extension ProcessReading {
    static func make(
        _ pid: Int32, _ name: String, uid: UInt32 = 501, kind: ProcessKind = .background, bundle: String? = nil,
        path: String? = nil, start: Date? = Date(timeIntervalSince1970: 1_000_000), cpuNs: UInt64? = 0,
        footprint: UInt64? = 1 << 20, energy: UInt64? = 0, diskRead: UInt64? = 0, diskWritten: UInt64? = 0,
        impact: Double? = nil, arguments: [String]? = nil
    ) -> ProcessReading {
        ProcessReading(
            pid: pid, parentPID: 1, uid: uid, user: uid == 501 ? "aki" : "root", name: name, path: path,
            bundleID: bundle, startTime: start, arguments: arguments, kind: kind, cpuTimeNs: cpuNs,
            footprint: footprint,
            threads: 2, diskReadBytes: diskRead, diskWrittenBytes: diskWritten, energyNanojoules: energy,
            energyImpactTotal: impact)
    }
}

extension ProcessDetail {
    static func make(_ reading: ProcessReading, timeNs: UInt64 = 0, environment: [EnvironmentVariable]? = nil)
        -> ProcessDetail
    {
        ProcessDetail(
            reading: reading, executable: reading.path, environment: environment, residentBytes: nil,
            privateBytes: nil, sharedBytes: nil, compressedBytes: nil, machPorts: nil, timeNs: timeNs)
    }
}

/// Runs a module call and gives back the text. A call that fails gives the error.
func output(_ module: ActivityModule, _ tool: String, _ args: [String: Value] = [:]) async throws -> ToolOutput {
    try await module.call(tool, Arguments(args))
}
