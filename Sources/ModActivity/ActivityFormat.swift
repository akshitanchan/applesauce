import Foundation

/// Text for numbers. Sizes use 1024 steps and the names KB, MB and GB, as Activity Monitor does.
enum ActivityFormat {
    static func bytes(_ value: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var amount = Double(value)
        var index = 0
        while amount >= 1024, index < units.count - 1 {
            amount /= 1024
            index += 1
        }
        if index == 0 { return "\(value) B" }
        return String(format: "%.1f %@", amount, units[index])
    }

    static func bytes(_ value: UInt64?) -> String {
        value.map { bytes($0) } ?? ""
    }

    /// Bytes per second, for example `1.5 MB/s`.
    static func rate(_ value: Double?) -> String {
        guard let value else { return "" }
        return bytes(UInt64(max(0, value.rounded()))) + "/s"
    }

    static func percent(_ value: Double?) -> String {
        value.map { String(format: "%.1f%%", $0) } ?? ""
    }

    static func watts(_ value: Double?) -> String {
        value.map { String(format: "%.2f W", $0) } ?? ""
    }

    static func number(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? ""
    }

    /// CPU time as `m:ss.cc`, or `h:mm:ss.cc` from one hour on.
    static func cpuTime(nanoseconds: UInt64?) -> String {
        guard let nanoseconds else { return "" }
        let centis = nanoseconds / 10_000_000
        let hundredths = centis % 100
        let totalSeconds = centis / 100
        let seconds = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        if hours > 0 { return String(format: "%llu:%02llu:%02llu.%02llu", hours, minutes, seconds, hundredths) }
        return String(format: "%llu:%02llu.%02llu", minutes, seconds, hundredths)
    }

    /// A span as `3d 4h 5m`. Short spans show the seconds.
    static func duration(seconds: Double) -> String {
        let total = Int(max(0, seconds.rounded()))
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m \(total % 60)s" }
        return "\(total)s"
    }

    static func minutes(_ value: Int) -> String {
        "\(value / 60):" + String(format: "%02d", value % 60)
    }

    static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }
}

/// Rate math on two readings. A counter that goes down means a new process or a reset: there is no rate then.
enum ActivityMath {
    /// The part of a counter that grew, per second. Nil when a reading is missing or the counter went down.
    static func perSecond(_ first: UInt64?, _ second: UInt64?, seconds: Double) -> Double? {
        guard let first, let second, second >= first, seconds > 0 else { return nil }
        return Double(second - first) / seconds
    }

    static func perSecond(_ first: Double?, _ second: Double?, seconds: Double) -> Double? {
        guard let first, let second, second >= first, seconds > 0 else { return nil }
        return (second - first) / seconds
    }

    static func seconds(from first: UInt64, to second: UInt64) -> Double {
        second > first ? Double(second - first) / 1e9 : 0
    }

    /// CPU use in percent of one core, so a busy process with two threads can show 200.
    static func cpuPercent(_ first: UInt64?, _ second: UInt64?, seconds: Double) -> Double? {
        perSecond(first, second, seconds: seconds).map { $0 / 1e9 * 100 }
    }

    /// Watts from two nanojoule readings.
    static func watts(_ first: UInt64?, _ second: UInt64?, seconds: Double) -> Double? {
        perSecond(first, second, seconds: seconds).map { $0 / 1e9 }
    }

    /// Share of ticks that one kind used between two readings, in percent.
    static func share(_ first: CoreTicks, _ second: CoreTicks, _ pick: KeyPath<CoreTicks, UInt64>) -> Double? {
        guard second.total > first.total else { return nil }
        let total = Double(second.total - first.total)
        guard second[keyPath: pick] >= first[keyPath: pick] else { return nil }
        return Double(second[keyPath: pick] - first[keyPath: pick]) / total * 100
    }
}

/// Memory pressure from `kern.memorystatus_vm_pressure_level`.
enum MemoryPressure {
    static func name(level: Int) -> String {
        switch level {
        case 1: "normal"
        case 2: "warning"
        case 4: "critical"
        default: "unknown (level \(level))"
        }
    }
}

/// Env variables that can hold a secret. The name check ignores case.
enum EnvironmentRedaction {
    static let markers = ["KEY", "TOKEN", "SECRET", "PASS", "AUTH", "COOKIE", "CREDENTIAL"]

    static func isSecretName(_ name: String) -> Bool {
        let upper = name.uppercased()
        return markers.contains { upper.contains($0) }
    }

    /// `NAME=value` lines. The value of a secret name shows as `<redacted>`.
    static func lines(_ variables: [EnvironmentVariable]) -> [String] {
        variables.map { "\($0.name)=\(isSecretName($0.name) ? "<redacted>" : $0.value)" }
    }
}
