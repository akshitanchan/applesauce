import Foundation

// Parsers for the text of nettop, lsof, pmset and sample, and for the raw process arguments.
// They hold no state and never start a program. Tests feed them fixture text from real output.

/// Bytes that one process moved on the network. nettop gives totals since the process started.
struct NetworkCounters: Sendable, Equatable {
    var bytesIn: UInt64
    var bytesOut: UInt64
}

enum NettopParser {
    /// Reads `nettop -P -L <n> -J bytes_in,bytes_out -x`. The result has one dictionary for each sample, keyed by pid.
    /// A sample starts at a header line (`,bytes_in,bytes_out,`). A row is `name.pid,bytes_in,bytes_out,`.
    /// The name can hold dots, so the pid is the text after the last dot.
    static func samples(_ text: String) -> [[Int32: NetworkCounters]] {
        var result: [[Int32: NetworkCounters]] = []
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix(",bytes_in") {
                result.append([:])
                continue
            }
            guard !result.isEmpty else { continue }
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3, let dot = fields[0].lastIndex(of: "."),
                let pid = Int32(fields[0][fields[0].index(after: dot)...]),
                let bytesIn = UInt64(fields[1]), let bytesOut = UInt64(fields[2])
            else { continue }
            result[result.count - 1][pid] = NetworkCounters(bytesIn: bytesIn, bytesOut: bytesOut)
        }
        return result
    }

    /// Bytes per second for each process between the first and the last sample.
    /// A process that is only in the last sample has no base, so it has no rate.
    static func rates(_ text: String, seconds: Double) -> [Int32: (bytesIn: Double, bytesOut: Double)] {
        let all = samples(text)
        guard all.count >= 2, seconds > 0, let first = all.first, let last = all.last else { return [:] }
        var rates: [Int32: (bytesIn: Double, bytesOut: Double)] = [:]
        for (pid, now) in last {
            guard let before = first[pid], now.bytesIn >= before.bytesIn, now.bytesOut >= before.bytesOut else {
                continue
            }
            rates[pid] = (
                Double(now.bytesIn - before.bytesIn) / seconds, Double(now.bytesOut - before.bytesOut) / seconds
            )
        }
        return rates
    }
}

struct OpenFile: Sendable, Equatable, Codable {
    var descriptor: String
    var type: String
    var name: String
}

struct SocketEntry: Sendable, Equatable, Codable {
    var pid: Int32
    var command: String
    var user: String
    var proto: String
    var address: String
    var state: String?
}

enum LsofParser {
    /// The columns of a normal lsof line: COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME.
    /// The NAME can hold spaces, so it is everything after the eighth column.
    private static func columns(_ line: Substring) -> (
        command: String, pid: Int32, user: String, fd: String, type: String, node: String, name: String
    )? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 6, let pid = Int32(parts[1]), parts[0] != "COMMAND" else { return nil }
        let command = String(parts[0]).replacingOccurrences(of: "\\x20", with: " ")
        // Some entries (a kqueue, for example) have no SIZE/OFF and NODE columns. Their NAME starts at the sixth column.
        guard parts.count >= 9 else {
            return (
                command, pid, String(parts[2]), String(parts[3]), String(parts[4]), "",
                parts[5...].joined(separator: " ")
            )
        }
        return (
            command, pid, String(parts[2]), String(parts[3]), String(parts[4]), String(parts[7]),
            parts[8...].joined(separator: " ")
        )
    }

    /// Open files. At most `limit` entries come back. `truncated` is true when more lines were there.
    static func files(_ text: String, limit: Int) -> (files: [OpenFile], truncated: Bool) {
        var files: [OpenFile] = []
        var truncated = false
        for line in text.split(whereSeparator: \.isNewline) {
            guard let row = columns(line) else { continue }
            if files.count >= limit {
                truncated = true
                break
            }
            files.append(OpenFile(descriptor: row.fd, type: row.type, name: row.name))
        }
        return (files, truncated)
    }

    /// Network sockets. The state is the text in parentheses at the end, for example `LISTEN` or `ESTABLISHED`.
    static func sockets(_ text: String) -> [SocketEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let row = columns(line), row.node == "TCP" || row.node == "UDP" else { return nil }
            var address = row.name
            var state: String?
            if address.hasSuffix(")"), let open = address.lastIndex(of: "(") {
                state = String(address[address.index(after: open)..<address.index(before: address.endIndex)])
                address = String(address[..<open]).trimmingCharacters(in: .whitespaces)
            }
            return SocketEntry(
                pid: row.pid, command: row.command, user: row.user, proto: row.node, address: address, state: state)
        }
    }
}

/// One wake, power on, sleep or shutdown that is planned.
struct PowerEvent: Sendable, Equatable, Codable {
    var kind: String
    /// The date from `pmset`, or nil for a repeating event.
    var date: Date?
    /// The text after the kind, for a repeating event.
    var detail: String?
    var owner: String?
    var repeating: Bool
}

/// A process that holds an assertion that keeps the Mac awake.
struct SleepAssertion: Sendable, Equatable, Codable {
    var pid: Int32
    var process: String
    var type: String
    var name: String
    var held: String
}

