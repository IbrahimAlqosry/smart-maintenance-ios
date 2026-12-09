// The local SQLite store: the event queue, the command journal and recent logs. It works offline; nothing here waits
// for the network. Same tables and rules as the other SDKs.
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct SmStoreError: Error, CustomStringConvertible {
    public let description: String
}

/// Higher = kept longer and sent first.
func priorityOf(_ e: [String: Any?]) -> Int {
    let type = e["type"] as? String, sev = e["severity"] as? String
    if type == "crash" || sev == "fatal" || (e["businessImpact"] as? String) == "data_loss" { return 3 }
    if type == "business_error" || type == "error" || sev == "error" { return 2 }
    if sev == "warning" || type == "sync" { return 1 }
    return 0
}

public struct QueuedEvent {
    public let id: String
    public let json: String
    public let bytes: Int
}

public struct JournalEntry {
    public let id: String
    public let type: String
    /// running (written before it ran), done (result stored, not yet on the server), sent
    public let state: String
    public let status: String?
    public let code: String?
    public let result: String?
}

public final class SmStore {
    private var db: OpaquePointer?
    private let limitBytes: Int
    private let lock = NSRecursiveLock()
    private var seq: Int64 = 0

    /// `path` nil = in memory (tests).
    public init(path: String?, limitBytes: Int = 20 * 1024 * 1024) throws {
        self.limitBytes = limitBytes
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path ?? ":memory:", &db, flags, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(db)
            throw SmStoreError(description: msg)
        }
        try exec("PRAGMA journal_mode=WAL")
        try exec("CREATE TABLE IF NOT EXISTS queue (id TEXT PRIMARY KEY, priority INTEGER NOT NULL, bytes INTEGER NOT NULL, body TEXT NOT NULL, created INTEGER NOT NULL)")
        try exec("CREATE INDEX IF NOT EXISTS queue_order ON queue (priority DESC, created)")
        try exec("CREATE TABLE IF NOT EXISTS journal (id TEXT PRIMARY KEY, type TEXT NOT NULL, state TEXT NOT NULL, status TEXT, code TEXT, result TEXT, created INTEGER NOT NULL)")
        try exec("CREATE TABLE IF NOT EXISTS logs (n INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, level TEXT NOT NULL, message TEXT NOT NULL)")
        try exec("CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)")
    }

    deinit { close() }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        if db != nil { sqlite3_close(db); db = nil }
    }

    // MARK: SQL

    @discardableResult
    private func exec(_ sql: String, _ args: [Any?] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        let rc = sqlite3_step(st)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw SmStoreError(description: String(cString: sqlite3_errmsg(db))) }
        return Int(sqlite3_changes(db))
    }

    private func query(_ sql: String, _ args: [Any?] = []) throws -> [[String: Any?]] {
        lock.lock(); defer { lock.unlock() }
        let st = try prepare(sql, args)
        defer { sqlite3_finalize(st) }
        var rows: [[String: Any?]] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SmStoreError(description: String(cString: sqlite3_errmsg(db))) }
            var row: [String: Any?] = [:]
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_NULL: row[name] = .some(nil)
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(st, i)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(st, i)
                default: row[name] = String(cString: sqlite3_column_text(st, i))
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func prepare(_ sql: String, _ args: [Any?]) throws -> OpaquePointer? {
        guard db != nil else { throw SmStoreError(description: "The store is closed.") }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw SmStoreError(description: String(cString: sqlite3_errmsg(db))) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case nil: sqlite3_bind_null(st, n)
            case let v as Int: sqlite3_bind_int64(st, n, Int64(v))
            case let v as Int64: sqlite3_bind_int64(st, n, v)
            case let v as Double: sqlite3_bind_double(st, n, v)
            case let v as String: sqlite3_bind_text(st, n, v, -1, SQLITE_TRANSIENT)
            default: sqlite3_bind_text(st, n, "\(a!)", -1, SQLITE_TRANSIENT)
            }
        }
        return st
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        do {
            let r = try body()
            try exec("COMMIT")
            return r
        } catch {
            _ = try? exec("ROLLBACK")
            throw error
        }
    }

    private static func num(_ v: Any??) -> Int64 {
        switch v {
        case let .some(.some(i as Int64)): return i
        case let .some(.some(d as Double)): return Int64(d)
        case let .some(.some(s as String)): return Int64(s) ?? 0
        default: return 0
        }
    }

    private static func str(_ v: Any??) -> String? {
        if case let .some(.some(s as String)) = v { return s }
        return nil
    }

    private func stamp() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        seq = max(seq + 1, Int64(Date().timeIntervalSince1970 * 1_000_000))
        return seq
    }

    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: queue

    /// Adds an event; over the limit, the least important (then oldest) go first. Returns how many were dropped.
    @discardableResult
    public func enqueue(_ event: [String: Any?]) throws -> Int { try enqueueAll([event]) }

    /// The queue's size as far as we know: never below the real size (removals only lower it); nil = not known yet.
    private var knownBytes: Int64?

    /// Adds events in one write (one commit to the disk for a burst of errors, not one each).
    @discardableResult
    public func enqueueAll(_ events: [[String: Any?]]) throws -> Int {
        if events.isEmpty { return 0 }
        let rows: [[Any?]] = events.map { e in
            let body = JSON(e).stringify()
            return [e["eventId"] as? String, priorityOf(e), body.utf8.count, body, stamp()]
        }
        return try transaction {
            for r in rows { _ = try exec("INSERT OR IGNORE INTO queue (id, priority, bytes, body, created) VALUES (?, ?, ?, ?, ?)", r) }
            let added = rows.reduce(Int64(0)) { $0 + Int64($1[2] as! Int) }
            if let known = knownBytes, known + added <= Int64(limitBytes) {
                knownBytes = known + added
                return 0
            }
            var total = SmStore.num(try query("SELECT COALESCE(SUM(bytes), 0) AS b FROM queue").first?["b"])
            var dropped = 0
            while total > Int64(limitBytes) {
                guard let victim = try query("SELECT id, bytes FROM queue ORDER BY priority ASC, created ASC LIMIT 1").first else { break }
                try exec("DELETE FROM queue WHERE id = ?", [SmStore.str(victim["id"])])
                total -= SmStore.num(victim["bytes"])
                dropped += 1
            }
            if dropped > 0 { try set("dropped", String(Int(try get("dropped") ?? "0")! + dropped)) }
            knownBytes = total
            return dropped
        }
    }

    /// The next batch: most important first, within the server's limits.
    public func batch(maxEvents: Int = 100, maxBytes: Int = 256 * 1024) throws -> [QueuedEvent] {
        var out: [QueuedEvent] = []
        var size = 16
        for r in try query("SELECT id, bytes, body FROM queue ORDER BY priority DESC, created ASC LIMIT ?", [maxEvents]) {
            let b = Int(SmStore.num(r["bytes"]))
            if !out.isEmpty && size + b + 1 > maxBytes { break }
            out.append(QueuedEvent(id: SmStore.str(r["id"]) ?? "", json: SmStore.str(r["body"]) ?? "{}", bytes: b))
            size += b + 1
        }
        return out
    }

    /// Only after the server answered accepted, duplicate or a final rejection.
    public func remove(_ ids: [String]) throws {
        if ids.isEmpty { return }
        try exec("DELETE FROM queue WHERE id IN (\(ids.map { _ in "?" }.joined(separator: ",")))", ids)
    }

    public func queueSize() throws -> (count: Int, bytes: Int) {
        let r = try query("SELECT COUNT(*) AS n, COALESCE(SUM(bytes), 0) AS b FROM queue").first
        return (Int(SmStore.num(r?["n"])), Int(SmStore.num(r?["b"])))
    }

    public func droppedCount() throws -> Int { Int(try get("dropped") ?? "0") ?? 0 }

    // MARK: command journal

    public func journal(_ id: String) throws -> JournalEntry? {
        try query("SELECT * FROM journal WHERE id = ?", [id]).first.map(entry)
    }

    /// Written BEFORE running: if the app dies while running, the command is reported as unknown, never run twice.
    public func journalStart(_ id: String, type: String) throws -> Bool {
        try exec("INSERT OR IGNORE INTO journal (id, type, state, created) VALUES (?, ?, 'running', ?)", [id, type, SmStore.nowMs()]) > 0
    }

    public func journalDone(_ id: String, status: String, code: String?, result: String?) throws {
        try exec("UPDATE journal SET state = 'done', status = ?, code = ?, result = ? WHERE id = ?", [status, code, result, id])
    }

    public func journalSent(_ id: String) throws { try exec("UPDATE journal SET state = 'sent' WHERE id = ?", [id]) }

    /// Results that never reached the server (sent again, never run again).
    public func unsent() throws -> [JournalEntry] { try query("SELECT * FROM journal WHERE state <> 'sent' ORDER BY created").map(entry) }

    /// Old journal entries are no longer needed after 30 days; the log keeps its last 1000 lines.
    public func prune() throws {
        try exec("DELETE FROM journal WHERE state = 'sent' AND created < ?", [SmStore.nowMs() - 30 * 86_400_000])
        try exec("DELETE FROM logs WHERE n <= (SELECT MAX(n) FROM logs) - 1000")
    }

    private func entry(_ r: [String: Any?]) -> JournalEntry {
        JournalEntry(id: SmStore.str(r["id"]) ?? "", type: SmStore.str(r["type"]) ?? "", state: SmStore.str(r["state"]) ?? "",
                     status: SmStore.str(r["status"]), code: SmStore.str(r["code"]), result: SmStore.str(r["result"]))
    }

    // MARK: logs and settings

    public func log(_ level: String, _ message: String) throws {
        try exec("INSERT INTO logs (at, level, message) VALUES (?, ?, ?)", [SmStore.nowMs(), level, String(message.prefix(2000))])
    }

    public func logs(limit: Int = 200, level: String? = nil) throws -> [[String: Any]] {
        let rows = level == nil
            ? try query("SELECT at, level, message FROM logs ORDER BY n DESC LIMIT ?", [limit])
            : try query("SELECT at, level, message FROM logs WHERE level = ? ORDER BY n DESC LIMIT ?", [level, limit])
        return rows.reversed().map {
            ["at": isoString(Date(timeIntervalSince1970: Double(SmStore.num($0["at"])) / 1000)),
             "level": SmStore.str($0["level"]) ?? "", "message": SmStore.str($0["message"]) ?? ""]
        }
    }

    public func get(_ k: String) throws -> String? { SmStore.str(try query("SELECT v FROM kv WHERE k = ?", [k]).first?["v"]) }

    public func set(_ k: String, _ v: String) throws { try exec("INSERT OR REPLACE INTO kv (k, v) VALUES (?, ?)", [k, v]) }
}
