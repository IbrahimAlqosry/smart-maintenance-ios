// SmartMaintenance: identity, error capture, the queue and its sending, heartbeat, help sessions and commands.
//
// Rule this file keeps: nothing here may stop or slow down the app. Every public call returns at once or fails quietly;
// all network work happens on one background queue, with backoff. Same protocol as the Flutter and Android SDKs.
import Foundation
#if canImport(MetricKit) && os(iOS)
import MetricKit
#endif

private let secretKey = try! NSRegularExpression(pattern: "pass|secret|token|auth|cookie|session|card|iban|cvv|pin\\b|otp|api[_-]?key", options: [.caseInsensitive])
private let secretValue = try! NSRegularExpression(pattern: "(bearer\\s+[\\w\\-.~+/]+=*|eyJ[\\w-]+\\.[\\w-]+\\.[\\w-]+|sm[kbi]_[\\w-]{10,})", options: [.caseInsensitive])

func redact(_ s: String) -> String {
    secretValue.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "[redacted]")
}

/// Cleans before anything leaves the device (the server cleans again, but we don't rely on it).
public func cleanForSending(_ v: Any?, depth: Int = 0) -> Any? {
    switch v {
    case nil: return nil
    case let j as JSON:
        switch j {
        case .string(let s): return cleanForSending(s, depth: depth)
        case .array(let a): return cleanForSending(a.map { $0 as Any }, depth: depth)
        case .object(let o): return cleanForSending(o.mapValues { $0 as Any }, depth: depth)
        default: return j
        }
    case let s as String: return redact(String(s.prefix(1000)))
    case is Int, is Int64, is Double, is Bool: return v
    default: break
    }
    if depth >= 3 { return "[…]" }
    if let m = v as? [String: Any?] {
        var out: [String: Any?] = [:]
        for k in m.keys.sorted().prefix(50) {
            out[k] = secretKey.firstMatch(in: k, range: NSRange(k.startIndex..., in: k)) != nil ? "[redacted]" : cleanForSending(m[k]!, depth: depth + 1)
        }
        return out
    }
    if let m = v as? [String: Any] { return cleanForSending(m.mapValues { Optional($0) }, depth: depth) }
    if let a = v as? [Any?] { return a.prefix(20).map { cleanForSending($0, depth: depth + 1) } }
    if let a = v as? [Any] { return a.prefix(20).map { cleanForSending($0, depth: depth + 1) } }
    return cleanForSending(String(describing: v!), depth: depth)
}

public final class SmartMaintenance {
    /// The running instance, or nil if `start` wasn't called or failed.
    public private(set) static var shared: SmartMaintenance?
    private static let startLock = NSLock()

    public let config: SmConfig
    public let store: SmStore
    private let api: SmApi
    private let secrets: SmSecrets
    private let verifier = SmVerifier()
    /// Everything the SDK does happens on this queue, in order.
    private let q = DispatchQueue(label: "smart-maintenance")

    public private(set) var installationId = ""
    private var token: String?
    private var tokenExpires: Date?
    public private(set) var sendingEnabled = true
    private var heartbeatSeconds = 300
    private var maxEvents = 100
    private var maxBytes = 256 * 1024
    private var heartbeatTimer: DispatchSourceTimer?
    private var fastTimer: DispatchSourceTimer?
    private var screenTimer: DispatchSourceTimer?
    private let hostLock = NSLock()
    private weak var _screenHost: SmScreenHost?
    /// Set by the platform to offer screen sharing (`SmScreenUIKit.install()` does it on iPhone and iPad). Held weakly.
    public var screenHost: SmScreenHost? {
        get { hostLock.lock(); defer { hostLock.unlock() }; return _screenHost }
        set { hostLock.lock(); _screenHost = newValue; hostLock.unlock() }
    }
    private var flushPending = false
    private var closed = false
    private var failures = 0
    private var notBefore = Date.distantPast
    private var listeners: [UUID: (SmSession?) -> Void] = [:]
    private let sessionLock = NSLock()
    private var _session: SmSession?
    #if canImport(MetricKit) && os(iOS)
    private var crashes: AnyObject?
    #endif

    /// The current help session (nil when there is none).
    public var session: SmSession? {
        sessionLock.lock(); defer { sessionLock.unlock() }
        return _session
    }

    private init(config: SmConfig, store: SmStore, secrets: SmSecrets, http: SmHttp) {
        self.config = config
        self.store = store
        self.secrets = secrets
        api = SmApi(config.baseUrl, http: http)
    }

    /// Starts the SDK. Never throws and never blocks the app for long: on any problem it returns nil and the app
    /// carries on. Call it once, early (for example in `application(_:didFinishLaunchingWithOptions:)`).
    @discardableResult
    public static func start(_ config: SmConfig, databasePath: String? = nil, secrets: SmSecrets? = nil, http: SmHttp? = nil) -> SmartMaintenance? {
        startLock.lock(); defer { startLock.unlock() }
        if let s = shared { return s }
        do {
            let path = try databasePath ?? defaultDatabasePath()
            let sm = SmartMaintenance(config: config, store: try SmStore(path: path, limitBytes: config.queueBytes),
                                      secrets: secrets ?? defaultSecrets(), http: http ?? URLSessionHttp())
            sm.begin()
            shared = sm
            return sm
        } catch {
            print("Smart Maintenance did not start: \(error)")
            return nil
        }
    }

    private static func defaultDatabasePath() throws -> String {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return dir.appendingPathComponent("smart_maintenance.db").path
    }

    // MARK: device and user

