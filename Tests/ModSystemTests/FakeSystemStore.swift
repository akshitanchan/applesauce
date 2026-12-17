import AppleSauceCore
import Foundation

@testable import ModSystem

/// A system store in memory. It records every call. It never touches the real clipboard, notifications or apps.
final class FakeSystemStore: SystemStore, @unchecked Sendable {
    struct State {
        var clipboard = ClipboardContent(text: nil, types: [])
        var calls: [String] = []
        var notified: (title: String?, message: String, subtitle: String?)?
        var opened: [URL] = []
        /// Each `open` call: the target and whether it asked for hidden.
        var openCalls: [(target: OpenTarget, hidden: Bool)] = []
        /// Installed apps that `open` with `app` can start: name, bundle ID, the pid it gets.
        var installed: [(name: String, bundleID: String, pid: Int32)] = [("TextEdit", "com.apple.TextEdit", 501)]
        /// The app that handles items (urls and files). Nil: the store does not say.
        var itemHandler: (name: String, bundleID: String, pid: Int32)?
        var running: [RunningApp] = []
        /// Pids that ignore a quit request.
        var stubborn: Set<Int32> = []
        var terminated: [Int32] = []
        var delay: Double = 0
        var failure: ToolError?
    }

    private let lock = NSLock()
    private var state: State

    init(_ state: State = State()) {
        self.state = state
    }

    func read<T>(_ body: (State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(state)
    }

    private func write(_ body: (inout State) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&state)
    }

    private func pause() async throws {
        let delay = read(\.delay)
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        if let failure = read(\.failure) { throw failure }
    }

    func clipboard() async -> ClipboardContent {
        write { $0.calls.append("clipboard") }
        return read(\.clipboard)
    }

    func setClipboard(_ text: String) async throws {
        write { $0.calls.append("setClipboard") }
        try await pause()
        write { $0.clipboard = ClipboardContent(text: text, types: ["public.utf8-plain-text"]) }
    }

    func notify(title: String?, message: String, subtitle: String?) async throws {
        write {
            $0.calls.append("notify")
            $0.notified = (title, message, subtitle)
        }
        try await pause()
    }

    func open(_ target: OpenTarget, hidden: Bool) async throws -> OpenedApp? {
        write {
            $0.calls.append("open")
            $0.openCalls.append((target, hidden))
            if case .item(let url) = target { $0.opened.append(url) }
        }
        try await pause()
        let app: (name: String, bundleID: String, pid: Int32)
        switch target {
        case .item:
            guard let handler = read(\.itemHandler) else { return nil }
            app = handler
        case .app(let text):
            guard
                let found = read(\.installed).first(where: {
                    $0.name.lowercased() == text.lowercased() || $0.bundleID == text
                })
            else {
                throw ToolError(.notFound, "There is no app named '\(text)' on this Mac.")
            }
            app = found
        }
        let existing = read(\.running).first { $0.bundleID == app.bundleID }
        if let existing {
            return OpenedApp(
                name: existing.name, bundleID: existing.bundleID, pid: existing.pid, wasRunning: true,
                hidden: existing.hidden)
        }
        write { $0.running.append(RunningApp(name: app.name, bundleID: app.bundleID, pid: app.pid, hidden: hidden)) }
        return OpenedApp(name: app.name, bundleID: app.bundleID, pid: app.pid, wasRunning: false, hidden: hidden)
    }

    func runningApps() async -> [RunningApp] {
        write { $0.calls.append("runningApps") }
        return read(\.running)
    }

    /// The fake has no force quit, like the real store: the protocol offers only a normal quit.
    func terminate(pid: Int32, timeout: Double) async -> Bool {
        write { $0.calls.append("terminate") }
        if read(\.stubborn).contains(pid) { return false }
        write {
            $0.terminated.append(pid)
            $0.running.removeAll { $0.pid == pid }
        }
        return true
    }
}
