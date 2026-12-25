import Foundation
import SQLite3

/// Persists access and function logs to SQLite with row-count based rotation.
/// Writes are batched on a background queue so request handling never waits on disk.
nonisolated final class PersistentLog: @unchecked Sendable {
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "pocketlab.persistentlog", qos: .utility)
    private var pendingAccess: [AccessLogEntry] = []
    private var pendingLines: [FunctionLogLine] = []
    private var flushScheduled = false
    let maxRows: Int

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, maxRows: Int = 50_000) {
        self.maxRows = maxRows
        queue.sync {
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
                db = nil
                return
            }
            exec("PRAGMA journal_mode=WAL;")
            exec("""
            CREATE TABLE IF NOT EXISTS access (
              ts REAL NOT NULL, port INTEGER, remote TEXT, method TEXT, host TEXT, path TEXT,
              status INTEGER, bytes INTEGER, ms REAL);
            CREATE TABLE IF NOT EXISTS function_log (
              ts REAL NOT NULL, project TEXT, level TEXT, message TEXT);
            CREATE INDEX IF NOT EXISTS function_log_project ON function_log(project, ts);
            """)
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    func record(_ entry: AccessLogEntry) {
        queue.async { [self] in
            pendingAccess.append(entry)
            scheduleFlush()
        }
    }

    func record(_ line: FunctionLogLine) {
        queue.async { [self] in
            pendingLines.append(line)
            scheduleFlush()
        }
    }

    /// Most recent access entries, newest last.
    func access(limit: Int) -> [AccessLogEntry] {
        queue.sync {
            flush()
            var rows: [AccessLogEntry] = []
            query("SELECT ts, port, remote, method, host, path, status, bytes, ms FROM access ORDER BY rowid DESC LIMIT ?",
                  bind: [.int(limit)]) { stmt in
                rows.append(AccessLogEntry(
                    date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                    port: UInt16(clamping: sqlite3_column_int(stmt, 1)),
                    remote: Self.text(stmt, 2), method: Self.text(stmt, 3), host: Self.text(stmt, 4), path: Self.text(stmt, 5),
                    status: Int(sqlite3_column_int(stmt, 6)), bytes: UInt64(max(0, sqlite3_column_int64(stmt, 7))),
                    durationMs: sqlite3_column_double(stmt, 8)))
            }
            return rows.reversed()
        }
    }

    /// Exports everything as newline-delimited JSON.
    func exportNDJSON() -> Data {
        queue.sync {
            flush()
            var output = Data()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            query("SELECT ts, port, remote, method, host, path, status, bytes, ms FROM access ORDER BY rowid", bind: []) { stmt in
                let entry = AccessLogEntry(
                    date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                    port: UInt16(clamping: sqlite3_column_int(stmt, 1)),
                    remote: Self.text(stmt, 2), method: Self.text(stmt, 3), host: Self.text(stmt, 4), path: Self.text(stmt, 5),
                    status: Int(sqlite3_column_int(stmt, 6)), bytes: UInt64(max(0, sqlite3_column_int64(stmt, 7))),
                    durationMs: sqlite3_column_double(stmt, 8))
                if let json = try? encoder.encode(entry) { output.append(json); output.append(0x0A) }
            }
            query("SELECT ts, project, level, message FROM function_log ORDER BY rowid", bind: []) { stmt in
                let line = FunctionLogLine(id: 0, date: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                                           project: Self.text(stmt, 1), level: Self.text(stmt, 2), message: Self.text(stmt, 3))
                if let json = try? encoder.encode(line) { output.append(json); output.append(0x0A) }
            }
            return output
        }
    }

    func clear() {
        queue.async { [self] in
            pendingAccess.removeAll()
            pendingLines.removeAll()
            exec("DELETE FROM access; DELETE FROM function_log;")
        }
    }

    // MARK: - Private (on queue)

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + 2) { [self] in
            flushScheduled = false
            flush()
        }
    }

    private func flush() {
        guard db != nil, !(pendingAccess.isEmpty && pendingLines.isEmpty) else { return }
        exec("BEGIN;")
        for e in pendingAccess {
            run("INSERT INTO access VALUES (?,?,?,?,?,?,?,?,?)", bind: [
                .double(e.date.timeIntervalSince1970), .int(Int(e.port)), .text(e.remote), .text(e.method), .text(e.host),
                .text(e.path), .int(e.status), .int(Int(clamping: e.bytes)), .double(e.durationMs),
            ])
        }
        for l in pendingLines {
            run("INSERT INTO function_log VALUES (?,?,?,?)", bind: [
                .double(l.date.timeIntervalSince1970), .text(l.project), .text(l.level), .text(l.message),
            ])
        }
        pendingAccess.removeAll()
        pendingLines.removeAll()
        run("DELETE FROM access WHERE rowid <= (SELECT MAX(rowid) FROM access) - ?", bind: [.int(maxRows)])
        run("DELETE FROM function_log WHERE rowid <= (SELECT MAX(rowid) FROM function_log) - ?", bind: [.int(maxRows)])
        exec("COMMIT;")
    }

    private enum Value {
        case int(Int)
        case double(Double)
        case text(String)
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func run(_ sql: String, bind values: [Value]) {
        query(sql, bind: values) { _ in }
    }

    private func query(_ sql: String, bind values: [Value], row: (OpaquePointer) -> Void) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            let i = Int32(index + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(stmt, i, Int64(v))
            case .double(let v): sqlite3_bind_double(stmt, i, v)
            case .text(let v): sqlite3_bind_text(stmt, i, v, -1, Self.transient)
            }
        }
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }

    private static func text(_ stmt: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
    }
}
