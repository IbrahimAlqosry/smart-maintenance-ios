// Public types: configuration, the adapters an app implements, and what the SDK reports.
import Foundation

public let smSdkVersion = "0.4.0"

/// Commands this SDK knows, with the scope the user must allow for each (same table as the server).
public let smCommandScopes: [(command: String, scope: String)] = [
    ("GET_APP_HEALTH", "health.read"),
    ("GET_LOGS", "logs.read"),
    ("QUERY_LOCAL_DATA", "db.read"),
    ("CREATE_BACKUP", "backup.create"),
    ("RETRY_DOCUMENT", "sync.retry"),
    ("EXECUTE_REPAIR", "repair.execute"),
    ("DB_SCHEMA", "db.read"),
    ("DB_ROWS", "db.read"),
    ("DB_SELECT", "db.read"),
    ("DB_WRITE", "db.write"),
    ("DB_EXEC", "db.write"),
]

/// Screen sharing, offered while a `SmScreenHost` is set (`SmScreenUIKit.install()` on iPhone and iPad): support sees
/// this app, and with control taps and types in it.
public let smScreenScopes: [(command: String, scope: String)] = [
    ("SCREEN_VIEW", "screen.view"),
    ("SCREEN_CONTROL", "screen.control"),
]

func scopeOf(_ command: String) -> String? {
    (smCommandScopes + smScreenScopes).first { $0.command == command }?.scope
}

/// One picture of the app: PNG or JPEG bytes in base64, already with password fields and private views painted black.
public struct SmFrame {
    public let base64: String
    public let mime: String
    public let width: Int
    public let height: Int
    public init(base64: String, mime: String, width: Int, height: Int) {
        self.base64 = base64; self.mime = mime; self.width = width; self.height = height
    }
}

/// One input from support. `type` is tap / long_press (x, y), scroll (x, y, dy), text (text) or key (key: back, enter,
/// backspace). x, y and dy are fractions of the picture (0...1; dy -1...1, positive drags down).
public struct SmScreenInput {
    public let type: String
    public let x: Double?
    public let y: Double?
    public let dy: Double?
    public let text: String?
    public let key: String?
    /// swipe: where the drag ends (fractions of the screen), how long it takes, and whether it starts with press-and-hold
    public let x2: Double?
    public let y2: Double?
    public let ms: Double?
    public let hold: Bool
    public init(type: String, x: Double? = nil, y: Double? = nil, dy: Double? = nil, text: String? = nil, key: String? = nil,
                x2: Double? = nil, y2: Double? = nil, ms: Double? = nil, hold: Bool = false) {
        self.type = type; self.x = x; self.y = y; self.dy = dy; self.text = text; self.key = key
        self.x2 = x2; self.y2 = y2; self.ms = ms; self.hold = hold
    }
}

/// What the platform does for screen sharing. The SDK calls it on its own queue, about once a second while support
/// watches; implementations hop to the main thread themselves.
public protocol SmScreenHost: AnyObject {
    /// A picture of the app as it is now, at most `maxWidth` pixels wide (support picks Fast, 320, or Sharp, 540;
    /// smaller is quicker), or nil if there is nothing to show.
    func capture(maxWidth: Int) -> SmFrame?
    /// Plays one input from support. Never type into a password field.
    func play(_ input: SmScreenInput)
    /// Show (or hide) the "Support can see this app" banner with a Stop button that calls `onStop`.
    func status(watching: Bool, control: Bool, onStop: @escaping () -> Void)
    /// Asks the user about `change` over the app and waits up to `timeout` seconds: true allow, false refuse, nil no
    /// answer or can't ask. Called on the SDK's background queue.
    func ask(_ change: SmChange, timeout: TimeInterval) -> Bool?
}

public extension SmScreenHost {
    func ask(_ change: SmChange, timeout: TimeInterval) -> Bool? { nil }
}

/// A change to the app's data that support wants to make. The user is asked before it runs; nothing changes unless they allow it.
public struct SmChange {
    /// DB_WRITE or DB_EXEC.
    public let type: String
    /// update, insert, delete, updateMany, deleteMany or truncate (DB_WRITE).
    public let op: String?
    public let table: String?
    /// How many rows (many-row changes).
    public let count: Int?
    /// The SQL (DB_EXEC).
    public let sql: String?

    /// What the change does, in words.
    public var text: String {
        let t = table ?? ""
        switch op {
        case "update": return "Change a row in \(t)"
        case "insert": return "Add a row to \(t)"
        case "delete": return "Delete a row from \(t)"
        case "updateMany": return "Change \(count ?? 0) rows in \(t)"
        case "deleteMany": return "Delete \(count ?? 0) rows from \(t)"
        case "truncate": return "Delete every row of \(t)"
        default: return "Run this database command:"
        }
    }
}

/// A database that also filters by single columns (the filter box under each column name). SmSqliteDatabase does.
public protocol SmDatabaseFilters: AnyObject {
    func rows(_ table: String, offset: Int, limit: Int, search: String?, orderBy: String?, desc: Bool, filters: [String: String]) throws -> [String: Any]
}

