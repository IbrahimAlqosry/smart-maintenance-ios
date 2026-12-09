# Smart Maintenance for iOS (Swift)

Error reporting, an offline queue, and consented remote help for **QosriStudio Care** (Smart Maintenance), for native
iOS apps (Swift, SwiftUI or UIKit). It speaks the same protocol as the Flutter, Android, web and .NET SDKs.

- **Never slows the app**: every call returns at once; sending happens on one background queue with backoff.
- **Works offline**: events wait in a local SQLite queue (20 MB by default, least important dropped first).
- **Private by default**: secret-looking keys and values are removed before sending; the token lives in the Keychain
  (this device only, never synced).
- **Safe remote help**: support can only act inside a session the user started and allowed. Every command is signed
  (Ed25519, checked with CryptoKit), checked against this installation, its expiry and the scopes the user ticked, and
  journaled so it never runs twice.

iOS 14 / macOS 11 or newer. No third-party dependencies on Apple platforms.

## Install

Swift Package Manager. In Xcode: **File → Add Package Dependencies…**, enter
`https://github.com/IbrahimAlqosry/smart-maintenance-ios`, choose **Up to Next Major Version** from `0.1.0`, and add the
`SmartMaintenance` library to your app target. In a `Package.swift`:

```swift
.package(url: "https://github.com/IbrahimAlqosry/smart-maintenance-ios", from: "0.1.0"),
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

**The app key (`smk_…`) never goes in the app.** Your backend keeps it and trades it for a 15-minute enrolment token:

```
POST {baseUrl}/enroll_token
X-SM-App-Key: smk_…
{"tenantCode": "ACME", "tenantName": "Acme Trading"}
→ {"token": "smb_…", "expiresInSeconds": 900}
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

**Your database in DB Studio.** If the app keeps its data in SQLite, pass `localData: SmSqliteBackup(path: dbPath)` and
add `"CREATE_BACKUP"` to `capabilities`. In a help session the user allows, an admin takes a backup and opens it
read-only in QosriStudio's DB Studio.

Crashes: uncaught Objective-C exceptions are written before the app closes, and on iOS 14+ the crashes iOS reports
through MetricKit (including Swift runtime crashes) are sent as crash events on a later launch.

## Get help

```swift
Button("Get help") { showHelp = true }
    .sheet(isPresented: $showHelp) { SmHelpView() }
```

UIKit: `present(SmartMaintenance.helpViewController(), animated: true)`.

The screen lets the user choose what support may do and for how long, shows the 8-digit code to read to support, asks
before support starts, and keeps a **Stop** button visible the whole time. To build your own, use `requestHelp`,
`allow`, `stop` and `addSessionListener` on `SmartMaintenance.shared`.

## More commands

`GET_APP_HEALTH` and `GET_LOGS` work out of the box. For the others, pass a `localData` (`SmLocalDataAdapter`) or
`sync` (`SmSyncAdapter`) adapter and list the command in `capabilities`.

## Tests

```bash
swift test        # macOS, or Linux (needs libsqlite3-dev)

# End-to-end against a Smart Maintenance server (skipped unless both are set):
SM_SERVER=http://localhost:5380/api/sm SM_APP_KEY=smk_... swift test
```

MIT licence.