    private var user: [String: Any]?
    private var userSaid = false // the app called setUser or clearUser: send it (nil = signed out)
    private let userLock = NSLock()

    /// The user signed in to your app, as support should see them in Care: your own id and a display name. Call it
    /// after sign-in (and when another user signs in on a shared device); errors from then on carry this user.
    /// `details` is optional: more that support should see, like `["role": "Cashier"]` (up to 12 short texts, never
    /// secrets).
    public static func setUser(_ id: String?, name: String? = nil, details: [String: String]? = nil) {
        var u: [String: Any] = [:]
        if let id = id { u["id"] = id }
        if let name = name { u["name"] = name }
        if let details = details, !details.isEmpty { u["details"] = details }
        shared?.userChanged(u.isEmpty ? nil : u)
    }

    /// After sign-out: errors no longer carry a user.
    public static func clearUser() { shared?.userChanged(nil) }

    private func userChanged(_ u: [String: Any]?) {
        userLock.lock(); user = u; userSaid = true; userLock.unlock()
        q.async {
            try? self.store.set("user", u.map { JSON($0).stringify() } ?? "")
            if self.token != nil { self.heartbeatNow() } // Care shows the new user at once
        }
    }

    private func currentUser() -> (said: Bool, user: [String: Any]?) {
        userLock.lock(); defer { userLock.unlock() }
        return (userSaid, user)
    }

    /// What Care shows about the device: maker, model and system (no hardware ids), and the app's own name and serial.
    func deviceFacts() -> [String: String] {
        var d: [String: String] = [:]
        #if os(iOS) || os(macOS)
        d["manufacturer"] = "Apple"
        #endif
        #if os(iOS)
        d["os"] = "iOS"
        #elseif os(macOS)
        d["os"] = "macOS"
        d["name"] = ProcessInfo.processInfo.hostName
        #elseif os(Linux)
        d["os"] = "Linux"
        d["name"] = ProcessInfo.processInfo.hostName
        #endif
        let v = ProcessInfo.processInfo.operatingSystemVersion
        d["osVersion"] = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        if let m = modelIdentifier(), !m.isEmpty { d["model"] = m }
        if let n = config.deviceName?.trimmingCharacters(in: .whitespaces), !n.isEmpty { d["name"] = n }
        if let s = config.serial?.trimmingCharacters(in: .whitespaces), !s.isEmpty { d["serial"] = s }
        return d.mapValues { String($0.prefix(80)) }
    }

    /// "iPhone15,2" on a phone, "Mac14,2" on a Mac.
    private func modelIdentifier() -> String? {
        #if os(macOS)
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        return String(cString: buf)
        #else
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        #endif
    }

    /// The device and, once the app has said it, the user: sent with register and every heartbeat.
    private func putWho(_ body: inout [String: Any?]) {
        var device: [String: Any] = deviceFacts()
        if let d = config.deviceDetails, !d.isEmpty { device["details"] = d }
        body["device"] = device
        let w = currentUser()
        if w.said { body.updateValue(w.user, forKey: "user") }
    }

    private func begin() {
        if let saved = try? store.get("user") {
            userSaid = true
            if !saved.isEmpty, let o = (try? JSON.parse(saved))?.object {
                var u: [String: Any] = o.compactMapValues { $0.string }
                if let d = o["details"]?.object { u["details"] = d.compactMapValues { $0.string } }
                user = u
            }
        }
        installationId = secrets.read("installationId") ?? ""
        if installationId.isEmpty {
            installationId = UUID().uuidString.lowercased() // random, once; never tied to the hardware
            secrets.write("installationId", installationId)
        }
        token = secrets.read("token")
        tokenExpires = parseIso(secrets.read("tokenExpires"))
        if config.captureCrashes { hookCrashes() }
        q.async { try? self.store.prune() }
        q.asyncAfter(deadline: .now() + 2) { self.heartbeatNow() } // the first contact happens in the background
        heartbeatTimer = repeating(every: heartbeatSeconds, startAfter: heartbeatSeconds) { [weak self] in self?.heartbeatNow() }
    }

