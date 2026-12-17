import AppleSauceCore
import Foundation
import MCP

/// The rules of `signal_process`. They have no switch to turn them off.
enum SignalGuard {
    /// Process names that are never signalled. The check ignores case and looks at the name and at the file name of the path.
    static let protectedNames: Set<String> = [
        "launchd", "kernel_task", "windowserver", "loginwindow", "finder", "dock", "systemuiserver", "controlcenter",
    ]
    /// The Claude desktop app and its helper processes.
    static let claudeBundleID = "com.anthropic.claudefordesktop"
    static let protectedBundleIDs: Set<String> = [
        "com.apple.finder", "com.apple.dock", "com.apple.loginwindow", "com.apple.systemuiserver",
        "com.apple.controlcenter", "com.apple.windowserver", claudeBundleID,
    ]

    /// Why this process must not be signalled, or nil when the rules allow it.
    static func refusal(pid: Int32, reading: ProcessReading, uid: UInt32, ownPID: Int32, parentPID: Int32) -> String? {
        if pid == ownPID { return "pid \(pid) is applesauce itself." }
        if pid == parentPID { return "pid \(pid) is the parent process of applesauce." }
        if reading.uid != uid { return "\(reading.name) (pid \(pid)) belongs to another user." }
        if isProtected(reading) { return "\(reading.name) (pid \(pid)) is a protected process." }
        return nil
    }

    static func isProtected(_ reading: ProcessReading) -> Bool {
        let fileName = reading.path.map { ($0 as NSString).lastPathComponent.lowercased() }
        if protectedNames.contains(reading.name.lowercased()) || fileName.map(protectedNames.contains) == true {
            return true
        }
        if let bundle = reading.bundleID?.lowercased() {
            if protectedBundleIDs.contains(bundle) || bundle.hasPrefix(claudeBundleID + ".") { return true }
        }
        return reading.path?.contains("/Claude.app/") == true
    }
}

extension ActivityModule {
    private struct SignalResult: Encodable {
        let result: String
        let pid: Int32
        let name: String
        let signal: String
        let waitedSeconds: Int?
    }

    /// Time between two checks while the module waits for a process to end.
    static let pollSeconds = 0.1

    private func refused(_ reason: String, fix: String) -> ToolError {
        ToolError(.refused, "refused: \(reason)", fix: fix)
    }

    func signalProcess(_ args: Arguments) async throws -> ToolOutput {
        guard let pidValue = try args.int("pid") else { throw ToolError.invalidInput("'pid' is required.") }
        // A negative pid would address a whole process group. It is never valid input.
        guard pidValue >= 0, pidValue <= Int(Int32.max) else {
            throw ToolError.invalidInput("'pid' must be a process id, a number from 0 to \(Int32.max).")
        }
        let signalText = try args.string("signal") ?? "term"
        guard signalText == "term" || signalText == "kill" else {
            throw ToolError.invalidInput("'signal' must be 'term' or 'kill'.")
        }
        let timeout = try args.int("timeout_seconds", default: 10, range: 1...30)
        let confirm = try args.bool("confirm") ?? false
        let force = signalText == "kill"
        let pid = Int32(pidValue)

        // Rules that need no look at the process come first.
        if pid == 0 || pid == 1 {
            throw refused(
                "pid \(pid) is a protected process.", fix: "Stop a user process instead. Call 'processes' to find it.")
        }
        if force, !confirm {
            throw refused(
                "'kill' needs confirm true.",
                fix: "Send 'term' first. If the process stays, repeat with signal 'kill' and confirm true.")
        }

        let uid = store.currentUID
        let ownPID = store.currentPID
        let parentPID = store.parentPID
        guard let detail = try await backend({ try await $0.processDetail(pid: pid, includeEnvironment: false) })
        else {
            throw ToolError(
                .notFound, "There is no process with pid \(pid).", fix: "Call 'processes' to see the running processes."
            )
        }
        let reading = detail.reading
        if let reason = SignalGuard.refusal(
            pid: pid, reading: reading, uid: uid, ownPID: ownPID, parentPID: parentPID)
        {
            throw refused(reason, fix: "applesauce never stops system processes, other users' processes or itself.")
        }
        if force, !terms.hasRecentFailedTerm(pid: pid, startTime: reading.startTime) {
            throw refused(
                "send term first. A 'kill' needs a 'term' on the same pid in the last \(Int(TermMemory.window)) seconds that did not stop it.",
                fix: "Call signal_process with signal 'term' for this pid. If it is still running, call 'kill' again.")
        }

        if force {
            try await backend { try await $0.sendSignal(pid: pid, force: true) }
        } else if reading.kind == .app {
            // A regular app gets a normal quit request, so it can save its work.
            let accepted = try await backend { await $0.terminateApp(pid: pid) }
            if !accepted {
                throw ToolError(
                    .internalError, "macOS did not accept the quit request for \(reading.name) (pid \(pid)).",
                    fix: "The app may be quitting already. Check with 'processes'.")
            }
        } else {
            try await backend { try await $0.sendSignal(pid: pid, force: false) }
        }

        let polls = Int(Double(timeout) / Self.pollSeconds)
        for _ in 0..<polls {
            if try await !backend({ await $0.isAlive(pid: pid) }) { break }
            await sleeper(Self.pollSeconds)
        }
        let alive = try await backend { await $0.isAlive(pid: pid) }
        if !alive {
            terms.forget(pid: pid)
            launches.remove(pid: pid)
            return try ToolOutput(
                text: "terminated \(reading.name) (\(pid))",
                payload: SignalResult(
                    result: "terminated", pid: pid, name: reading.name, signal: signalText, waitedSeconds: nil))
        }
        if !force { terms.recordFailedTerm(pid: pid, startTime: reading.startTime) }
        return try ToolOutput(
            text: "still running after \(timeout)s: \(reading.name) (\(pid))",
            payload: SignalResult(
                result: "still_running", pid: pid, name: reading.name, signal: signalText, waitedSeconds: timeout))
    }
}
