// SQLite3 ships with macOS only.
#if os(macOS)
import Foundation
import SQLite3

/// The result of one read-only query.
public struct SQLiteQueryResult: Sendable, Equatable {
    public let columns: [String]
    /// Each cell as display text: `null`, `<blob n bytes>`, a number, or text.
    public let rows: [[String]]
    /// True when there were more rows than the limit.
    public let limited: Bool
}

/// Runs one read-only statement on a SQLite file that another app owns, for example an app database.
///
/// Read-only is enforced in layers:
/// - The file opens with `mode=ro` and `SQLITE_OPEN_READONLY`. Not `immutable=1`, which ignores the write-ahead log.
/// - `PRAGMA query_only = ON` runs right after the open.
/// - Only one statement passes, and SQLite must report it as read-only (`sqlite3_stmt_readonly`).
///   `ATTACH`, `DETACH`, `VACUUM` and pragmas that set a value are refused by name.
/// - Each call opens, reads and closes. It never holds a connection, so the owner's checkpoints are not blocked.
/// - Nothing is copied, moved or created next to the file.
public enum SQLiteQuery {
    /// Longest text cell, in characters. Longer text ends with `[truncated]`.
    public static let cellLimit = 2000
    /// Milliseconds that SQLite waits for a lock.
    static let busyTimeout: Int32 = 2000
    /// Pragmas that may take an argument in parentheses: they only read.
    static let readingPragmas: Set<String> = [
        "table_info", "table_xinfo", "index_list", "index_info", "index_xinfo", "foreign_key_list",
    ]

    private struct Busy: Error {}

    /// - Parameters:
    ///   - path: absolute path of the database file.
    ///   - sql: one statement.
    ///   - bindings: values for `?` placeholders.
    ///   - limit: most rows to return.
    ///   - retries: extra attempts when the database is locked. The wait between attempts is `backoff` seconds.
    public static func run(
        path: String, sql: String, bindings: [SQLiteValue] = [], limit: Int,
        retries: Int = 2, backoff: Double = 0.5
    ) async throws -> SQLiteQueryResult {
        try check(sql)
        var attempt = 0
        while true {
            do {
                return try runOnce(path: path, sql: sql, bindings: bindings, limit: limit)
            } catch is Busy {
                guard attempt < retries else {
                    throw ToolError(
                        .timeout, "busy, try again: another app holds a lock on '\(name(of: path))'.",
                        fix: "Try again in a few seconds.")
                }
                attempt += 1
                try await Task.sleep(for: .seconds(backoff))
            }
        }
    }

    // MARK: statement check

    /// Refuses statements that could write, before the file is opened.
    static func check(_ sql: String) throws {
        let words = keywords(in: sql)
        guard let first = words.first else {
            throw ToolError.invalidInput("'sql' has no statement.")
        }
        if ["ATTACH", "DETACH", "VACUUM"].contains(first) {
            throw refused("\(first) is not allowed")
        }
        if first == "PRAGMA" {
            let body = stripped(sql)
            if body.contains("=") { throw refused("a PRAGMA that sets a value is not allowed") }
            if body.contains("(") {
                let name = words.count > 1 ? words[1].lowercased() : ""
                guard readingPragmas.contains(name) else {
                    throw refused("a PRAGMA that sets a value is not allowed")
                }
            }
        }
    }

    private static func refused(_ reason: String) -> ToolError {
        ToolError(
            .refused, "refused: \(reason). sqlite_query runs one read-only statement.",
            fix: "Use one SELECT statement, or a PRAGMA that only reads.")
    }

    /// The SQL without comments and string literals, so a word inside them does not count.
    static func stripped(_ sql: String) -> String {
        var out = ""
        var index = sql.startIndex
        while index < sql.endIndex {
            let char = sql[index]
            let rest = sql[index...]
            if rest.hasPrefix("--") {
                index = sql[index...].firstIndex(of: "\n") ?? sql.endIndex
                out.append(" ")
            } else if rest.hasPrefix("/*") {
                let close = sql.range(of: "*/", range: sql.index(index, offsetBy: 2)..<sql.endIndex)
                index = close?.upperBound ?? sql.endIndex
                out.append(" ")
            } else if char == "'" || char == "\"" || char == "`" {
                var next = sql.index(after: index)
                while next < sql.endIndex, sql[next] != char { next = sql.index(after: next) }
                index = next < sql.endIndex ? sql.index(after: next) : sql.endIndex
                out.append(" x ")
            } else {
                out.append(char)
                index = sql.index(after: index)
            }
        }
        return out
    }

