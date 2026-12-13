import XCTest
@testable import SmartMaintenance

/// The client against a fake server: enrolment, sending, offline, re-enrolment, the kill switch and commands.
final class ClientTests: XCTestCase {
    struct Call {
        let action: String
        let auth: String?
        let body: JSON
    }

    final class Fake: SmHttp {
        let handle: (Call) throws -> (Int, [String: Any?])
        private let lock = NSLock()
        private var _calls: [Call] = []
        var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }

        init(_ handle: @escaping (Call) throws -> (Int, [String: Any?])) { self.handle = handle }

        func send(method: String, url: URL, headers: [String: String], body: Data?, timeout: TimeInterval) throws -> (Int, Data, String?) {
            let c = Call(action: url.lastPathComponent, auth: headers["Authorization"], body: try body.map { try JSON.parse($0) } ?? .object([:]))
            lock.lock(); _calls.append(c); lock.unlock()
            let (status, out) = try handle(c)
            return (status, Data(JSON(out).stringify().utf8), nil)
        }

        func of(_ action: String) -> [Call] { calls.filter { $0.action == action } }
    }

    struct Offline: Error {}

    var sm: SmartMaintenance?

    override func tearDown() {
        sm?.close()
        sm = nil
    }

    private func start(_ fake: Fake, secrets: SmSecrets = SmMemorySecrets(), enrol: String? = "smb_boot",
                       caps: [String] = ["GET_APP_HEALTH", "GET_LOGS"]) -> SmartMaintenance {
        let cfg = SmConfig(baseUrl: "https://x.test/api/sm/", platform: "ios", version: "1.2.3", build: "7", capabilities: caps,
                           captureCrashes: false, enrol: { done in done(enrol) })
        let s = SmartMaintenance.start(cfg, databasePath: ":memory:", secrets: secrets, http: fake)!
        sm = s
        return s
    }

    private func wait(_ f: (@escaping () -> Void) -> Void) {
        let e = expectation(description: "done")
        f { e.fulfill() }
        wait(for: [e], timeout: 10)
    }

    private func until(_ what: String, seconds: Double = 15, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if ok() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05)) // listeners are called on the main queue
        }
        XCTFail("Timed out waiting for: \(what)")
    }

    private let register: (Int, [String: Any?]) = (200, ["token": "smi_tok1", "expiresAt": "2099-01-01T00:00:00Z", "config": ["enabled": true]])

    private func accept(_ c: Call) -> (Int, [String: Any?]) {
        (200, ["accepted": c.body["events"]!.array!.map { $0["eventId"]!.string! }, "duplicates": [String](), "rejected": [String]()])
    }

    struct Boom: Error, CustomStringConvertible { let description: String }

    func testTheDeviceAndTheSignedInUserGoWithRegisterHeartbeatAndErrors() throws {
        let fake = Fake { c in
            switch c.action {
            case "register": return self.register
            case "events": return self.accept(c)
            default: return (200, ["session": nil])
            }
        }
        let cfg = SmConfig(baseUrl: "https://x.test/api/sm/", platform: "ios", captureCrashes: false,
                           deviceName: "Front desk iPad", serial: "POS-00417", deviceDetails: ["branch": "Aden"], enrol: { done in done("smb_boot") })
        let s = SmartMaintenance.start(cfg, databasePath: ":memory:", secrets: SmMemorySecrets(), http: fake)!
        sm = s
        SmartMaintenance.setUser("42", name: "Mona Adel", details: ["role": "Cashier"])
        wait { s.heartbeat(completion: $0) }
        until("heartbeat with the user") { fake.of("heartbeat").contains { $0.body["user"]?.object != nil } }
        let dev = fake.of("register")[0].body["device"]!.object!
        XCTAssertEqual(dev["name"]?.string, "Front desk iPad", "the app's name wins")
        XCTAssertEqual(dev["serial"]?.string, "POS-00417")
        XCTAssertEqual(dev["details"]?["branch"]?.string, "Aden")
        XCTAssertNotNil(dev["osVersion"]?.string)
        XCTAssertNotNil(dev["model"]?.string)
        XCTAssertEqual(fake.of("register")[0].body["user"]?["name"]?.string, "Mona Adel")
        SmartMaintenance.trackBusinessEvent("close_shift", errorCode: "DRAWER_MISMATCH")
        wait { s.flush(completion: $0) }
        until("event sent") { !fake.of("events").isEmpty }
        XCTAssertEqual(fake.of("events").last!.body["events"]!.array!.first!["user"]?["id"]?.string, "42")
        XCTAssertEqual(fake.of("events").last!.body["events"]!.array!.first!["user"]?["details"]?["role"]?.string, "Cashier")
        SmartMaintenance.clearUser()
        until("heartbeat after sign-out") { fake.of("heartbeat").last.map { $0.body["user"]?.isNull == true } ?? false }
        SmartMaintenance.trackBusinessEvent("close_shift", errorCode: "DRAWER_MISMATCH")
        wait { s.flush(completion: $0) }
        until("second event sent") { fake.of("events").count >= 2 }
        XCTAssertNil(fake.of("events").last!.body["events"]!.array!.first!["user"], "no user after sign-out")
    }

    func testEnrolsOnceSendsEventsAndEmptiesTheQueue() throws {
        let fake = Fake { c in
            switch c.action {
            case "register": return self.register
            case "events": return self.accept(c)
            default: return (200, [:])
            }
        }
        let s = start(fake)
        SmartMaintenance.capture(Boom(description: "boom with smk_abcdefghijklmnop"), module: "sales", context: ["password": "x", "n": 2])
        SmartMaintenance.trackBusinessEvent("post_invoice", errorCode: "E1")
        wait { s.flush(completion: $0) }
        until("queue emptied") { (try? s.store.queueSize().count) == 0 && !fake.of("events").isEmpty }
        let reg = fake.of("register")
        XCTAssertEqual(reg.count, 1)
        XCTAssertEqual(reg[0].auth, "Bearer smb_boot")
        XCTAssertEqual(reg[0].body["sdkVersion"]?.string, "ios-\(smSdkVersion)")
        XCTAssertEqual(reg[0].body["installationId"]?.string, s.installationId)
        let sent = fake.of("events").flatMap { $0.body["events"]!.array! }
        XCTAssertTrue(fake.of("events").allSatisfy { $0.auth == "Bearer smi_tok1" })
        let err = sent.first { $0["type"]?.string == "error" }!
        XCTAssertTrue(err["message"]!.string!.contains("[redacted]"))
        XCTAssertEqual(err["context"]?["password"]?.string, "[redacted]")
        XCTAssertEqual(sent.first { $0["operation"]?.string == "post_invoice" }?["type"]?.string, "business_error")
    }

    func testTheStepsBeforeAnErrorGoWithItNotWithLogs() throws {
        let fake = Fake { c in c.action == "register" ? self.register : self.accept(c) }
        let s = start(fake)
        for i in 0..<60 { SmartMaintenance.step("old \(i)") }
        SmartMaintenance.step("Invoices", type: "screen")
        SmartMaintenance.step("Post invoice", type: "tap", data: ["invoice": "INV-7", "password": "x"])
        SmartMaintenance.log("POST /api/invoices failed with Bearer abc.def-ghi_jkl", level: "error")
        SmartMaintenance.capture(Boom(description: "tax rate missing"))
        s.track("log", message: "just a log line")
        wait { s.flush(completion: $0) }
        until("sent") { fake.of("events").flatMap { $0.body["events"]!.array! }.count >= 2 }
        let sent = fake.of("events").flatMap { $0.body["events"]!.array! }
        let steps = sent.first { $0["type"]?.string == "error" }!["breadcrumbs"]!.array!
        XCTAssertEqual(steps.count, 50)
        XCTAssertEqual(steps.first?["message"]?.string, "old 13")
        let last = Array(steps.suffix(3))
        XCTAssertEqual(last[0]["type"]?.string, "screen")
        XCTAssertEqual(last[1]["data"]?["password"]?.string, "[redacted]")
        XCTAssertEqual(last[1]["data"]?["invoice"]?.string, "INV-7")
        XCTAssertEqual(last[2]["type"]?.string, "log")
        XCTAssertFalse(last[2]["message"]!.string!.contains("abc.def"))
        XCTAssertNil(sent.first { $0["type"]?.string == "log" }?["breadcrumbs"])
    }

    func testOfflineKeepsEverythingQueued() throws {
        let fake = Fake { c in
            if c.action == "register" { return self.register }
            throw Offline()
        }
        let s = start(fake)
        for i in 0..<3 { s.track("error", message: "e\(i)") }
        wait { s.flush(completion: $0) }
        until("3 queued") { (try? s.store.queueSize().count) == 3 }
        wait { s.flush(completion: $0) }
        XCTAssertEqual(try s.store.queueSize().count, 3)
    }

    func testWithoutAnEnrolmentTokenNothingIsSentOrLost() throws {
        let fake = Fake { _ in (200, [:]) }
        let s = start(fake, enrol: nil)
        s.track("error", message: "e")
        wait { s.flush(completion: $0) }
        wait { s.flush(completion: $0) }
        XCTAssertEqual(try s.store.queueSize().count, 1)
        XCTAssertTrue(fake.calls.allSatisfy { $0.action != "events" && $0.action != "register" })
    }

    func testARevokedTokenEnrolsAgainOnce() throws {
        var n = 0
        let fake = Fake { c in
            switch c.action {
            case "register": n += 1; return (200, ["token": "smi_tok\(n)", "expiresAt": "2099-01-01T00:00:00Z"])
            case "events": return c.auth == "Bearer smi_old" ? (401, ["code": "UNAUTHORIZED", "error": "revoked"]) : self.accept(c)
            default: return (200, [:])
            }
        }
        let secrets = SmMemorySecrets()
        secrets.write("token", "smi_old")
        secrets.write("tokenExpires", "2099-01-01T00:00:00Z")
        let s = start(fake, secrets: secrets)
        s.track("error", message: "e")
        wait { s.flush(completion: $0) }
        until("sent with the new token") { (try? s.store.queueSize().count) == 0 }
        XCTAssertEqual(fake.of("register").count, 1)
        XCTAssertEqual(secrets.read("token"), "smi_tok1")
    }

    func testTheKillSwitchStopsSending() throws {
        let fake = Fake { c in
            switch c.action {
            case "register": return self.register
            case "heartbeat": return (200, ["config": ["enabled": false]])
            default: return self.accept(c)
            }
        }
        let s = start(fake)
        wait { s.heartbeat(completion: $0) }
        XCTAssertFalse(s.sendingEnabled)
        s.track("error", message: "e")
        until("queued") { (try? s.store.queueSize().count) == 1 }
        wait { s.flush(completion: $0) }
        XCTAssertTrue(fake.of("events").isEmpty)
    }

    func testSignedCommandsRunOnceAndBadOnesAreRefused() throws {
        let v = try VerifyTests.vectors()
        let cmd = { (name: String) in v["cases"]!.array!.first { $0["name"]?.string == name }!["command"]! }
        let sessionId = cmd("valid")["sessionId"]!.string!
        var served = false
        let fake = Fake { c in
            switch c.action {
            case "register": return self.register
            case "heartbeat": return (200, ["session": sessionId])
            case "session_get": return (200, ["session": ["id": sessionId, "state": "active", "scopes": ["logs.read"], "minutes": 30, "operator": ["name": "Ann"]] as [String: Any]])
            case "commands":
                defer { served = true }
                return (200, ["commands": served ? [] : [cmd("valid"), cmd("expired"), cmd("type changed after signing")]])
            case "keys": return (200, ["keys": v["keys"]!])
            default: return (200, [:])
            }
        }
        let secrets = SmMemorySecrets()
        secrets.write("installationId", v["installationId"]!.string!)
        let s = start(fake, secrets: secrets)
        var seen: [SmSession?] = []
        s.addSessionListener { seen.append($0) }
        SmartMaintenance.log("hello from the app", level: "error") // the signed command asks for error lines
        wait { s.heartbeat(completion: $0) }
        until("3 results") { fake.of("command_result").count >= 3 }
        var results: [String: JSON] = [:]
        for c in fake.of("command_result") { results[c.body["commandId"]!.string!] = c.body }
        XCTAssertEqual(results["c1"]?["status"]?.string, "succeeded")
        XCTAssertTrue(results["c1"]!["result"]!["logs"]!.array!.contains { $0["message"]?.string == "hello from the app" })
        XCTAssertEqual(results["c6"]?["resultCode"]?.string, "EXPIRED")
        XCTAssertEqual(results["c3"]?["resultCode"]?.string, "BAD_SIGNATURE")
        XCTAssertEqual(fake.of("command_ack").map { $0.body["commandId"]?.string }, ["c1"])
        until("listener saw Ann") { seen.contains { $0?.state == "active" && $0?.operatorName == "Ann" } }
        // Delivered again: never run twice
        served = false
        wait { s.pollCommands(completion: $0) }
        XCTAssertEqual(fake.of("command_ack").count, 1)
    }

    final class FakeScreen: SmScreenHost {
        private let lock = NSLock()
        var picture = "AAAA"
        private var _played: [String] = []
        private var _banner: [String] = []
        var played: [String] { lock.lock(); defer { lock.unlock() }; return _played }
        var banner: [String] { lock.lock(); defer { lock.unlock() }; return _banner }
        func capture(maxWidth: Int) -> SmFrame? { lock.lock(); defer { lock.unlock() }; return SmFrame(base64: picture, mime: "image/png", width: 360, height: 780) }
        func play(_ input: SmScreenInput) { lock.lock(); _played.append(input.type + (input.key.map { ":" + $0 } ?? "")); lock.unlock() }
        func status(watching: Bool, control: Bool, onStop: @escaping () -> Void) { lock.lock(); _banner.append("\(watching)/\(control)"); lock.unlock() }
    }

    func testScreenSharingSendsPicturesOnlyWhileWatchedAndPlaysInputsOnlyWithControl() throws {
        let lock = NSLock()
        var watching = false, scopes = ["screen.view", "screen.control"], inputs: [[String: Any?]] = []
        let fake = Fake { c in
            lock.lock(); defer { lock.unlock() }
            switch c.action {
            case "register": return self.register
            case "heartbeat": return (200, ["session": "s1"])
            case "session_get": return (200, ["session": ["id": "s1", "state": "active", "scopes": scopes, "minutes": 30]])
            case "commands": return (200, ["commands": [Any]()])
            case "screen":
                let out = inputs; inputs = []
                return (200, ["watching": watching, "control": true, "inputs": out, "state": "active"])
            default: return (200, [:])
            }
        }
        let s = start(fake, caps: ["GET_APP_HEALTH", "SCREEN_VIEW", "SCREEN_CONTROL"])
        XCTAssertEqual(s.capabilities, ["GET_APP_HEALTH"], "no screen sharing without a host")
        let host = FakeScreen()
        s.screenHost = host
        XCTAssertEqual(s.capabilities, ["GET_APP_HEALTH", "SCREEN_VIEW", "SCREEN_CONTROL"])
        s.heartbeat()
        until("asked whether anyone watches") { !fake.of("screen").isEmpty }
        XCTAssertTrue(fake.of("screen").allSatisfy { $0.body["frame"] == nil }, "no picture while nobody watches")
        lock.lock(); watching = true; lock.unlock()
        until("a picture") { fake.of("screen").contains { $0.body["frame"]?.string == "AAAA" } }
        RunLoop.current.run(until: Date().addingTimeInterval(1.6))
        XCTAssertEqual(fake.of("screen").filter { $0.body["frame"] != nil }.count, 1, "the same screen isn't sent again")
        XCTAssertTrue(host.banner.contains("true/true"))
        lock.lock(); inputs = [["t": "tap", "x": 0.5, "y": 0.5]]; lock.unlock()
        until("the tap") { host.played == ["tap"] }
        // The user allowed watching only: inputs are not played even if the server sent some
        lock.lock(); scopes = ["screen.view"]; lock.unlock()
        until("the new scopes") { s.session?.scopes == ["screen.view"] }
        lock.lock(); inputs = [["t": "key", "key": "back"]]; lock.unlock()
        until("asked again") { lock.lock(); defer { lock.unlock() }; return inputs.isEmpty }
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertEqual(host.played, ["tap"])
        XCTAssertTrue(host.banner.contains("true/false"))
        withExtendedLifetime(host) {}
    }

    func testHelpRequestThenStop() throws {
        let fake = Fake { c in
            switch c.action {
            case "register": return self.register
            case "session_request": return (200, ["sessionId": "s1", "code": "12345678", "scopes": c.body["scopes"]!, "minutes": 30, "codeExpiresAt": "2099-01-01T00:00:00Z"])
            case "session_get": return (200, ["session": ["id": "s1", "state": "requested", "scopes": ["health.read"], "minutes": 30] as [String: Any]])
            default: return (200, [:])
            }
        }
        let s = start(fake)
        var got: SmSession?
        let e = expectation(description: "help")
        s.requestHelp(scopes: ["health.read"]) { r in got = try? r.get(); e.fulfill() }
        wait(for: [e], timeout: 10)
        XCTAssertEqual(got?.code, "12345678")
        let e2 = expectation(description: "stop")
        s.stop { _ in e2.fulfill() }
        wait(for: [e2], timeout: 10)
        XCTAssertEqual(s.session?.state, "revoked")
        XCTAssertEqual(fake.of("session_revoke").first?.body["sessionId"]?.string, "s1")
    }
}