    private func repeating(every seconds: Int, startAfter: Int, _ body: @escaping () -> Void) -> DispatchSourceTimer {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + .seconds(startAfter), repeating: .seconds(seconds))
        t.setEventHandler(handler: body)
        t.resume()
        return t
    }

    /// Stops timers and closes the database (tests, or when the user signs out of the app).
    public func close() {
        q.sync {
            closed = true
            heartbeatTimer?.cancel()
            fastTimer?.cancel()
            screenTimer?.cancel()
            store.close()
        }
        SmartMaintenance.startLock.lock()
        if SmartMaintenance.shared === self { SmartMaintenance.shared = nil }
        SmartMaintenance.startLock.unlock()
    }

    /// When the user signs out: forget the token (the installation id stays).
    public func signOut(completion: (() -> Void)? = nil) {
        q.async { self.forgetToken(); completion?() }
    }

    private func forgetToken() {
        token = nil
        tokenExpires = nil
        secrets.delete("token")
        secrets.delete("tokenExpires")
    }

    // MARK: capturing

    private func hookCrashes() {
        #if canImport(ObjectiveC)
        SmartMaintenance.previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { e in
            // Written at once on the crashing thread: the process ends right after this
            if let sm = SmartMaintenance.shared {
                // (with any errors still waiting to be saved)
                try? sm.store.enqueueAll(sm.takeWaiting() + [sm.event(type: "crash", message: "\(e.name.rawValue): \(e.reason ?? "")", stack: e.callStackSymbols.joined(separator: "\n"),
                                               module: nil, operation: "uncaught", errorCode: nil, businessImpact: "none", severity: "fatal", context: nil, traceId: nil)])
            }
            SmartMaintenance.previousExceptionHandler?(e)
        }
        #endif
        #if canImport(MetricKit) && os(iOS)
        if #available(iOS 14.0, *) {
            let c = CrashReports(self)
            MXMetricManager.shared.add(c)
            crashes = c
        }
        #endif
    }

    #if canImport(ObjectiveC)
    private static var previousExceptionHandler: (@convention(c) (NSException) -> Void)?
    #endif

    fileprivate func event(type: String, message: String?, stack: String?, module: String?, operation: String?, errorCode: String?,
                           businessImpact: String, severity: String?, context: [String: Any]?, traceId: String?, at: Date = Date()) -> [String: Any?] {
        var e: [String: Any?] = ["eventId": UUID().uuidString.lowercased(), "type": type, "occurredAt": isoString(at), "businessImpact": businessImpact]
        if let v = severity { e["severity"] = v }
        if let v = module { e["module"] = v }
        if let v = operation { e["operation"] = v }
        if let v = errorCode { e["errorCode"] = v }
        if let v = message { e["message"] = cleanForSending(String(v.prefix(2000))) }
        if let v = stack { e["stack"] = redact(String(v.prefix(8000))) }
        if let t = traceId, t.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil { e["traceId"] = t }
        if let c = context { e["context"] = cleanForSending(c) }
        if SmartMaintenance.withSteps.contains(type) {
            let s = steps()
            if !s.isEmpty { e["breadcrumbs"] = s }
        }
        if let u = currentUser().user { e["user"] = u }
        return e
    }

    /// Reports an error. Returns at once; it is queued locally and sent in the background.
    public static func capture(_ error: Error, module: String? = nil, operation: String? = nil, errorCode: String? = nil,
                               businessImpact: String = "none", type: String = "error", severity: String? = nil,
                               context: [String: Any]? = nil, traceId: String? = nil) {
        shared?.track(type, message: String(describing: error), stack: Thread.callStackSymbols.joined(separator: "\n"),
                      module: module, operation: operation, errorCode: errorCode, businessImpact: businessImpact,
                      severity: severity ?? (type == "crash" ? "fatal" : "error"), context: context, traceId: traceId)
    }

    /// A business operation that failed without an exception (a rejected invoice, a blocked posting…).
    public static func trackBusinessEvent(_ operation: String, module: String? = nil, errorCode: String? = nil, message: String? = nil,
                                          businessImpact: String = "blocking", severity: String = "error", context: [String: Any]? = nil) {
        shared?.track("business_error", message: message, module: module, operation: operation, errorCode: errorCode,
                      businessImpact: businessImpact, severity: severity, context: context)
    }

    /// A line for the local log (read by support only with GET_LOGS and the user's consent). Also a step.
    public static func log(_ message: String, level: String = "info") {
        guard let sm = shared else { return }
        sm.addStep("log", message, data: level == "info" ? nil : ["level": level])
        sm.q.async { try? sm.store.log(level, redact(message)) }
    }

    /// A step in the app (a screen opened, a button tapped, a request made…). The last 50 go with each error, so
    /// support sees what the user did before it. Type: screen, tap, http, log, state or custom. No personal data.
    public static func step(_ message: String, type: String = "custom", data: [String: Any]? = nil) {
        shared?.addStep(type, message, data: data)
    }

    private static let stepTypes: Set<String> = ["screen", "tap", "http", "log", "state", "custom"]
    private static let withSteps: Set<String> = ["crash", "error", "business_error"]
    private let stepsLock = NSLock()
    private var stepList: [[String: Any?]] = []

    public func addStep(_ type: String, _ message: String, data: [String: Any]? = nil) {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty else { return }
        var s: [String: Any?] = ["at": isoString(Date()), "type": SmartMaintenance.stepTypes.contains(type) ? type : "custom",
                                 "message": redact(String(m.prefix(200)))]
        if let d = data { s["data"] = cleanForSending(d, depth: 2) }
        stepsLock.lock()
        stepList.append(s)
        if stepList.count > 50 { stepList.removeFirst(stepList.count - 50) }
        stepsLock.unlock()
    }

    /// The steps so far (what an error event carries), oldest first.
    public func steps() -> [[String: Any?]] { stepsLock.lock(); defer { stepsLock.unlock() }; return stepList }

    public func track(_ type: String, message: String? = nil, stack: String? = nil, module: String? = nil, operation: String? = nil,
                      errorCode: String? = nil, businessImpact: String = "none", severity: String? = nil, context: [String: Any]? = nil,
                      traceId: String? = nil, at: Date = Date()) {
        let e = event(type: type, message: message, stack: stack, module: module, operation: operation, errorCode: errorCode,
                      businessImpact: businessImpact, severity: severity, context: context, traceId: traceId, at: at)
        waitingLock.lock()
        waiting.append(e)
        let start = !saving
        saving = true
        waitingLock.unlock()
        guard start else { return } // one save for everything that arrives before the background queue gets to it
        q.async {
            let list = self.takeWaiting()
            guard !self.closed else { return }
            _ = try? self.store.enqueueAll(list)
            self.soon()
        }
    }

    private let waitingLock = NSLock()
    private var waiting: [[String: Any?]] = []
    private var saving = false

    fileprivate func takeWaiting() -> [[String: Any?]] {
        waitingLock.lock(); defer { waitingLock.unlock() }
        let list = waiting
        waiting = []
        saving = false
        return list
    }

    private func soon() {
        if flushPending { return }
        flushPending = true
        q.asyncAfter(deadline: .now() + max(0.5, notBefore.timeIntervalSinceNow)) {
            self.flushPending = false
            self.flushNow()
        }
    }

    // MARK: token

    private func ensureToken() throws -> String? {
        if let t = token, let exp = tokenExpires, exp.timeIntervalSinceNow < 3 * 86_400 {
            do {
                let r = try api.post("token", [:], token: t)
                if let nt = r["token"]?.string { saveToken(nt, r["expiresAt"]?.string) }
            } catch let e as SmApiError where e.unauthorized {
                forgetToken()
            }
        }
        if let t = token { return t }
        // The app's backend, after the user signed in (waited for here, on the SDK queue)
        let done = DispatchSemaphore(value: 0)
        var boot: String?
        DispatchQueue.global().async {
            self.config.enrol { t in
                boot = t
                done.signal()
            }
        }
        guard done.wait(timeout: .now() + 30) == .success, let b = boot, !b.isEmpty else { return nil }
        var body: [String: Any?] = ["installationId": installationId, "platform": config.platform, "mode": config.mode, "sdkVersion": "ios-\(smSdkVersion)"]
        if let v = config.version { body["version"] = v }
        if let v = config.build { body["build"] = v }
        putWho(&body)
        let r = try api.post("register", body, token: b)
        guard let nt = r["token"]?.string else { return nil }
        saveToken(nt, r["expiresAt"]?.string)
        applyConfig(r["config"])
        return token
    }

    private func saveToken(_ t: String, _ expiresAt: String?) {
        token = t
        tokenExpires = parseIso(expiresAt)
        secrets.write("token", t)
        if let e = expiresAt { secrets.write("tokenExpires", e) }
    }

    private func applyConfig(_ c: JSON?) {
        guard let c = c, c.object != nil else { return }
        sendingEnabled = c["enabled"]?.bool != false
        if let hb = c["heartbeatSeconds"]?.int, hb >= 30, hb != heartbeatSeconds, !closed {
            heartbeatSeconds = hb
            heartbeatTimer?.cancel()
            heartbeatTimer = repeating(every: hb, startAfter: hb) { [weak self] in self?.heartbeatNow() }
        }
        if let b = c["batch"] {
            if let n = b["maxEvents"]?.int { maxEvents = n }
            if let n = b["maxBytes"]?.int { maxBytes = n }
        }
    }

    /// A device call with the token; on 401 the token is renewed through enrolment once.
    private func call(_ action: String, _ body: [String: Any?]) throws -> JSON {
        guard let t = try ensureToken() else {
            throw SmApiError(status: 401, code: "NOT_ENROLLED", message: "Not enrolled yet (the app has no enrolment token).", retryable: false, retryAfter: nil)
        }
        do {
            let r = try api.post(action, body, token: t)
            if let c = r["config"], !c.isNull { applyConfig(c) }
            return r
        } catch let e as SmApiError where e.unauthorized {
            forgetToken()
            guard let again = try ensureToken() else { throw e }
            return try api.post(action, body, token: again)
        }
    }

    private func failed(_ e: SmApiError?) {
        failures += 1
        // 1 s, 2 s, 4 s … up to 5 minutes, with jitter; Retry-After wins when the server sends it
        let base = Double(min(300, 1 << min(failures - 1, 9)))
        notBefore = Date().addingTimeInterval(e?.retryAfter ?? base * Double.random(in: 0.5..<1.5))
    }

    // MARK: sending

    /// Sends what's queued, in batches, in the background.
    public func flush(completion: (() -> Void)? = nil) {
        q.async { self.flushNow(); completion?() }
    }

    private func flushNow() {
        guard !closed, sendingEnabled, Date() >= notBefore else { return }
        do {
            while !closed && sendingEnabled {
                let batch = try store.batch(maxEvents: maxEvents, maxBytes: maxBytes)
                if batch.isEmpty { break }
                let r: JSON
                do {
                    r = try call("events", ["events": batch.map { (try? JSON.parse($0.json)) ?? .null }])
                } catch let e as SmApiError {
                    if e.status == 413 { maxEvents = max(1, maxEvents / 2); continue }
                    if e.code == "NOT_ENROLLED" || e.forbidden { break } // keep them; try again later
                    failed(e)
                    soon()
                    break
                }
                failures = 0
                var done = Set<String>()
                r["accepted"]?.array?.forEach { if let s = $0.string { done.insert(s) } }
                r["duplicates"]?.array?.forEach { if let s = $0.string { done.insert(s) } }
                // A rejection for the id, schema or a conflict will never be accepted: drop it
                r["rejected"]?.array?.forEach {
                    if ["INVALID_ID", "INVALID_SCHEMA", "CONFLICT"].contains($0["code"]?.string ?? ""), let id = $0["eventId"]?.string { done.insert(id) }
                }
                try store.remove(Array(done))
                if done.isEmpty { break } // nothing moved: don't spin
            }
        } catch {
            print("Smart Maintenance: sending failed: \(error)")
        }
    }

    // MARK: heartbeat and health

    public func health() -> [String: Any] {
        let size = (try? store.queueSize()) ?? (count: 0, bytes: 0)
        var h: [String: Any] = ["sdk": "ios-\(smSdkVersion)", "platform": config.platform, "mode": config.mode,
                                "queuedEvents": size.count, "queuedBytes": size.bytes,
                                "droppedEvents": (try? store.droppedCount()) ?? 0, "sendingEnabled": sendingEnabled]
        if let v = config.version { h["version"] = v }
        if let extra = cleanForSending(config.health?() ?? [:]) as? [String: Any?] {
            for (k, v) in extra { h[k] = v ?? NSNull() }
        }
        return h
    }

    /// Tells the server this installation is alive; learns the config (kill switch) and whether a session is open.
    public func heartbeat(completion: (() -> Void)? = nil) {
        q.async { self.heartbeatNow(); completion?() }
    }

    private func heartbeatNow() {
        guard !closed else { return }
        do {
            var body: [String: Any?] = ["capabilities": capabilities, "health": health()]
            if let v = config.version { body["version"] = v }
            if let v = config.build { body["build"] = v }
            putWho(&body)
            let r = try call("heartbeat", body)
            failures = 0
            if config.sync != nil { reportSyncNow() }
            if let open = r["session"]?.string {
                if session == nil { setLocal(SmSession(id: open, state: "requested", scopes: [], minutes: 0), notify: false) }
                startFast()
            }
            flushNow()
        } catch let e as SmApiError {
            if e.code != "NOT_ENROLLED" { failed(e) }
        } catch {}
    }

    public var capabilities: [String] {
        config.capabilities.filter {
            switch $0 {
            case "RETRY_DOCUMENT": return config.sync != nil
            case "QUERY_LOCAL_DATA", "CREATE_BACKUP", "EXECUTE_REPAIR": return config.localData != nil
            case "DB_SCHEMA", "DB_ROWS", "DB_SELECT", "DB_WRITE": return config.localData?.database() != nil
            case "DB_EXEC": return config.localData?.database()?.canAdmin == true
            case "SCREEN_VIEW", "SCREEN_CONTROL": return screenHost != nil
            default: return scopeOf($0) != nil
            }
        }
    }

    /// The app's sync state for the Sync Center. Call it after each sync attempt too.
    public func reportSync() { q.async { self.reportSyncNow() } }

    private func reportSyncNow() {
        guard let s = config.sync, sendingEnabled else { return }
        _ = try? call("sync_report", s.report().json)
    }

    // MARK: help sessions

    /// Called (on the main queue) whenever the session changes; nil when there is none. Keep the returned id to remove it.
    @discardableResult
    public func addSessionListener(_ l: @escaping (SmSession?) -> Void) -> UUID {
        let id = UUID()
        sessionLock.lock(); listeners[id] = l; sessionLock.unlock()
        return id
    }

    public func removeSessionListener(_ id: UUID) {
        sessionLock.lock(); listeners[id] = nil; sessionLock.unlock()
    }

    private func setLocal(_ s: SmSession?, notify: Bool = true) {
        sessionLock.lock()
        _session = s
        let ls = Array(listeners.values)
        sessionLock.unlock()
        if notify { DispatchQueue.main.async { ls.forEach { $0(s) } } }
    }

    private func run<T>(_ completion: ((Result<T, Error>) -> Void)?, _ body: @escaping () throws -> T) {
        q.async {
            let r = Result { try body() }
            if let c = completion { DispatchQueue.main.async { c(r) } }
        }
    }

    /// The user asks for help: the session carries the code they read to support.
    public func requestHelp(scopes: [String], minutes: Int = 30, completion: ((Result<SmSession, Error>) -> Void)? = nil) {
        run(completion) {
            let r = try self.call("session_request", ["scopes": scopes, "minutes": minutes])
            guard let id = r["sessionId"]?.string else { throw SmApiError(status: 0, code: "BAD_ANSWER", message: "No session id.", retryable: false, retryAfter: nil) }
            let s = SmSession(id: id, state: "requested", scopes: r["scopes"]?.array?.compactMap { $0.string } ?? scopes,
                              minutes: r["minutes"]?.int ?? minutes, code: r["code"]?.string, codeExpiresAt: parseIso(r["codeExpiresAt"]?.string))
            self.setLocal(s)
            self.startFast()
            return s
        }
    }

    /// The user taps Allow (they may untick scopes first).
    public func allow(scopes: [String]? = nil, completion: ((Result<SmSession, Error>) -> Void)? = nil) {
        run(completion) {
            guard let s = self.session else { throw SmApiError(status: 0, code: "NO_SESSION", message: "No session.", retryable: false, retryAfter: nil) }
            var body: [String: Any?] = ["sessionId": s.id]
            if let sc = scopes { body["scopes"] = sc }
            self.setSession(try self.call("session_consent", body)["session"])
            return self.session!
        }
    }

    /// Asks the user before support changes the app's data (each DB_WRITE, and each DB_EXEC that isn't a read). Called on
    /// the SDK's background queue; return true to allow. By default SmScreenUIKit asks over the app. Without either,
    /// changes are refused: the user must always be asked.
    public var approveChange: ((SmChange) -> Bool)?

    /// The user turns permissions on or off while the session runs. Turning off screen.view stops screen sharing at once.
    public func updateScopes(_ scopes: [String], completion: ((Result<SmSession, Error>) -> Void)? = nil) {
        run(completion) {
            guard let s = self.session else { throw SmApiError(status: 0, code: "NO_SESSION", message: "No session.", retryable: false, retryAfter: nil) }
            self.setSession(try self.call("session_scopes", ["sessionId": s.id, "scopes": scopes])["session"])
            return self.session!
        }
    }

    /// nil = allowed (or nothing to ask); otherwise the refusal to send back.
    private func askFirst(_ type: String, _ p: [String: Any]) -> SmOutcome? {
        let sql = (p["sql"].map { "\($0)" } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if type == "DB_EXEC", sql.range(of: "^(select|with|pragma|explain)\\b", options: [.regularExpression, .caseInsensitive]) != nil { return nil }
        if type != "DB_WRITE" && type != "DB_EXEC" { return nil }
        let change = SmChange(type: type, op: p["op"].map { "\($0)" }, table: p["table"].map { "\($0)" }, count: (p["rowids"] as? [Any])?.count,
                              sql: type == "DB_EXEC" ? sql : nil)
        let own = approveChange
        let host = screenHost
        let answer: Bool? = own.map { $0(change) } ?? host?.ask(change, timeout: 120)
        if answer == true { return nil }
        if answer == false { return .failed("USER_REFUSED", ["message": "The user didn’t allow this change."]) }
        if own == nil && host == nil { return .failed("NEEDS_APPROVAL", ["message": "The app can’t ask the user (no screen host and no approveChange)."]) }
        return .failed("NO_ANSWER", ["message": "The user didn’t answer within 2 minutes."])
    }

    /// The user taps Stop. Works in every state.
    public func stop(completion: ((Result<Void, Error>) -> Void)? = nil) {
        run(completion) {
            guard var s = self.session else { return }
            _ = try? self.call("session_revoke", ["sessionId": s.id])
            s.state = "revoked"
            self.setLocal(s)
            self.endFast()
        }
    }

    private func setSession(_ j: JSON?) {
        guard let j = j, let id = j["id"]?.string, let state = j["state"]?.string else { return }
        let prev = session
        let same = prev?.id == id
        let next = SmSession(id: id, state: state, scopes: j["scopes"]?.array?.compactMap { $0.string } ?? [],
                             minutes: j["minutes"]?.int ?? prev?.minutes ?? 0, code: same ? prev?.code : nil,
                             codeExpiresAt: same ? prev?.codeExpiresAt : nil, expiresAt: parseIso(j["expiresAt"]?.string),
                             operatorName: j["operator"]?["name"]?.string)
        let changed = prev == nil || prev!.state != next.state || prev!.operatorName != next.operatorName || prev!.scopes != next.scopes
        setLocal(next, notify: changed)
    }

    // While a session is open: every second, the session state and (when active) commands
    private func startFast() {
        if fastTimer != nil || closed { return }
        fastTimer = repeating(every: 1, startAfter: 0) { [weak self] in self?.tick() } // every second while a session is open
    }

    private func endFast() {
        fastTimer?.cancel()
        fastTimer = nil
        screenOff()
    }

    private func tick() {
        guard let s = session, !closed else { return endFast() }
        do {
            setSession(try call("session_get", ["sessionId": s.id])["session"])
        } catch let e as SmApiError where e.status == 404 {
            setLocal(nil)
            return endFast()
        } catch {}
        guard let now = session, now.open else { return endFast() }
        if now.state == "active" {
            if now.scopes.contains("screen.view") && capabilities.contains("SCREEN_VIEW") { screenOn() } else { screenOff() }
            pollNow()
        } else {
            screenOff()
        }
    }

    // MARK: screen sharing

    private var watching = false
    private var lastFrame: String?
    private var lastScreenCall = Date.distantPast
    private var screenWidth = 320

    // Every 0.25 s while support watches (a picture only when the screen changed); every 2 s otherwise, just to ask
    private func screenOn() {
        if screenTimer != nil || closed { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: .milliseconds(250))
        t.setEventHandler { [weak self] in self?.screenTick() }
        t.resume()
        screenTimer = t
    }

    private func screenOff() {
        screenTimer?.cancel()
        screenTimer = nil
        watching = false
        lastFrame = nil
        screenHost?.status(watching: false, control: false, onStop: {})
    }

    private func screenTick() {
        guard let s = session, let host = screenHost, !closed, s.state == "active", s.scopes.contains("screen.view") else { return }
        if !watching && Date().timeIntervalSince(lastScreenCall) < 2 { return }
        do {
            var body: [String: Any?] = ["sessionId": s.id]
            var hash: String?
            if watching, let f = host.capture(maxWidth: screenWidth) {
                hash = sha256Hex(Data(f.base64.utf8))
                if hash != lastFrame { body["frame"] = f.base64; body["mime"] = f.mime; body["w"] = f.width; body["h"] = f.height }
            }
            lastScreenCall = Date()
            let r = try call("screen", body)
            // The user tapped Stop (or the session ended) while this request was out: keep the banner off
            guard let cur = session, cur.id == s.id, cur.state == "active" else { screenOff(); return }
            if body["frame"] != nil { lastFrame = hash }
            let now = r["watching"]?.bool == true
            let width = r["width"]?.int ?? 320
            if width != screenWidth { lastFrame = nil } // support switched Fast / Sharp
            screenWidth = width
            if now && !watching { lastFrame = nil } // someone opened the viewer: send the screen as it is now
            watching = now
            // Control needs both: the server says so and the user allowed it on this device
            let control = r["control"]?.bool == true && s.scopes.contains("screen.control") && capabilities.contains("SCREEN_CONTROL")
            host.status(watching: now, control: control, onStop: { [weak self] in self?.stop() })
            let inputs = r["inputs"]?.array ?? []
            if control && !inputs.isEmpty {
                q.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in self?.screenTick() } // show the result at once
                for e in inputs {
                    guard let t = e["t"]?.string else { continue }
                    host.play(SmScreenInput(type: t, x: e["x"]?.number, y: e["y"]?.number, dy: e["dy"]?.number, text: e["text"]?.string, key: e["key"]?.string,
                                            x2: e["x2"]?.number, y2: e["y2"]?.number, ms: e["ms"]?.number, hold: e["hold"]?.bool == true))
                }
            }
            if let st = r["state"]?.string, st != "active" { tick() }
        } catch {
            print("Smart Maintenance: screen: \(error)")
        }
    }

    // MARK: commands

    /// Results that never reached the server go first (sent again, never run again), then new commands.
    public func pollCommands(completion: (() -> Void)? = nil) {
        q.async { self.pollNow(); completion?() }
    }

    private func pollNow() {
        guard !closed else { return }
        do {
            try resendUnsent()
            for c in try call("commands", [:])["commands"]?.array ?? [] {
                if let o = c.object { try process(o) }
            }
        } catch {
            print("Smart Maintenance: commands: \(error)")
        }
    }

    private func resendUnsent() throws {
        for j in try store.unsent() {
            if j.state == "running" {
                // The app stopped while it ran: we can't tell whether it was applied
                try store.journalDone(j.id, status: "unknown", code: "INTERRUPTED", result: nil)
                try sendResult(j.id, "unknown", "INTERRUPTED", nil)
            } else {
                try sendResult(j.id, j.status ?? "unknown", j.code, j.result)
            }
        }
    }

    private func sendResult(_ id: String, _ status: String, _ code: String?, _ resultJson: String?) throws {
        var body: [String: Any?] = ["commandId": id, "status": status]
        if let c = code { body["resultCode"] = c }
        if let r = resultJson { body["result"] = try? JSON.parse(r) }
        do {
            _ = try call("command_result", body)
            try store.journalSent(id)
        } catch let e as SmApiError where e.status == 404 || e.status == 409 {
            // The server already has a result or the command is gone; nothing more to send
            try store.journalSent(id)
        } catch {}
    }

    private func process(_ c: [String: JSON]) throws {
        let id = c["commandId"]?.string ?? "", type = c["type"]?.string ?? ""
        if try store.journal(id) != nil { return } // already handled (its result is resent above)
        var check = verifier.check(c, installationId: installationId)
        if check.reason == "UNKNOWN_KEY" || verifier.isEmpty {
            if let keys = try? api.get("keys")["keys"]?.array { // a new key after a rotation
                verifier.load(keys)
                check = verifier.check(c, installationId: installationId)
            }
        }
        let s = session
        var refuse: String? = check.ok ? nil : check.reason
        if refuse == nil, s == nil || s!.state != "active" || s!.id != c["sessionId"]?.string { refuse = "NO_ACTIVE_SESSION" }
        if refuse == nil, !(s!.scopes.contains(scopeOf(type) ?? "-")) { refuse = "NOT_ALLOWED_BY_USER" }
        if refuse == nil, !capabilities.contains(type) { refuse = "NOT_SUPPORTED" }
        guard try store.journalStart(id, type: type) else { return }
        if let r = refuse {
            try store.journalDone(id, status: "failed", code: r, result: nil)
            return try sendResult(id, "failed", r, nil)
        }
        do {
            _ = try call("command_ack", ["commandId": id])
        } catch let e as SmApiError where e.status == 409 || e.status == 404 {
            try store.journalDone(id, status: "failed", code: "NOT_RUNNABLE", result: nil)
            try store.journalSent(id)
            return
        } catch {}
        let params = check.params.mapValues { plain($0) }
        let out = runWithTimeout { self.runCommand(id, type, params) }
        // Database answers keep their full shape (tables, columns, rows); the cells are already cut to 1000 characters
        var resultJson = out.result.map { type.hasPrefix("DB_") ? JSON($0).stringify() : JSON(cleanForSending($0)).stringify() }
        if let rj = resultJson, rj.utf8.count > 60 * 1024 {
            // Too big to send inline: it goes up as an artifact
            if let art = try? upload(id, Data(rj.utf8), "\(type).json") {
                resultJson = JSON(["artifactId": art, "note": "The full result is attached."]).stringify()
            } else {
                resultJson = JSON(["note": "The result was too large to send."]).stringify()
            }
        }
        try store.journalDone(id, status: out.status.rawValue, code: out.code, result: resultJson)
        try sendResult(id, out.status.rawValue, out.code, resultJson)
    }

    /// The app's own code runs on another queue with a 3-minute limit, so a stuck adapter can't block the SDK.
    private func runWithTimeout(_ body: @escaping () -> SmOutcome) -> SmOutcome {
        let done = DispatchSemaphore(value: 0)
        var out: SmOutcome?
        DispatchQueue.global().async {
            out = body()
            done.signal()
        }
        return done.wait(timeout: .now() + 180) == .success ? (out ?? .failed("ERROR")) : .unknown("TIMEOUT")
    }

    private func runCommand(_ id: String, _ type: String, _ params: [String: Any]) -> SmOutcome {
        switch type {
        case "GET_APP_HEALTH":
            return .ok(health())
        case "GET_LOGS":
            let limit = min(500, max(1, (params["limit"] as? Int) ?? 200))
            return .ok(["logs": (try? store.logs(limit: limit, level: params["level"] as? String)) ?? []])
        case "QUERY_LOCAL_DATA":
            return config.localData?.query("\(params["queryId"] ?? "")", params: params) ?? .failed("NOT_SUPPORTED")
        case "CREATE_BACKUP":
            guard let bytes = config.localData?.backup(), !bytes.isEmpty else { return .failed("NO_BACKUP") }
            // The SDK queue is waiting for this command, so uploading from here is safe
            guard let art = try? upload(id, bytes, "backup.db") else { return .failed("UPLOAD_FAILED") }
            return .ok(["artifactId": art, "bytes": bytes.count, "sha256": sha256Hex(bytes)])
        case "RETRY_DOCUMENT":
            let out = config.sync?.retry("\(params["documentRef"] ?? "")", documentType: params["documentType"] as? String) ?? .failed("NOT_SUPPORTED")
            q.async { self.reportSyncNow() }
            return out
        case "EXECUTE_REPAIR":
            return config.localData?.repair("\(params["repairId"] ?? "")", params: params) ?? .failed("NOT_SUPPORTED")
        case "DB_SCHEMA", "DB_ROWS", "DB_SELECT", "DB_WRITE", "DB_EXEC":
            return runDatabase(type, params)
        default:
            return .failed("NOT_SUPPORTED")
        }
    }

    private func runDatabase(_ type: String, _ p: [String: Any]) -> SmOutcome {
        guard let db = config.localData?.database() else { return .failed("NOT_SUPPORTED") }
        if let refused = askFirst(type, p) { return refused }
        func int(_ k: String) -> Int? { (p[k] as? NSNumber)?.intValue ?? (p[k] as? Int) }
        func str(_ k: String) -> String? { p[k].flatMap { $0 is NSNull ? nil : "\($0)" } }
        let table = str("table") ?? ""
        let values = p["values"] as? [String: Any]
        do {
            switch type {
            case "DB_SCHEMA": return .ok(try db.schema())
            case "DB_ROWS":
                if let f = p["filters"] as? [String: Any], let fdb = db as? SmDatabaseFilters {
                    var out = try fdb.rows(table, offset: int("offset") ?? 0, limit: int("limit") ?? 50, search: str("search"), orderBy: str("orderBy"), desc: (p["desc"] as? Bool) == true,
                                           filters: f.mapValues { "\($0)" })
                    out["filtered"] = true
                    return .ok(out)
                }
                return .ok(try db.rows(table, offset: int("offset") ?? 0, limit: int("limit") ?? 50, search: str("search"), orderBy: str("orderBy"), desc: (p["desc"] as? Bool) == true))
            case "DB_SELECT": return .ok(try db.select(str("sql") ?? "", limit: int("limit") ?? 200))
            case "DB_EXEC": return .ok(try db.exec(str("sql") ?? "", limit: int("limit") ?? 200))
            default:
                let op = str("op") ?? ""
                if ["deleteMany", "updateMany", "truncate"].contains(op) {
                    let ids = (p["rowids"] as? [Any])?.compactMap { ($0 as? NSNumber)?.int64Value }
                    return .ok(try db.writeMany(op, table: table, rowids: ids, values: values))
                }
                return .ok(try db.write(op, table: table, rowid: (p["rowid"] as? NSNumber)?.int64Value, values: values))
            }
        } catch let e as SmDatabaseError {
            return .failed(e.code, e.message.map { ["message": String($0.prefix(300))] })
        } catch {
            return .failed("DB_ERROR", ["message": String("\(error)".prefix(300))])
        }
    }

    /// Uploads in parts with a checksum; a part that fails is sent again (the server replaces it).
    private func upload(_ commandId: String, _ bytes: Data, _ name: String) throws -> String {
        let initR = try call("artifact_init", ["commandId": commandId, "bytes": bytes.count, "sha256": sha256Hex(bytes), "name": name])
        guard let artifactId = initR["artifactId"]?.string, let part = initR["partBytes"]?.int, let parts = initR["parts"]?.int else {
            throw SmApiError(status: 0, code: "BAD_ANSWER", message: "artifact_init", retryable: false, retryAfter: nil)
        }
        for i in 0..<parts {
            let chunk = bytes.subdata(in: (i * part)..<min(bytes.count, (i + 1) * part))
            var attempt = 0
            while true {
                do {
                    _ = try call("artifact_part", ["artifactId": artifactId, "index": i, "data": chunk.base64EncodedString()])
                    break
                } catch let e as SmApiError where e.retryable && attempt < 3 {
                    Thread.sleep(forTimeInterval: Double(1 << attempt))
                    attempt += 1
                }
            }
        }
        _ = try call("artifact_complete", ["artifactId": artifactId])
        return artifactId
    }
}

