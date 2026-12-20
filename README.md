# Smart Maintenance for iOS (Swift)

Error reporting, an offline queue, and consented remote help for **QosriStudio Care** (Smart Maintenance), for native
iOS apps (Swift, SwiftUI or UIKit). It speaks the same protocol as the Flutter, Android, web and .NET SDKs.

- **Never slows the app**: every call returns at once; sending happens on one background queue with backoff.
- **Works offline**: events wait in a local SQLite queue (20 MB by default, least important dropped first).
- **Private by default**: secret-looking keys and values are removed before sending; the token lives in the Keychain
  (this device only, never synced).
- **Which device and who**: the device (name, maker, model, system, your serial or asset tag) and the signed-in user go with each
  error, so support knows which device and who; optional extra details for both.
- **Safe remote help**: support can only act inside a session the user started and allowed. Every command is signed
  (Ed25519, checked with CryptoKit), checked against this installation, its expiry and the scopes the user ticked, and
  journaled so it never runs twice.

iOS 14 / macOS 11 or newer. No third-party dependencies on Apple platforms.

## Contents

- [Install](#install)
- [Start it](#start-it)
- [Send the device data and the signed-in user](#send-the-device-data-and-the-signed-in-user)
- [The customer code: from your backend](#the-customer-code-from-your-backend)
- [Report](#report)
- [Remote help: how a session works](#remote-help-how-a-session-works)
- [Get help: the ready-made screen](#get-help-the-ready-made-screen)
- [Get help: your own screen](#get-help-your-own-screen)
- [Let support open your database (DB Studio)](#let-support-open-your-database-db-studio)
- [Live tables: browse, query and change the app's data](#live-tables-browse-query-and-change-the-apps-data)
- [Let support see and use the app's screen](#let-support-see-and-use-the-apps-screen)
- [Repairs (approved by a second admin)](#repairs-approved-by-a-second-admin)
- [Stuck documents (offline sync)](#stuck-documents-offline-sync)
- [App health](#app-health)
- [All options](#all-options)
- [Sign-out, kill switch and privacy](#sign-out-kill-switch-and-privacy)
- [Tests](#tests)

## Install

Swift Package Manager. In Xcode: **File → Add Package Dependencies…**, enter
`https://github.com/IbrahimAlqosry/smart-maintenance-ios`, choose **Up to Next Major Version** from `0.3.3`, and add the
`SmartMaintenance` library to your app target. In a `Package.swift`:

```swift
.package(url: "https://github.com/IbrahimAlqosry/smart-maintenance-ios", from: "0.4.0"),
// and in the target: .product(name: "SmartMaintenance", package: "smart-maintenance-ios")
```

## Start it

```swift
import SmartMaintenance

@main
struct MyApp: App {
    init() {
        SmartMaintenance.start(SmConfig(baseUrl: "https://qosristudio-site.vercel.app/api/sm") { done in
            // Ask YOUR backend for an enrolment token for the signed-in customer; nil until the user signs in.
            MyBackend.smartMaintenanceToken { token in done(token) }
        })
    }
    var body: some Scene { WindowGroup { ContentView() } }
}
```

`version` and `build` default to the app's `CFBundleShortVersionString` and `CFBundleVersion`.

## Send the device data and the signed-in user

Care shows support **which device** and **who** each error came from. Part of it the SDK reads by itself; the rest you
add.

| Field | Where it comes from |
|---|---|
| `name` | Yours on iOS: apps don't get the name the user gave the device, so pass `deviceName`. On macOS the computer's name is sent. |
| `manufacturer`, `model` | Automatic: Apple and the model identifier (iPhone15,2, iPad13,1…). |
| `os`, `osVersion` | Automatic: iOS 17.5, macOS 14.4… |
| `serial` | Yours: iOS doesn't give apps the serial, so pass your asset tag or the serial from your device management. |
| `details` | Yours, optional: anything else support should see (branch, counter, store…). |
| user `id`, `name`, `details` | Yours: call `setUser` after sign-in, `clearUser` on sign-out. |

A complete example:

```swift
let managed = UserDefaults.standard.dictionary(forKey: "com.apple.configuration.managed") // from your MDM, if any

SmartMaintenance.start(SmConfig(
    baseUrl: "https://qosristudio-site.vercel.app/api/sm",
    deviceName: managed?["device_name"] as? String ?? "Front desk iPad", // optional
    serial: managed?["asset_tag"] as? String,                            // optional
    deviceDetails: ["branch": "Aden", "counter": "3"]                    // optional
) { done in
    MyBackend.smartMaintenanceToken { token in done(token) }
})

// After sign-in (and when someone else signs in on a shared device)
SmartMaintenance.setUser(user.id, name: user.fullName, details: ["role": user.role])

// On sign-out
SmartMaintenance.clearUser()
```

**Where to get a serial or asset tag.** On managed devices, the device management can send it as managed app
configuration (read above from `com.apple.configuration.managed`; the keys are the ones you set there). Otherwise your
backend may know which device this is, or the app saves it once in a setup screen. Leave `serial` out if you have
none.

**When it's sent.** The device goes with enrolment and every heartbeat (every 5 minutes), so Care always has the
latest. It's read once when the SDK starts: to change the name, serial or details, start the SDK again with the new
config. The user can change any time; `setUser` and `clearUser` send it at once and every error after that carries it.

**What support sees.** On the installation, on each error of an incident (with how many users it hit), in the session
header and in the bug text sent to Work, for example:

```
Mona Adel (42) · role: Cashier
Front desk tablet · Samsung SM-T505 · Android 14 · serial POS-00417 · branch: Aden, counter: 3
```

Each error keeps the user who was signed in when it happened, so a shared device that changes hands stays clear.

**Limits.** Each text is cut at 80 characters (details: keys 40, values 120), at most 12 details each. Never put
secrets in them: keys that look like secrets (`password`, `token`, `apiKey`…) are dropped, and numbers that look like
card numbers are hidden.

## The customer code: from your backend

The app never sends the customer code itself, and the app key (`smk_…`) never goes in the app. Your **backend**, which
knows who signed in, asks for a 15-minute enrolment token for that user's customer and gives it to the app. So a
user can't pose as another customer, and the key can't be read out of the app.

```
App (user signed in) ──► your backend: "a Care token, please"
your backend ──────────► POST {baseUrl}/enroll_token
                         X-SM-App-Key: smk_…
                         {"tenantCode": "ACME", "tenantName": "Acme Trading"}
                ◄──────── {"token": "smb_…", "expiresInSeconds": 900}
App ◄──── "smb_…"        (your enrol callback returns it; the SDK registers once and then
                          renews its own 30-day token, so this happens again only after a sign-out)
```

- **`tenantCode`**: the customer, 2–40 capital letters, digits or `_`, starting with a letter (`ACME`, `CAIRO_BRANCH_2`).
  Take it from your own sign-in (the user's company), never from the request.
- **`tenantName`** (optional): shown in QosriStudio.
- The customer must exist: add it in QosriStudio (**Care → Customers**) with that code, or switch on **"Customers come
  from this app too"** for the app, and the first token for a new code adds it (named `tenantName`). Otherwise
  the answer is 404, so a typo never makes a stray customer.

**Node:**
```js
app.post('/support/sm-enroll', requireLogin, async (req, res) => {
  const r = await fetch('https://qosristudio-site.vercel.app/api/sm/enroll_token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', 'X-SM-App-Key': process.env.SM_APP_KEY },
    body: JSON.stringify({ tenantCode: req.user.customerCode, tenantName: req.user.customerName }),
  })
  res.status(r.status).json(await r.json())
})
```

**ASP.NET Core:**
```csharp
app.MapPost("/support/sm-enroll", async (HttpContext ctx, IHttpClientFactory http) => {
    var code = ctx.User.FindFirst("customer_code")!.Value;   // from YOUR sign-in, not from the request
    var req = new HttpRequestMessage(HttpMethod.Post, "https://qosristudio-site.vercel.app/api/sm/enroll_token") {
        Content = JsonContent.Create(new { tenantCode = code, tenantName = ctx.User.FindFirst("customer_name")?.Value })
    };
    req.Headers.Add("X-SM-App-Key", builder.Configuration["SM_APP_KEY"]);
    var res = await http.CreateClient().SendAsync(req);
    return Results.Content(await res.Content.ReadAsStringAsync(), "application/json", statusCode: (int)res.StatusCode);
}).RequireAuthorization();
```

## Report

```swift
do { try postInvoice() } catch {
    SmartMaintenance.capture(error, module: "sales", operation: "post_invoice", businessImpact: "blocking")
}

SmartMaintenance.trackBusinessEvent("post_invoice", errorCode: "TAX_RATE_MISSING", message: "The tax office rejected it")

SmartMaintenance.log("Sync started") // stays on the device; support reads it only with the user's consent
```

**Steps before an error.** Log lines are steps; add your own with `SmartMaintenance.step("Opened invoices", type: "screen")`
or `SmartMaintenance.step("Post invoice", type: "tap")`. The last 50 go with each error and crash, and Care shows them as
"Steps before the error". Steps stay in memory and only leave the device with an error.

Crashes: uncaught Objective-C exceptions are written before the app closes, and on iOS 14+ the crashes iOS reports
through MetricKit (including Swift runtime crashes) are sent as crash events on a later launch.

## Remote help: how a session works

Support can only look at or act on the app inside a **help session the user starts**:

1. **The user** taps your "Get help" button, ticks what support may do, picks how long (15, 30 or 60 minutes by
   default), and gets an **8-digit code** (it works once, for 10 minutes).
2. **Support**, in QosriStudio: **Care → Session → Help a user**, types the code and clicks **Take the session**
   (two-step sign-in is required).
3. **The user** sees who it is ("Mona from support asks to: …") and taps **Allow**. They can untick items first.
4. **Support** runs commands under **Commands**: only what the user allowed and your app supports. Each command is
   signed (Ed25519) and checked on the device (signature, this installation, expiry, what was allowed), and written to
   a local journal before it runs, so it never runs twice. Answers show under the command; backups show with
   **Open in DB Studio** and **Download**.
5. Either side ends it: the user taps **Stop** (always visible), support clicks **End session**, or the time runs out.

| The user allows | Command in QosriStudio | Who can run it | What your app adds |
|---|---|---|---|
| See the app's health (`health.read`) | `GET_APP_HEALTH` | any team member | nothing; add your own facts with `health` |
| Read the app's recent logs (`logs.read`) | `GET_LOGS` | any team member | nothing; lines come from `log(...)` |
| Run approved read-only checks on local data (`db.read`) | `QUERY_LOCAL_DATA` | any team member | `query` in a local data adapter |
| Take a backup of the local data (`backup.create`) | `CREATE_BACKUP` | team admins | `backup` in a local data adapter |
| Look at this app's data on this device (`db.read`) | `DB_SCHEMA`, `DB_ROWS`, `DB_SELECT` | members with **Browse** / **Run queries** | `database()` in a local data adapter |
| Change data in this app for me (`db.write`) | `DB_WRITE`, `DB_EXEC` | team admins with **Edit and add rows** / **Delete rows** / **Run any SQL and change tables** | `database()` (a backup is taken first) |
| Send stuck documents again (`sync.retry`) | `RETRY_DOCUMENT` | team admins | a sync adapter |
| Run an approved repair (`repair.execute`) | `EXECUTE_REPAIR` | team admins, **approved by a second admin** | `repair` in a local data adapter |
| See this app's screen (`screen.view`) | `SCREEN_VIEW` (the viewer in the session) | any team member | `SmScreenUIKit.install()` |
| Tap and type in this app (`screen.control`) | `SCREEN_CONTROL` | team admins | `SmScreenUIKit.install()` |

List every command your build supports in `capabilities`. The server never sends a command that isn't listed, and the
"Get help" screen only offers what your app supports (health and logs are ticked by default; the user ticks the rest).

**Limits:** a command expires 10 minutes after it's sent; its parameters are up to 4 KB and its answer up to 64 KB; a
backup is up to 20 MB, uploaded in parts with a SHA-256 checksum, encrypted at rest and kept 7 days. Opening or
downloading a backup needs two-step sign-in and is written to the audit log.

## Get help: the ready-made screen

```swift
Button("Get help") { showHelp = true }
    .sheet(isPresented: $showHelp) { SmHelpView() }             // SmHelpView(minutes: [10, 30]) for other times
```

UIKit: `present(SmartMaintenance.helpViewController(), animated: true)`.

The screen lets the user tick what support may do and for how long, shows the code, asks before support starts, and
keeps a **Stop** button visible the whole time.

## Get help: your own screen

```swift
guard let sm = SmartMaintenance.shared else { return }
let listener = sm.addSessionListener { s in
    // nil, or s.state: requested (show s.code) → claimed (s.operatorName asks; show Allow) → active (until s.expiresAt)
    // → revoked / closed / expired. Called on a background queue: hop to the main queue for UI.
    DispatchQueue.main.async { render(s) }
}
sm.requestHelp(scopes: ["health.read", "logs.read", "backup.create"], minutes: 30) { result in /* show the code */ }
sm.allow()                                    // the user taps Allow; sm.allow(scopes: ["health.read"]) allows fewer
sm.stop()                                     // the user taps Stop (keep it visible)
sm.removeSessionListener(listener)
```

## Let support open your database (DB Studio)

If the app keeps its data in SQLite (GRDB, SQLite.swift, Core Data's SQLite store…), give support a **read-only copy**
in a session the user allowed. `SmSqliteBackup` makes it with SQLite's backup API (safe while the app writes); add your
approved checks next to it:

```swift
final class ShopData: SmLocalDataAdapter {
    let path: String
    init(path: String) { self.path = path }

    /// CREATE_BACKUP: a consistent copy (up to 20 MB).
    func backup() -> Data? { SmSqliteBackup(path: path).backup() }

    /// QUERY_LOCAL_DATA: only the checks you list here. Counts and references, never customer content.
    func query(_ queryId: String, params: [String: Any]) -> SmOutcome {
        switch queryId {
        case "unsent_invoices":
            let refs = Shop.db.unsentInvoiceRefs()                  // your own read-only query
            return .ok(["count": refs.count, "refs": refs])
        default:
            return .failed("UNKNOWN_QUERY")
        }
    }
}

SmartMaintenance.start(SmConfig(
    baseUrl: "https://qosristudio-site.vercel.app/api/sm",
    capabilities: ["GET_APP_HEALTH", "GET_LOGS", "QUERY_LOCAL_DATA", "CREATE_BACKUP"],
    localData: ShopData(path: Shop.databasePath)
) { done in MyBackend.smartMaintenanceToken { done($0) } })
```

Then in a session: the user ticks **Take a backup of the local data**; an admin runs **Create a backup** and clicks
**Open in DB Studio**: the copy opens read-only on the admin's PC. For **Read local data**, support types the check's id
as parameters, like `{"queryId": "unsent_invoices"}`. Adapter methods run on a background queue and may block.

## Live tables: browse, query and change the app's data

With an SQLite file, support can also work on the data **live** in the session's **App database** card, without a
copy: see the tables and rows, search, and run queries. When the user also ticks **Change data in this app for me**,
support can edit, add and delete rows, change many rows at once, empty a table, run any SQL (INSERT, UPDATE, DELETE,
CREATE, ALTER, DROP…) and change the table structure. Every change needs a backup in the same session first, runs in a
transaction, and is written to the team's audit log.

```swift
SmartMaintenance.start(SmConfig(
    baseUrl: "https://qosristudio-site.vercel.app/api/sm",
    capabilities: ["GET_APP_HEALTH", "GET_LOGS", "CREATE_BACKUP",
                   "DB_SCHEMA", "DB_ROWS", "DB_SELECT",   // look (read-only)
                   "DB_WRITE", "DB_EXEC"],                 // change: leave these out for a read-only app
    localData: SmSqliteBackup(path: Shop.databasePath)     // gives both the backup and database()
) { done in MyBackend.smartMaintenanceToken { done($0) } })
```

With your own adapter, return `SmSqliteDatabase(path: path)` from `func database() -> SmDatabase?`. Reads use a
read-only connection; changes use their own connection, wait up to 3 s while the app is writing, and are checked
against the table's real columns. Long text is cut to 1,000 characters and blobs are described, never sent; an answer
stays under 64 KB. Another storage (Realm, your own files) can implement `SmDatabase` itself.

## Support asks before changing data

Every change support sends to your app's data is shown to the user first ("Support wants to change data in this app",
**Allow this change** / **Don’t allow**) and runs only if they allow it; no answer in 2 minutes counts as no. With
`SmScreenUIKit` installed this needs no code. To ask in your own way: `SmartMaintenance.shared.approveChange = { change in … }`
(called on the SDK's background queue; return true to allow). Without either, changes are refused (`NEEDS_APPROVAL`).

While support helps, `updateScopes([...])` turns permissions on or off; turning off `screen.view` stops sharing at once.
`SmSqliteDatabase` also filters rows by column (the filter box under each column name, `SmDatabaseFilters`).

## Let support see and use the app's screen

In a help session, support can watch your app's screen in QosriStudio and, if the user allows it, tap, scroll and
type in it. List the two capabilities and install the UIKit part once after starting:

```swift
capabilities: ["GET_APP_HEALTH", "GET_LOGS", "SCREEN_VIEW", "SCREEN_CONTROL"],
// after SmartMaintenance.start(...)
SmScreenUIKit.install()
```

Hide anything else support shouldn't see; it shows black in their picture:

```swift
SmScreenUIKit.mask(cardNumberLabel)
```

**What the user sees:** "See this app's screen" and "Tap and type in this app for me" in the Get help screen (not
ticked by default). While support watches, a red banner at the bottom says "Support can see this app" (or "…and
control this app") with **Stop**. Support sees the banner in the picture too.

**What support sees:** **Care → Session → The app's screen → Watch the screen**, with click = tap, the mouse wheel,
a text box, Backspace, Enter and Back.

**How it works on iOS:** the picture is the app's key window. iOS has no public way to fake a touch, so a tap does
what the thing under it does when tapped: a button's action, a switch, a table or collection row's selection, focus
for a text field, or the accessibility action (how VoiceOver activates SwiftUI views). Long press isn't available.
Scroll moves the scroll view under the point; Back pops the navigation stack or closes what's presented. Typing goes
into the focused field, never a secure one.

**Privacy and limits:**
- Only your app is captured, never other apps, the keyboard or the system's own screens.
- Password fields and the views you mask are painted black before the picture leaves the device. Support can't type
  into a password field.
- Pictures are sent only while support has the viewer open, and only when the screen changed (up to about four a second, at
  320 px wide, or 540 px when support picks Sharp). The server keeps only the newest one, not recorded, and deletes it when the session ends.
- Control needs the user's `screen.control`, a team admin with two-step sign-in, and is written to the audit log (what
  kind of input, never the text typed).

## Repairs (approved by a second admin)

A repair can change business data, so a **second admin approves it** in QosriStudio before the device gets it, and the
user must have ticked **Run an approved repair**. Ship each repair with the app and refuse unknown ids:

```swift
func repair(_ repairId: String, params: [String: Any]) -> SmOutcome {
    guard repairId == "FIX_NEGATIVE_STOCK" else { return .failed("UNKNOWN_REPAIR") }
    let fixed = Shop.db.setNegativeStockToZero()
    return .ok(["fixed": fixed])
}
```

Add `"EXECUTE_REPAIR"` to `capabilities`. Support sends `{"repairId": "FIX_NEGATIVE_STOCK"}`. If the app can't tell
whether a change was applied (it was interrupted), answer `.unknown("INTERRUPTED")`.

## Stuck documents (offline sync)

If your app saves documents offline and sends them later, Care's **Sync** tab shows the ones that failed, and support
can send one again (**Send stuck documents again**). Your sync engine stays in charge:

```swift
final class InvoiceSync: SmSyncAdapter {
    func report() -> SmSyncReport {
        let failed = Outbox.shared.failed()
        return SmSyncReport(
            pendingCount: Outbox.shared.pendingCount(),
            failedCount: failed.count,
            lastSuccessAt: Outbox.shared.lastSuccessAt,
            documents: failed.map { SmSyncDocument(ref: $0.ref, type: "invoice", errorCode: $0.errorCode, dependsOn: $0.dependsOn) }
        )
    }

    /// RETRY_DOCUMENT: send it again with the document's own fixed idempotency key, so it can't be posted twice.
    func retry(_ documentRef: String, documentType: String?) -> SmOutcome {
        switch Outbox.shared.send(documentRef) {
        case .sent: return .ok()
        case .rejected: return .failed("REJECTED")
        case .noAnswer: return .unknown("NO_ANSWER")           // it may have arrived: check before trying again
        }
    }
}

SmConfig(baseUrl: …, capabilities: [/* … */ "RETRY_DOCUMENT"], sync: InvoiceSync()) { done in … }
```

The report goes with every heartbeat; call `SmartMaintenance.shared?.reportSync()` after each sync run so Care is up to
date. A document whose `dependsOn` documents still fail can't be retried before them.

## App health

`GET_APP_HEALTH` sends the app version, queue size and storage. Add your own facts (counts, states, never customer
content):

```swift
SmConfig(baseUrl: …, health: { ["pendingInvoices": Outbox.shared.pendingCount()] }) { done in … }
```

## All options

| `SmConfig` | Default | What it does |
|---|---|---|
| `baseUrl` | (required) | `https://qosristudio-site.vercel.app/api/sm` |
| `enrol` (trailing closure) | (required) | Calls `done` with an enrolment token from your backend, or nil until the user signs in |
| `platform` | `ios` | `ios` or `macos` |
| `mode` | `online` | `online`, `offline` or `hybrid`: how your app works, shown in Care |
| `version`, `build` | from the bundle | `CFBundleShortVersionString` and `CFBundleVersion` |
| `capabilities` | health, logs | The commands this build supports (see the table above) |
| `localData` | nil | `SmLocalDataAdapter`: approved queries, backup, repairs |
| `sync` | nil | `SmSyncAdapter`: stuck documents |
| `health` | nil | Your own facts for `GET_APP_HEALTH` |
| `deviceName`, `serial`, `deviceDetails` | nil | The device data Care shows (see above) |
| `queueBytes` | 20 MB | The offline queue's size; the least important events go first when it's full |
| `captureCrashes` | true | Report uncaught exceptions and MetricKit crash reports |

`SmartMaintenance.start(config, databasePath:, secrets:, http:)` takes a database path, a secrets store (default: the
Keychain) and an HTTP client for tests.

## Sign-out, kill switch and privacy

- **Sign-out:** call `clearUser()`, and `signOut()` on `SmartMaintenance.shared` to forget the installation's token (the
  installation id stays). After the next sign-in the SDK asks your `enrol` callback for a new enrolment token.
- **Kill switch:** switching the app off in QosriStudio (**Care → Apps & customers**) stops all sending at once; the
  SDK checks again with each heartbeat. Your app keeps working.
- **Never sent:** keys that look like secrets (`password`, `token`, `apiKey`, `card`, `cvv`, `iban`, `otp`…) and
  values that look like tokens, JWTs or card numbers are removed on the device, and again on the server. Send
  references and error codes, not customer content.
- **Nothing runs without the user:** support has no access outside a session the user started and allowed, and the
  user can stop it at any time.

## Tests

```bash
swift test        # macOS, or Linux (needs libsqlite3-dev)

# End-to-end against a Smart Maintenance server (skipped unless both are set):
SM_SERVER=http://localhost:5380/api/sm SM_APP_KEY=smk_... swift test
```

MIT licence.