/// What the user can allow, with the words shown in the "Get help" screen.
public let smScopeText: [String: String] = [
    "health.read": "See the app’s health (version, storage, queue)",
    "logs.read": "Read the app’s recent logs",
    "db.read": "Look at this app’s data on this device (read-only)",
    "db.write": "Change data in this app for me (a backup is taken first)",
    "backup.create": "Take a backup of the local data",
    "sync.retry": "Send stuck documents again",
    "repair.execute": "Run an approved repair",
    "screen.view": "See this app’s screen (passwords stay hidden)",
    "screen.control": "Tap and type in this app for me",
]

public struct SmConfig {
    /// `https://qosristudio-site.vercel.app/api/sm`
    public var baseUrl: String
    /// ios, android, web, windows, macos, linux, server
    public var platform: String
    /// online, offline or hybrid
    public var mode: String
    public var version: String?
    public var build: String?
    /// Gets an enrolment token (`smb_…`) from YOUR backend, after the user signed in, and calls `done` with it — or
    /// with nil when not signed in yet: the SDK keeps queueing locally and asks again later.
    public var enrol: (_ done: @escaping (String?) -> Void) -> Void
    /// Commands this build can run. Add QUERY_LOCAL_DATA, CREATE_BACKUP or EXECUTE_REPAIR only with a `localData`
    /// adapter, and RETRY_DOCUMENT only with a `sync` adapter.
    public var capabilities: [String]
    public var localData: SmLocalDataAdapter?
    public var sync: SmSyncAdapter?
    /// Extra health facts for GET_APP_HEALTH and the heartbeat (no personal data).
    public var health: (() -> [String: Any])?
    /// The queue's size limit. When full, the least important events are dropped first (and counted).
    public var queueBytes: Int
    /// Report uncaught Objective-C exceptions, and (iOS 14+) last session's crashes from MetricKit.
    public var captureCrashes: Bool
    /// A name support recognises for this device, like "Front desk iPad". iOS doesn't give apps the name the user
    /// gave the device (iOS 16 and later only say "iPhone"), so pass one if your app has it.
    public var deviceName: String?
    /// Your own serial number or asset tag for this device, shown in Care. iOS doesn't give apps the hardware serial,
    /// so pass it when your app knows it: from device management (MDM), or a terminal vendor's SDK.
    public var serial: String?
    /// Optional: anything more support should see about this device, like `["branch": "Aden"]`. Up to 12 short texts.
    /// Never secrets: keys that look like them are dropped.
    public var deviceDetails: [String: String]?

    public init(
        baseUrl: String,
        platform: String = "ios",
        mode: String = "online",
        version: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        build: String? = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
        capabilities: [String] = ["GET_APP_HEALTH", "GET_LOGS"],
        localData: SmLocalDataAdapter? = nil,
        sync: SmSyncAdapter? = nil,
        health: (() -> [String: Any])? = nil,
        queueBytes: Int = 20 * 1024 * 1024,
        captureCrashes: Bool = true,
        deviceName: String? = nil,
        serial: String? = nil,
        deviceDetails: [String: String]? = nil,
        enrol: @escaping (_ done: @escaping (String?) -> Void) -> Void
    ) {
        self.baseUrl = baseUrl
        self.platform = platform
        self.mode = mode
        self.version = version
        self.build = build
        self.enrol = enrol
        self.capabilities = capabilities
        self.localData = localData
        self.sync = sync
        self.health = health
        self.queueBytes = queueBytes
        self.captureCrashes = captureCrashes
        self.deviceName = deviceName
        self.serial = serial
        self.deviceDetails = deviceDetails
    }
}

/// How a command went. `unknown` = the app was interrupted after a change and can't tell whether it was applied.
public enum SmStatus: String { case succeeded, failed, unknown }

public struct SmOutcome {
    public let status: SmStatus
    public let code: String?
    /// JSON-encodable, up to 64 KB.
    public let result: Any?

    public init(_ status: SmStatus, code: String? = nil, result: Any? = nil) {
        self.status = status
        self.code = code
        self.result = result
    }

    public static func ok(_ result: Any? = nil) -> SmOutcome { SmOutcome(.succeeded, result: result) }
    public static func failed(_ code: String, _ result: Any? = nil) -> SmOutcome { SmOutcome(.failed, code: code, result: result) }
    public static func unknown(_ code: String) -> SmOutcome { SmOutcome(.unknown, code: code) }
}

/// Read-only checks, backups and repairs on the app's own local data. The app decides what each id means.
/// Called on a background queue; may block (up to 3 minutes).
public protocol SmLocalDataAdapter: AnyObject {
    /// QUERY_LOCAL_DATA: one of the app's own, pre-approved read-only queries. Counts and references, never content.
    func query(_ queryId: String, params: [String: Any]) -> SmOutcome
    /// CREATE_BACKUP: a consistent copy of the local database, up to 20 MB.
    func backup() -> Data?
    /// EXECUTE_REPAIR: a repair the app ships with. Take a backup and check before and after; refuse unknown ids.
    func repair(_ repairId: String, params: [String: Any]) -> SmOutcome
    /// The App database tab (DB_SCHEMA, DB_ROWS, DB_SELECT, DB_WRITE, DB_EXEC): usually `SmSqliteDatabase(path:)`.
    func database() -> SmDatabase?
}