/// JSON → plain Swift values for the app's adapters.
func plain(_ j: JSON) -> Any {
    switch j {
    case .null: return NSNull()
    case .bool(let b): return b
    case .int(let i): return Int(i)
    case .double(let d): return d
    case .string(let s): return s
    case .array(let a): return a.map(plain)
    case .object(let o): return o.mapValues(plain)
    }
}

#if canImport(MetricKit) && os(iOS)
/// Last session's crashes, delivered by iOS on the next launch, are reported as crash events.
@available(iOS 14.0, *)
private final class CrashReports: NSObject, MXMetricManagerSubscriber {
    weak var sm: SmartMaintenance?

    init(_ sm: SmartMaintenance) { self.sm = sm }

    func didReceive(_ payloads: [MXMetricPayload]) {}

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                let reason = [c.exceptionType.map { "exception \($0)" }, c.signal.map { "signal \($0)" }, c.terminationReason]
                    .compactMap { $0 }.joined(separator: ", ")
                sm?.track("crash", message: "The app crashed (\(reason.isEmpty ? "no details" : reason))",
                          stack: String(data: c.callStackTree.jsonRepresentation(), encoding: .utf8),
                          operation: "uncaught", severity: "fatal",
                          context: ["appVersion": c.applicationVersion, "source": "MetricKit"], at: p.timeStampEnd)
            }
        }
    }
}
#endif