    /// Upper-case words of the statement, without comments and literals.
    static func keywords(in sql: String) -> [String] {
        stripped(sql).split { !($0.isLetter || $0.isNumber || $0 == "_") }.map { $0.uppercased() }
    }

    // MARK: running

    private static func name(of path: String) -> String { (path as NSString).lastPathComponent }

    private static func runOnce(path: String, sql: String, bindings: [SQLiteValue], limit: Int) throws
        -> SQLiteQueryResult
    {
        let name = name(of: path)
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(
            "file:\(encoded)?mode=ro", &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { if let handle { sqlite3_close_v2(handle) } }
        guard opened == SQLITE_OK, let handle else {
            let system = handle.map { sqlite3_system_errno($0) } ?? 0
            throw SQLiteReader.failure(code: opened, system: system, message: nil, name: name)
        }
        sqlite3_busy_timeout(handle, busyTimeout)

        func fail(_ code: Int32) -> Error {
            let primary = code & 0xFF
            if primary == SQLITE_BUSY || primary == SQLITE_LOCKED { return Busy() }
            return SQLiteReader.failure(
                code: code, system: sqlite3_system_errno(handle), message: String(cString: sqlite3_errmsg(handle)),
                name: name)
        }

        let pragma = sqlite3_exec(handle, "PRAGMA query_only = ON", nil, nil, nil)
        guard pragma == SQLITE_OK else { throw fail(pragma) }

        var statement: OpaquePointer?
        var tail: UnsafePointer<CChar>?
        let prepared = sql.withCString { text in
            let code = sqlite3_prepare_v2(handle, text, -1, &statement, &tail)
            if let tail {
                // Anything after the first statement other than spaces, semicolons and comments is a second one.
                let rest = String(cString: tail)
                if !keywords(in: rest).isEmpty { return Int32(-1) }
            }
            return code
        }
        defer { if let statement { sqlite3_finalize(statement) } }
        if prepared == -1 { throw refused("more than one statement is not allowed") }
        guard prepared == SQLITE_OK else { throw fail(prepared) }
        guard let statement else { throw ToolError.invalidInput("'sql' has no statement.") }
        guard sqlite3_stmt_readonly(statement) != 0 else {
            throw refused("the statement can change the database")
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .integer(let number): code = sqlite3_bind_int64(statement, index, number)
            case .real(let number): code = sqlite3_bind_double(statement, index, number)
            case .text(let text): code = sqlite3_bind_text(statement, index, text, -1, transient)
            case .null: code = sqlite3_bind_null(statement, index)
            }
            guard code == SQLITE_OK else {
                if code == SQLITE_RANGE {
                    throw ToolError.invalidInput(
                        "'params' has \(bindings.count) values, but the statement has "
                            + "\(sqlite3_bind_parameter_count(statement)) placeholders.")
                }
                throw fail(code)
            }
        }

        let count = sqlite3_column_count(statement)
        let columns = (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) }
        var rows: [[String]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw fail(step) }
            if rows.count == limit { return SQLiteQueryResult(columns: columns, rows: rows, limited: true) }
            rows.append((0..<count).map { cell(statement, $0) })
        }
        return SQLiteQueryResult(columns: columns, rows: rows, limited: false)
    }

    private static func cell(_ statement: OpaquePointer, _ column: Int32) -> String {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL: return "null"
        case SQLITE_INTEGER: return String(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return String(sqlite3_column_double(statement, column))
        case SQLITE_BLOB: return "<blob \(sqlite3_column_bytes(statement, column)) bytes>"
        default:
            guard let bytes = sqlite3_column_text(statement, column) else { return "" }
            let text = String(cString: bytes)
            return text.count > cellLimit ? String(text.prefix(cellLimit)) + "[truncated]" : text
        }
    }
}
#endif
