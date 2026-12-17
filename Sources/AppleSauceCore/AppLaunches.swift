import Foundation

#if canImport(AppKit)
import AppKit
#endif

/// One app that applesauce started because it was not running.
public struct LaunchRecord: Sendable, Equatable {
    public let pid: Int32
    public let bundleID: String
    public let name: String
    public let launchedAt: Date

    public init(pid: Int32, bundleID: String, name: String, launchedAt: Date = Date()) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.launchedAt = launchedAt
    }
}

/// The apps that applesauce started in this process (`launchedByApplesauce`).
///
/// - Only apps that were not running before the call are recorded.
/// - The list is in memory only. After a restart it is empty, so `quit_app` refuses by default.
///   When in doubt, applesauce does not quit an app.
/// - It is keyed by pid. A pid that macOS gives to a new process later does not match, because
///   `contains` also checks the bundle ID.
public final class AppLaunches: @unchecked Sendable {
    /// The list that every module of this process shares.
    public static let shared = AppLaunches()

    private let lock = NSLock()
    private var records: [Int32: LaunchRecord] = [:]

    public init() {}

    public func record(_ record: LaunchRecord) {
        lock.lock()
        defer { lock.unlock() }
        records[record.pid] = record
    }

    /// True when applesauce started this pid, and the pid still belongs to the same app.
    public func contains(pid: Int32, bundleID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records[pid]?.bundleID == bundleID
    }

    public func remove(pid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        records[pid] = nil
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }

    public var all: [LaunchRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records.values.sorted { $0.launchedAt < $1.launchedAt }
    }

    #if canImport(AppKit)
    /// Running apps with a Dock icon (`activationPolicy == .regular`), read fresh from the process list.
    /// `NSWorkspace.shared.runningApplications` is not used: it updates only while the main run loop runs,
    /// and the server's main thread does not run one, so the list goes out of date.
    public static func regularApps() -> [NSRunningApplication] {
        allApps().filter { $0.activationPolicy == .regular }
    }

    /// Every process that macOS knows as an app, read fresh from the process list.
    static func allApps() -> [NSRunningApplication] {
        let needed = proc_listallpids(nil, 0)
        guard needed > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(needed) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                return nil
            }
            return app
        }
    }

    /// Pids of the running instances of an app.
    public static func runningPIDs(bundleID: String) -> [Int32] {
        apps(bundleID: bundleID).map(\.processIdentifier)
    }

    /// The running instances of an app, whatever their activation policy: an app that is still starting may
    /// not have its final policy yet. Read fresh, like `regularApps`.
    static func apps(bundleID: String) -> [NSRunningApplication] {
        allApps().filter { $0.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    /// Runs `work`. If the app was not running before and runs after, its new pids are recorded.
    /// This catches apps that a script or a call starts as a side effect, for example `tell application "Notes"`.
    /// A failed call is still checked, because the app can start before the call fails.
    public func track<T: Sendable>(bundleID: String, _ work: () async throws -> T) async throws -> T {
        let wasRunning = !Self.runningPIDs(bundleID: bundleID).isEmpty
        do {
            let result = try await work()
            if !wasRunning { await recordNew(bundleID: bundleID) }
            return result
        } catch {
            if !wasRunning { await recordNew(bundleID: bundleID) }
            throw error
        }
    }

    /// Records the running instances of the app. An app that a script just started can take a moment to show in
    /// the process list, so this looks again for up to about 1 second.
    private func recordNew(bundleID: String) async {
        var found = Self.apps(bundleID: bundleID)
        for _ in 0..<5 where found.isEmpty {
            try? await Task.sleep(for: .milliseconds(200))
            found = Self.apps(bundleID: bundleID)
        }
        for app in found {
            record(
                LaunchRecord(
                    pid: app.processIdentifier, bundleID: bundleID, name: app.localizedName ?? bundleID,
                    launchedAt: app.launchDate ?? Date()))
        }
    }
    #endif
}
