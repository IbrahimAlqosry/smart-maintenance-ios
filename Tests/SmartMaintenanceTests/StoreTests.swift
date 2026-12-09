import XCTest
@testable import SmartMaintenance

final class StoreTests: XCTestCase {
    private func ev(_ id: String, _ type: String, _ pad: Int = 0) -> [String: Any?] {
        ["eventId": id, "type": type, "message": String(repeating: "x", count: pad)]
    }

    func testMostImportantFirstThenOldest() throws {
        let s = try SmStore(path: nil)
        try s.enqueue(ev("a", "info"))
        try s.enqueue(ev("b", "error"))
        try s.enqueue(ev("c", "crash"))
        try s.enqueue(ev("d", "error"))
        XCTAssertEqual(try s.batch().map(\.id), ["c", "b", "d", "a"])
        XCTAssertEqual(try s.batch(maxEvents: 2).map(\.id), ["c", "b"])
        try s.remove(["c", "b"])
        XCTAssertEqual(try s.queueSize().count, 2)
    }

    func testAFullQueueDropsTheLeastImportantFirst() throws {
        let s = try SmStore(path: nil, limitBytes: 1200)
        try s.enqueue(ev("crash1", "crash", 300))
        try s.enqueue(ev("info1", "info", 300))
        try s.enqueue(ev("err1", "error", 300))
        XCTAssertEqual(try s.droppedCount(), 0)
        try s.enqueue(ev("err2", "error", 300))
        XCTAssertEqual(try s.batch().map(\.id), ["crash1", "err1", "err2"])
        XCTAssertEqual(try s.droppedCount(), 1)
    }

    func testABurstIsSavedInOneWriteAndTheLimitHolds() throws {
        let s = try SmStore(path: nil, limitBytes: 1200)
        XCTAssertEqual(try s.enqueueAll([ev("crash1", "crash", 300), ev("info1", "info", 300), ev("err1", "error", 300)]), 0)
        XCTAssertEqual(try s.enqueueAll([ev("err2", "error", 300)]), 1)
        XCTAssertEqual(try s.batch().map(\.id), ["crash1", "err1", "err2"])
        try s.remove(["err2"])
        XCTAssertEqual(try s.enqueue(ev("err3", "error", 300)), 0) // room again after sending: nothing more dropped
        XCTAssertEqual(try s.droppedCount(), 1)
        let many = try SmStore(path: nil)
        try many.enqueueAll((1...500).map { ev("e\($0)", "error", 100) })
        XCTAssertEqual(try many.queueSize().count, 500)
    }

    func testTheJournalNeverRunsTwice() throws {
        let s = try SmStore(path: nil)
        XCTAssertNil(try s.journal("c1"))
        XCTAssertTrue(try s.journalStart("c1", type: "GET_LOGS"))
        XCTAssertFalse(try s.journalStart("c1", type: "GET_LOGS"))
        XCTAssertEqual(try s.journal("c1")?.state, "running")
        try s.journalDone("c1", status: "succeeded", code: nil, result: "{\"ok\":1}")
        XCTAssertEqual(try s.unsent().map(\.id), ["c1"])
        try s.journalSent("c1")
        XCTAssertTrue(try s.unsent().isEmpty)
    }

    func testLogs() throws {
        let s = try SmStore(path: nil)
        try s.log("info", "one")
        try s.log("error", "two")
        try s.log("info", "three")
        XCTAssertEqual(try s.logs().map { $0["message"] as? String }, ["one", "two", "three"])
        XCTAssertEqual(try s.logs(level: "error").map { $0["message"] as? String }, ["two"])
        XCTAssertEqual(try s.logs(limit: 1).map { $0["message"] as? String }, ["three"])
    }

    func testSqliteBackupIsAConsistentSqliteFile() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("app-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let app = try SmStore(path: path) // any SQLite database the app keeps (WAL mode, as many apps use)
        try app.enqueue(ev("x1", "error"))
        let data = try XCTUnwrap(SmSqliteBackup(path: path).backup())
        XCTAssertEqual(String(decoding: data.prefix(15), as: UTF8.self), "SQLite format 3")
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("copy-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: copy) }
        FileManager.default.createFile(atPath: copy, contents: data)
        XCTAssertEqual(try SmStore(path: copy).batch().map(\.id), ["x1"], "the copy has the data written so far")
        XCTAssertNil(SmSqliteBackup(path: "/nonexistent/app.db").backup())
    }
}
