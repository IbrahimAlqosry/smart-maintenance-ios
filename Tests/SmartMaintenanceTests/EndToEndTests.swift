import XCTest
@testable import SmartMaintenance

/// Against a real server. Runs only with SM_SERVER (for example http://localhost:5380/api/sm) and SM_APP_KEY (an smk_
/// key of an app whose team has the customer ACME). Here the test plays the app's backend too: in a real app the app
/// key stays on your server and only the 15-minute enrolment token reaches the phone.
final class EndToEndTests: XCTestCase {
    func testEnrolReportHeartbeatAskForHelpAndStop() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["SM_SERVER"], !server.isEmpty, let appKey = env["SM_APP_KEY"], !appKey.isEmpty else {
            throw XCTSkip("set SM_SERVER and SM_APP_KEY to run against a server")
        }
        let cfg = SmConfig(baseUrl: server, platform: "ios", version: "9.0.0", build: "90", captureCrashes: false) { done in
            // Your backend's job: trade the app key for an enrolment token for this customer
            let r = try? URLSessionHttp().send(method: "POST", url: URL(string: server + "/enroll_token")!,
                                               headers: ["Content-Type": "application/json", "X-SM-App-Key": appKey],
                                               body: Data("{\"tenantCode\":\"ACME\"}".utf8), timeout: 20)
            done(r.flatMap { try? JSON.parse($0.1)["token"]?.string } ?? nil)
        }
        let s = try XCTUnwrap(SmartMaintenance.start(cfg, databasePath: ":memory:", secrets: SmMemorySecrets()))
        defer { s.close() }
        struct E2E: Error, CustomStringConvertible { var description: String { "Swift SDK end-to-end" } }
        SmartMaintenance.capture(E2E(), module: "e2e", operation: "swift_test", errorCode: "SWIFT_E2E")
        SmartMaintenance.trackBusinessEvent("swift_post", module: "e2e", errorCode: "SWIFT_BIZ", message: "rejected")
        let end = Date().addingTimeInterval(30)
        repeat {
            let e = expectation(description: "flush")
            s.flush { e.fulfill() }
            wait(for: [e], timeout: 30)
            if (try s.store.queueSize().count) == 0 { break }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < end
        XCTAssertEqual(try s.store.queueSize().count, 0, "all events accepted")
        let hb = expectation(description: "heartbeat")
        s.heartbeat { hb.fulfill() }
        wait(for: [hb], timeout: 30)
        XCTAssertTrue(s.sendingEnabled)
        var code: String?
        let h = expectation(description: "help")
        s.requestHelp(scopes: ["health.read", "logs.read"], minutes: 15) { r in
            if case .failure(let err) = r { print("requestHelp failed: \(err)") }
            code = (try? r.get())?.code?.filter(\.isNumber)
            h.fulfill()
        }
        wait(for: [h], timeout: 30)
        XCTAssertNotNil(code?.range(of: "^[0-9]{8}$", options: .regularExpression), "an 8-digit code, got \(code ?? "nil")")
        let st = expectation(description: "stop")
        s.stop { _ in st.fulfill() }
        wait(for: [st], timeout: 30)
        XCTAssertEqual(s.session?.state, "revoked")
        print("END-TO-END OK installation=\(s.installationId)")
    }
}
