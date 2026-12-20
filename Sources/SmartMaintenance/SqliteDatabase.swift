// The App database tab in QosriStudio Care for an SQLite file: support sees the tables and rows, runs queries, and
// (only when the user ticked "Change data in this app for me", after a backup in the same session) changes rows,
// runs any SQL or changes tables. Each change comes back with what it did, and is in the team's audit log.
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// `localData: SmSqliteBackup(path:)` gives one from `database()`, or return `SmSqliteDatabase(path:)` from your own
/// adapter. Add "DB_SCHEMA", "DB_ROWS", "DB_SELECT" (and "DB_WRITE", "DB_EXEC" to allow changes) to `capabilities`.
/// Reads use a read-only connection of their own; a change uses its own connection in a transaction, checked against
/// the table's real columns.
open class SmSqliteDatabase: SmDatabase, SmDatabaseFilters {
    private let path: () -> String

    public init(path: String) { self.path = { path } }
    public init(path: @escaping () -> String) { self.path = path }

    public var canAdmin: Bool { true }

    // MARK: connection

    private final class Conn {
        let db: OpaquePointer
        init(_ db: OpaquePointer) { self.db = db }
        deinit { sqlite3_close_v2(db) }

        var message: String { String(cString: sqlite3_errmsg(db)) }

        func prepare(_ sql: String) throws -> OpaquePointer {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else {
                sqlite3_finalize(st)
                throw SmDatabaseError("DB_ERROR", message: message)
            }
            return s
        }

        /// Runs a statement with its arguments; `each` sees every row.
        func run(_ sql: String, _ args: [Any?] = [], each: ((OpaquePointer) throws -> Void)? = nil) throws {
            let st = try prepare(sql)
            defer { sqlite3_finalize(st) }
            for (i, a) in args.enumerated() { try bind(st, Int32(i + 1), a) }
            while true {
                let rc = sqlite3_step(st)
                if rc == SQLITE_ROW { try each?(st); continue }
                if rc == SQLITE_DONE { return }
                throw SmDatabaseError("DB_ERROR", message: message)
            }
        }

        func bind(_ st: OpaquePointer, _ i: Int32, _ v: Any?) throws {
            let rc: Int32
            // Checked by exact type first: on Apple platforms 1 as Any can be cast to Bool (and true to Int)
            if let a = v, type(of: a) == Bool.self, let b = a as? Bool {
                if sqlite3_bind_int64(st, i, b ? 1 : 0) != SQLITE_OK { throw SmDatabaseError("DB_ERROR", message: message) }
                return
            }
            switch v {
            case nil, is NSNull: rc = sqlite3_bind_null(st, i)
            case let n as Int: rc = sqlite3_bind_int64(st, i, Int64(n))
            case let n as Int64: rc = sqlite3_bind_int64(st, i, n)
            case let d as Double: rc = sqlite3_bind_double(st, i, d)
            default: rc = sqlite3_bind_text(st, i, "\(v!)", -1, SQLITE_TRANSIENT)
            }
            if rc != SQLITE_OK { throw SmDatabaseError("DB_ERROR", message: message) }
        }

        func long(_ sql: String, _ args: [Any?] = []) throws -> Int64 {
            var out: Int64 = 0
            try run(sql, args) { out = sqlite3_column_int64($0, 0) }
            return out
        }
    }

    private func open(readOnly: Bool) throws -> Conn {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE
        guard sqlite3_open_v2(path(), &db, flags, nil) == SQLITE_OK, let d = db else {
            let m = db.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open"
            sqlite3_close_v2(db)
            throw SmDatabaseError("DB_ERROR", message: m)
        }
        // While the app itself is writing, wait for it (up to 3 s) instead of failing at once
        sqlite3_busy_timeout(d, 3000)
        return Conn(d)
    }

    /// A change: its own connection, all or nothing.
    private func change<T>(_ body: (Conn) throws -> T) throws -> T {
        let c = try open(readOnly: false)
        try c.run("BEGIN IMMEDIATE")
        do {
            let out = try body(c)
            try c.run("COMMIT")
            return out
        } catch {
            try? c.run("ROLLBACK")
            throw error
        }
    }

    // MARK: helpers

