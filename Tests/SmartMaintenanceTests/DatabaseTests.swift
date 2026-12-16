import XCTest
@testable import SmartMaintenance
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

final class DatabaseTests: XCTestCase {
    private var file = ""

    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("sm-db-\(UUID().uuidString).db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE invoices (id INTEGER PRIMARY KEY, ref TEXT NOT NULL, total REAL, paid INTEGER DEFAULT 0);
        INSERT INTO invoices (ref, total) VALUES ('INV-1', 10.5), ('INV-2', 20), ('INV-3', 30), ('INV-4', 40);
        CREATE TABLE notes (body TEXT);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: file) }

    func testSchemaRowsAndReadOnlyQueries() throws {
        let db = SmSqliteDatabase(path: file)
        let tables = try XCTUnwrap(db.schema()["tables"] as? [[String: Any]])
        XCTAssertEqual(tables.map { $0["name"] as? String }, ["invoices", "notes"])
        XCTAssertEqual(tables[0]["rows"] as? Int64, 4)
        XCTAssertEqual((tables[0]["columns"] as? [[String: Any]])?.count, 4)

        let page = try db.rows("invoices", offset: 0, limit: 2, search: "INV-3", orderBy: nil, desc: false)
        XCTAssertEqual(page["total"] as? Int64, 1)
        let first = try XCTUnwrap((page["rows"] as? [Any?])?.first as? [Any?])
        XCTAssertEqual(first[0] as? Int64, 3) // the rowid comes first
        XCTAssertEqual(first[2] as? String, "INV-3")

        let q = try db.select("SELECT ref FROM invoices ORDER BY id;", limit: 2)
        XCTAssertEqual(q["total"] as? Int, 4)
        XCTAssertEqual(q["truncated"] as? Bool, true)

        XCTAssertThrowsError(try db.select("DELETE FROM invoices", limit: 10)) { XCTAssertEqual(($0 as? SmDatabaseError)?.code, "READ_ONLY") }
        XCTAssertThrowsError(try db.rows("nope", offset: 0, limit: 10, search: nil, orderBy: nil, desc: false)) {
            XCTAssertEqual(($0 as? SmDatabaseError)?.code, "NO_SUCH_TABLE")
        }
    }

    func testOneRowChangesWithBeforeAndAfter() throws {
        let db = SmSqliteDatabase(path: file)
        let up = try db.write("update", table: "invoices", rowid: 1, values: ["total": 99.0, "paid": true])
        XCTAssertEqual((up["before"] as? [String: Any])?["total"] as? Double, 10.5)
        XCTAssertEqual((up["after"] as? [String: Any])?["paid"] as? Int64, 1)

        let ins = try db.write("insert", table: "invoices", rowid: nil, values: ["ref": "INV-5", "total": NSNull()])
        XCTAssertEqual(ins["rowid"] as? Int64, 5)
        XCTAssertTrue((ins["after"] as? [String: Any])?["total"] is NSNull)

        let del = try db.write("delete", table: "invoices", rowid: 2, values: nil)
        XCTAssertEqual((del["before"] as? [String: Any])?["ref"] as? String, "INV-2")

        XCTAssertThrowsError(try db.write("update", table: "invoices", rowid: 1, values: ["nope": 1])) {
            XCTAssertEqual(($0 as? SmDatabaseError)?.code, "NO_SUCH_COLUMN")
        }
        XCTAssertThrowsError(try db.write("delete", table: "invoices", rowid: 77, values: nil)) {
            XCTAssertEqual(($0 as? SmDatabaseError)?.code, "NO_SUCH_ROW")
        }
        // A failed change leaves nothing behind
        XCTAssertThrowsError(try db.write("insert", table: "invoices", rowid: nil, values: ["total": 1]))
        XCTAssertEqual(try db.select("SELECT count(*) FROM invoices", limit: 1)["rows"].flatMap { ($0 as? [Any?])?.first as? [Any?] }?.first as? Int64, 4)
    }

    func testManyRowsAnySqlAndEmptyingATable() throws {
        let db = SmSqliteDatabase(path: file)
        XCTAssertTrue(db.canAdmin)
        let upd = try db.writeMany("updateMany", table: "invoices", rowids: [1, 2], values: ["paid": 1])
        XCTAssertEqual(upd["changed"] as? Int64, 2)
        XCTAssertEqual((upd["rows"] as? [Any?])?.count, 2)
        let del = try db.writeMany("deleteMany", table: "invoices", rowids: [3, 4, 99], values: nil)
        XCTAssertEqual(del["changed"] as? Int64, 2)
        XCTAssertThrowsError(try db.writeMany("deleteMany", table: "invoices", rowids: [], values: nil))

        let made = try db.exec("CREATE TABLE tags (name TEXT);", limit: 10)
        XCTAssertEqual(made["changed"] as? Int64, 0)
        _ = try db.exec("INSERT INTO tags VALUES ('a'), ('b'), ('c')", limit: 10)
        let ret = try db.exec("UPDATE tags SET name = upper(name) RETURNING name", limit: 10)
        XCTAssertEqual(ret["total"] as? Int, 3)
        XCTAssertThrowsError(try db.exec("SELECT * FROM missing", limit: 10)) { XCTAssertEqual(($0 as? SmDatabaseError)?.code, "DB_ERROR") }

        let empty = try db.writeMany("truncate", table: "tags", rowids: nil, values: nil)
        XCTAssertEqual(empty["changed"] as? Int64, 3)
        let names = try XCTUnwrap(db.schema()["tables"] as? [[String: Any]]).map { $0["name"] as? String }
        XCTAssertEqual(names, ["invoices", "notes", "tags"])
    }

    func testABigAnswerStaysUnderTheLimitAndKeepsItsShape() throws {
        let db = SmSqliteDatabase(path: file)
        _ = try db.exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) INSERT INTO notes SELECT printf('%0500d', i) FROM n", limit: 1)
        let page = try db.select("SELECT body FROM notes", limit: 500)
        XCTAssertEqual(page["truncated"] as? Bool, true)
        XCTAssertLessThanOrEqual(JSON(page).stringify().utf8.count, 60000)
        // Many tables and full column lists come through as they are (no 3-level, 20-item trimming)
        let json = JSON(try db.schema()).stringify()
        XCTAssertTrue(json.contains("\"notNull\""))
    }
}