/// The App database tab in QosriStudio Care. Every function throws `SmDatabaseError` with a code support sees.
public protocol SmDatabase: AnyObject {
    /// {tables: [{name, columns: [{name, type, pk, notNull}], rows, rowid}]}
    func schema() throws -> [String: Any]
    /// A page of rows; each row starts with its rowid. {table, columns, rows, total, offset, truncated?}
    func rows(_ table: String, offset: Int, limit: Int, search: String?, orderBy: String?, desc: Bool) throws -> [String: Any]
    /// One read-only query. {columns, rows, total, truncated?}
    func select(_ sql: String, limit: Int) throws -> [String: Any]
    /// One change (update, insert or delete) with the row before and after.
    func write(_ op: String, table: String, rowid: Int64?, values: [String: Any]?) throws -> [String: Any]
    /// Many rows: deleteMany or updateMany (rowids, up to 500), or truncate (every row). {op, table, changed, rows?}
    func writeMany(_ op: String, table: String, rowids: [Int64]?, values: [String: Any]?) throws -> [String: Any]
    /// DB_EXEC: one SQL statement of any kind. {columns, rows, total, changed?}
    func exec(_ sql: String, limit: Int) throws -> [String: Any]
    /// Whether `exec` and `writeMany` work (DB_EXEC is only offered then).
    var canAdmin: Bool { get }
}

public extension SmDatabase {
    func writeMany(_ op: String, table: String, rowids: [Int64]?, values: [String: Any]?) throws -> [String: Any] { throw SmDatabaseError("NOT_SUPPORTED") }
    func exec(_ sql: String, limit: Int) throws -> [String: Any] { throw SmDatabaseError("NOT_SUPPORTED") }
    var canAdmin: Bool { false }
}

/// A database command that can't run: `code` is NO_SUCH_TABLE, NO_SUCH_COLUMN, NO_SUCH_ROW, READ_ONLY, BAD_OP, BAD_SQL
/// or DB_ERROR (with SQLite's message).
public struct SmDatabaseError: Error {
    public let code: String
    public let message: String?
    public init(_ code: String, message: String? = nil) { self.code = code; self.message = message }
}

public extension SmLocalDataAdapter {
    func query(_ queryId: String, params: [String: Any]) -> SmOutcome { .failed("NOT_SUPPORTED") }
    func backup() -> Data? { nil }
    func repair(_ repairId: String, params: [String: Any]) -> SmOutcome { .failed("NOT_SUPPORTED") }
    func database() -> SmDatabase? { nil }
}

/// The app's sync engine stays the owner of its documents.
public protocol SmSyncAdapter: AnyObject {
    /// Every failed document now (`complete: true`), references and error codes only.
    func report() -> SmSyncReport
    /// RETRY_DOCUMENT: send it again with the document's own fixed idempotency key.
    func retry(_ documentRef: String, documentType: String?) -> SmOutcome
}

public struct SmSyncReport {
    public var pendingCount: Int
    public var failedCount: Int
    public var lastSuccessAt: Date?
    public var documents: [SmSyncDocument]
    public var complete: Bool

    public init(pendingCount: Int, failedCount: Int, lastSuccessAt: Date? = nil, documents: [SmSyncDocument] = [], complete: Bool = true) {
        self.pendingCount = pendingCount
        self.failedCount = failedCount
        self.lastSuccessAt = lastSuccessAt
        self.documents = documents
        self.complete = complete
    }

    var json: [String: Any] {
        var m: [String: Any] = ["pendingCount": pendingCount, "failedCount": failedCount, "complete": complete,
                                "documents": documents.map { $0.json }]
        if let d = lastSuccessAt { m["lastSuccessAt"] = isoString(d) }
        return m
    }
}

public struct SmSyncDocument {
    public var ref: String
    public var type: String?
    public var errorCode: String?
    public var message: String?
    public var dependsOn: [String]

    public init(ref: String, type: String? = nil, errorCode: String? = nil, message: String? = nil, dependsOn: [String] = []) {
        self.ref = ref
        self.type = type
        self.errorCode = errorCode
        self.message = message
        self.dependsOn = dependsOn
    }

    var json: [String: Any?] {
        var m: [String: Any?] = ["ref": ref, "type": type, "errorCode": errorCode, "message": message]
        if !dependsOn.isEmpty { m["dependsOn"] = dependsOn }
        return m
    }
}

/// The state of a help session, as the "Get help" screen shows it.
public struct SmSession: Equatable {
    public let id: String
    /// requested, claimed, active, revoked, closed, expired
    public var state: String
    public var scopes: [String]
    public var minutes: Int
    public var code: String?
    public var codeExpiresAt: Date?
    public var expiresAt: Date?
    public var operatorName: String?

    public var open: Bool { state == "requested" || state == "claimed" || state == "active" }
}