enum PmsetParser {
    /// Reads `pmset -g sched`.
    /// - `Scheduled power events:` rows look like `[0]  wake at 07/03/2026 09:45:00 by 'owner'`.
    /// - `Repeating power events:` rows look like `wakepoweron at 8:00AM weekdays`. They stay as text.
    static func events(_ text: String, timeZone: TimeZone = .current) -> [PowerEvent] {
        var repeating = false
        var events: [PowerEvent] = []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MM/dd/yyyy HH:mm:ss"
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Repeating power events") {
                repeating = true
                continue
            }
            if line.hasPrefix("Scheduled power events") {
                repeating = false
                continue
            }
            if line.isEmpty || line.hasSuffix(":") || line.hasPrefix("No ") { continue }
            if repeating {
                let words = line.split(separator: " ", maxSplits: 1)
                events.append(
                    PowerEvent(
                        kind: String(words[0]), date: nil, detail: words.count > 1 ? String(words[1]) : nil, owner: nil,
                        repeating: true))
                continue
            }
            // Drop the `[0]` index in front.
            var body = Substring(line)
            if body.hasPrefix("["), let close = body.firstIndex(of: "]") {
                body = body[body.index(after: close)...].drop { $0 == " " }
            }
            guard let at = body.range(of: " at ") else { continue }
            let kind = String(body[..<at.lowerBound])
            var rest = body[at.upperBound...]
            var owner: String?
            if let by = rest.range(of: " by '") {
                owner = String(rest[by.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                rest = rest[..<by.lowerBound]
            }
            events.append(
                PowerEvent(
                    kind: kind, date: formatter.date(from: String(rest)), detail: nil, owner: owner, repeating: false))
        }
        return events
    }

    /// Assertion types that keep the Mac or its display awake.
    static let awakeTypes: Set<String> = [
        "PreventUserIdleSystemSleep", "PreventSystemSleep", "PreventUserIdleDisplaySleep", "NoIdleSleepAssertion",
        "NoDisplaySleepAssertion", "InternalPreventSleep", "InternalPreventDisplaySleep",
    ]

    /// Reads `pmset -g assertions`. It returns the assertions that keep the Mac awake, in the order of the text.
    static func assertions(_ text: String) -> [SleepAssertion] {
        // pid 8831(caffeinate): [0x000087600001999c] 49:13:02 PreventUserIdleSystemSleep named: "caffeinate command-line tool"
        let pattern = #/^\s*pid (\d+)\((.*)\): \[0x[0-9a-fA-F]+\] (\S+) (\w+) named: "(.*)"/#
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let match = try? pattern.firstMatch(in: line), let pid = Int32(match.1),
                awakeTypes.contains(String(match.4))
            else { return nil }
            return SleepAssertion(
                pid: pid, process: String(match.2), type: String(match.4), name: String(match.5), held: String(match.3))
        }
    }
}

enum SampleParser {
    /// The top of the call tree from `sample`. It starts at `Call graph:` and ends at the first blank line
    /// after the tree, or after `limit` lines. Nil when the text holds no call graph.
    static func callTree(_ text: String, limit: Int) -> (lines: [String], truncated: Bool)? {
        let all = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let start = all.firstIndex(where: { $0.hasPrefix("Call graph:") }) else { return nil }
        var tree: [String] = []
        var truncated = false
        for line in all[(start + 1)...] {
            if line.hasPrefix("Total number in stack") || line.hasPrefix("Sort by top of stack") { break }
            if line.allSatisfy(\.isWhitespace) {
                if tree.isEmpty { continue }
                break
            }
            if tree.count >= limit {
                truncated = true
                break
            }
            tree.append(String(line))
        }
        return (tree, truncated)
    }
}

/// The result of `sysctl KERN_PROCARGS2` for one process.
struct ProcessArguments: Sendable, Equatable {
    var executable: String
    var arguments: [String]
    var environment: [EnvironmentVariable]
}

enum ProcArgsParser {
    /// Layout: an Int32 `argc`, the executable path, NUL padding, `argc` arguments, then `NAME=value` variables.
    /// The variables end at an empty string. Text after it (the "apple" strings) is not part of the environment.
    static func parse(_ data: Data) -> ProcessArguments? {
        let bytes = [UInt8](data)
        guard bytes.count > 4 else { return nil }
        let argc = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        guard argc >= 0, argc < 100_000 else { return nil }
        var index = 4
        func readString() -> String? {
            guard index < bytes.count else { return nil }
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
            defer { index = min(end + 1, bytes.count) }
            return String(decoding: bytes[index..<end], as: UTF8.self)
        }
        guard let executable = readString() else { return nil }
        while index < bytes.count, bytes[index] == 0 { index += 1 }
        var arguments: [String] = []
        for _ in 0..<argc {
            guard let argument = readString() else { break }
            arguments.append(argument)
        }
        var environment: [EnvironmentVariable] = []
        while let entry = readString(), !entry.isEmpty {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            environment.append(
                EnvironmentVariable(name: String(entry[..<equals]), value: String(entry[entry.index(after: equals)...]))
            )
        }
        return ProcessArguments(executable: executable, arguments: arguments, environment: environment)
    }
}