    private static let ident = try! NSRegularExpression(pattern: "^[A-Za-z_][A-Za-z0-9_]{0,63}$")
    private static func q(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    private static func matches(_ re: String, _ s: String) -> Bool { s.range(of: re, options: [.regularExpression, .caseInsensitive]) != nil }

    /// Values as JSON can carry them: long text is cut, blobs are described, never sent.
    static func cell(_ st: OpaquePointer, _ i: Int32) -> Any? {
        switch sqlite3_column_type(st, i) {
        case SQLITE_NULL: return nil
        case SQLITE_INTEGER: return sqlite3_column_int64(st, i)
        case SQLITE_FLOAT: return sqlite3_column_double(st, i)
        case SQLITE_BLOB: return "[blob \(sqlite3_column_bytes(st, i)) bytes]"
        default:
            let s = sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
            return s.count > 1000 ? String(s.prefix(1000)) + "…" : s
        }
    }

    private static func names(_ st: OpaquePointer) -> [String] {
        (0..<sqlite3_column_count(st)).map { String(cString: sqlite3_column_name(st, $0)) }
    }

    /// Keeps a result under the server's limit (64 KB) by dropping rows from the end.
    static func fit(_ out: [String: Any?], max: Int = 60000) -> [String: Any] {
        var o = out
        guard var rows = o["rows"] as? [Any?] else { return o.compactMapValues { $0 } }
        while !rows.isEmpty && JSON(o).stringify().utf8.count > max {
            rows.removeSubrange((rows.count * 3 / 4)..<rows.count)
            o["rows"] = rows
            o["truncated"] = true
        }
        return o.mapValues { $0 ?? NSNull() }
    }

    private func tables(_ c: Conn) throws -> [String] {
        var out: [String] = []
        try c.run("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") { st in
            out.append(String(cString: sqlite3_column_text(st, 0)))
        }
        return out
    }

    private func columns(_ c: Conn, _ table: String) throws -> [[String: Any]] {
        var out: [[String: Any]] = []
        try c.run("PRAGMA table_info(\(Self.q(table)))") { st in
            out.append([
                "name": String(cString: sqlite3_column_text(st, 1)),
                "type": sqlite3_column_text(st, 2).map { String(cString: $0) } ?? "",
                "pk": sqlite3_column_int(st, 5) > 0,
                "notNull": sqlite3_column_int(st, 3) == 1,
            ])
        }
        return out
    }

    private func table(_ c: Conn, _ name: String) throws -> String {
        let ok = Self.ident.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        guard ok, try tables(c).contains(name) else { throw SmDatabaseError("NO_SUCH_TABLE") }
        return name
    }

    private func checkColumns(_ c: Conn, _ t: String, _ v: [String: Any]) throws {
        let cols = Set(try columns(c, t).compactMap { $0["name"] as? String })
        for k in v.keys where !cols.contains(k) { throw SmDatabaseError("NO_SUCH_COLUMN") }
    }

    private func row(_ c: Conn, _ t: String, _ id: Int64) throws -> [String: Any]? {
        var out: [String: Any]?
        try c.run("SELECT * FROM \(Self.q(t)) WHERE rowid = ?", [id]) { st in
            var r: [String: Any] = [:]
            for (i, n) in Self.names(st).enumerated() { r[n] = Self.cell(st, Int32(i)) ?? NSNull() }
            out = r
        }
        return out
    }

    /// Rows of a query, up to `max`, and how many there were.
    private func query(_ c: Conn, _ sql: String, max: Int) throws -> [String: Any] {
        let st = try c.prepare(sql)
        defer { sqlite3_finalize(st) }
        let cols = Self.names(st)
        var list: [Any?] = []
        var total = 0
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SmDatabaseError("DB_ERROR", message: c.message) }
            if total < max { list.append(cols.indices.map { Self.cell(st, Int32($0)) }) }
            total += 1
        }
        return Self.fit(["columns": cols, "rows": list, "total": total, "truncated": total > max])
    }

    // MARK: SmDatabase

    public func schema() throws -> [String: Any] {
        let c = try open(readOnly: true)
        var out: [[String: Any]] = []
        for t in try tables(c) {
            var sql = ""
            try c.run("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [t]) { st in
                sql = sqlite3_column_text(st, 0).map { String(cString: $0) } ?? ""
            }
            out.append(["name": t, "columns": try columns(c, t), "rows": try c.long("SELECT count(*) FROM \(Self.q(t))"),
                        "rowid": !sql.uppercased().contains("WITHOUT ROWID")])
        }
        return ["tables": out]
    }

    public func rows(_ table: String, offset: Int, limit: Int, search: String?, orderBy: String?, desc: Bool) throws -> [String: Any] {
        try rows(table, offset: offset, limit: limit, search: search, orderBy: orderBy, desc: desc, filters: [:])
    }

    public func rows(_ table: String, offset: Int, limit: Int, search: String?, orderBy: String?, desc: Bool, filters: [String: String]) throws -> [String: Any] {
        let c = try open(readOnly: true)
        let t = try self.table(c, table)
        let cols = try columns(c, t).compactMap { $0["name"] as? String }
        var parts: [String] = []
        var args: [Any?] = []
        if let s = search, !s.isEmpty {
            parts.append("(" + cols.map { "CAST(\(Self.q($0)) AS TEXT) LIKE ?" }.joined(separator: " OR ") + ")")
            args += Array(repeating: "%\(s)%", count: cols.count)
        }
        for (k, v) in filters.sorted(by: { $0.key < $1.key }) where !v.isEmpty && cols.contains(k) {
            parts.append("CAST(\(Self.q(k)) AS TEXT) LIKE ?")
            args.append("%\(v)%")
        }
        let whereSql = parts.isEmpty ? "" : " WHERE " + parts.joined(separator: " AND ")
        let order = orderBy.flatMap { cols.contains($0) ? " ORDER BY \(Self.q($0))\(desc ? " DESC" : "")" : nil } ?? " ORDER BY rowid"
        let total = try c.long("SELECT count(*) FROM \(Self.q(t))\(whereSql)", args)
        let from = Swift.max(0, offset)
        var list: [Any?] = []
        try c.run("SELECT rowid AS __rowid, * FROM \(Self.q(t))\(whereSql)\(order) LIMIT \(Swift.min(100, Swift.max(1, limit))) OFFSET \(from)", args) { st in
            list.append([sqlite3_column_int64(st, 0)] + cols.indices.map { Self.cell(st, Int32($0 + 1)) })
        }
        return Self.fit(["table": t, "columns": cols, "rows": list, "total": total, "offset": from])
    }

    public func select(_ sql: String, limit: Int) throws -> [String: Any] {
        let s = sql.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ";\\s*$", with: "", options: .regularExpression)
        guard Self.matches("^(select|with)\\b", s), !s.contains(";") else { throw SmDatabaseError("READ_ONLY") }
        return try query(try open(readOnly: true), s, max: Swift.min(500, Swift.max(1, limit)))
    }

    public func write(_ op: String, table: String, rowid: Int64?, values: [String: Any]?) throws -> [String: Any] {
        try change { c in
            let t = try self.table(c, table)
            let v = values ?? [:]
            try checkColumns(c, t, v)
            let keys = Array(v.keys)
            let args: [Any?] = keys.map { v[$0] }
            switch op {
            case "update":
                guard let id = rowid, let before = try row(c, t, id) else { throw SmDatabaseError("NO_SUCH_ROW") }
                try c.run("UPDATE \(Self.q(t)) SET \(keys.map { "\(Self.q($0)) = ?" }.joined(separator: ", ")) WHERE rowid = ?", args + [id])
                return ["op": op, "table": t, "rowid": id, "before": before, "after": try row(c, t, id) ?? NSNull()]
            case "insert":
                if keys.isEmpty { try c.run("INSERT INTO \(Self.q(t)) DEFAULT VALUES") }
                else { try c.run("INSERT INTO \(Self.q(t)) (\(keys.map(Self.q).joined(separator: ", "))) VALUES (\(keys.map { _ in "?" }.joined(separator: ", ")))", args) }
                let id = sqlite3_last_insert_rowid(c.db)
                return ["op": op, "table": t, "rowid": id, "before": NSNull(), "after": try row(c, t, id) ?? NSNull()]
            case "delete":
                guard let id = rowid, let before = try row(c, t, id) else { throw SmDatabaseError("NO_SUCH_ROW") }
                try c.run("DELETE FROM \(Self.q(t)) WHERE rowid = ?", [id])
                return ["op": op, "table": t, "rowid": id, "before": before, "after": NSNull()]
            default:
                throw SmDatabaseError("BAD_OP")
            }
        }
    }

    public func writeMany(_ op: String, table: String, rowids: [Int64]?, values: [String: Any]?) throws -> [String: Any] {
        try change { c in
            let t = try self.table(c, table)
            let v = values ?? [:]
            try checkColumns(c, t, v)
            if op == "truncate" {
                try c.run("DELETE FROM \(Self.q(t))")
                return ["op": op, "table": t, "changed": Int64(sqlite3_changes(c.db))]
            }
            let ids = Array((rowids ?? []).prefix(500))
            guard !ids.isEmpty else { throw SmDatabaseError("NO_SUCH_ROW") }
            let inList = ids.map { _ in "?" }.joined(separator: ", ")
            var before: [Any?] = []
            try c.run("SELECT rowid AS __rowid, * FROM \(Self.q(t)) WHERE rowid IN (\(inList))", ids) { st in
                var r: [String: Any] = [:]
                for (i, n) in Self.names(st).enumerated() { r[n] = Self.cell(st, Int32(i)) ?? NSNull() }
                before.append(r)
            }
            switch op {
            case "deleteMany":
                try c.run("DELETE FROM \(Self.q(t)) WHERE rowid IN (\(inList))", ids)
            case "updateMany":
                guard !v.isEmpty else { throw SmDatabaseError("BAD_OP") }
                let keys = Array(v.keys)
                try c.run("UPDATE \(Self.q(t)) SET \(keys.map { "\(Self.q($0)) = ?" }.joined(separator: ", ")) WHERE rowid IN (\(inList))", keys.map { v[$0] } + ids)
            default:
                throw SmDatabaseError("BAD_OP")
            }
            return Self.fit(["op": op, "table": t, "changed": Int64(sqlite3_changes(c.db)), "rows": before], max: 50000)
        }
    }

    public func exec(_ sql: String, limit: Int) throws -> [String: Any] {
        let s = sql.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ";\\s*$", with: "", options: .regularExpression)
        guard !s.isEmpty else { throw SmDatabaseError("BAD_SQL") }
        return try change { c in
            // A statement that returns rows (SELECT, PRAGMA, … RETURNING) gives them back; anything else says how many rows changed
            if Self.matches("^(select|with|pragma|explain)\\b", s) || Self.matches("\\breturning\\b", s) {
                return try query(c, s, max: Swift.min(500, Swift.max(1, limit)))
            }
            try c.run(s)
            return ["columns": [String](), "rows": [Any](), "total": 0, "changed": Int64(sqlite3_changes(c.db))]
        }
    }
}
