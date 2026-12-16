// CREATE_BACKUP for apps that keep their data in SQLite (GRDB, SQLite.swift, FMDB, Core Data's SQLite store…): a
// consistent copy of the app's database file, which support can open read-only in QosriStudio's DB Studio. Only with
// the user's consent in a help session (backup.create).
import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// `localData: SmSqliteBackup(path: dbURL.path)` and add "CREATE_BACKUP" to `capabilities` (and the DB_ commands for the
/// App database tab).
/// The copy is taken with SQLite's online backup API, so it is consistent even while the app writes. Up to 20 MB.
public final class SmSqliteBackup: SmLocalDataAdapter {
    private let path: String

    public init(path: String) { self.path = path }

    /// The App database tab for the same file (add "DB_SCHEMA", "DB_ROWS", "DB_SELECT", and "DB_WRITE", "DB_EXEC" for changes).
    public func database() -> SmDatabase? { SmSqliteDatabase(path: path) }

    public func backup() -> Data? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sm-backup-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        var src: OpaquePointer?, dst: OpaquePointer?
        guard sqlite3_open_v2(path, &src, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open_v2(tmp, &dst, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            sqlite3_close(src); sqlite3_close(dst)
            return nil
        }
        defer { sqlite3_close(src); sqlite3_close(dst) }
        guard let b = sqlite3_backup_init(dst, "main", src, "main") else { return nil }
        var rc: Int32
        repeat {
            rc = sqlite3_backup_step(b, 256)
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { sqlite3_sleep(50) }
        } while rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED
        sqlite3_backup_finish(b)
        guard rc == SQLITE_DONE, let data = FileManager.default.contents(atPath: tmp), data.count <= 20 * 1024 * 1024 else { return nil }
        return data
    }
}
