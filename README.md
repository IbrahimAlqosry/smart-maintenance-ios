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
`https://github.com/IbrahimAlqosry/smart-maintenance-ios`, choose **Up to Next Major Version** from `0.2.0`, and add the
`SmartMaintenance` library to your app target. In a `Package.swift`:

```swift
.package(url: "https://github.com/IbrahimAlqosry/smart-maintenance-ios", from: "0.2.0"),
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

## The device and the signed-in user

The SDK sends the device's model and system version on its own (iOS doesn't give apps the name the user gave the
device). Tell it who is signed in:

```swift
SmartMaintenance.setUser(user.id, name: user.fullName) // after sign-in
SmartMaintenance.clearUser()                           // on sign-out
```

Pass `deviceName: "Front desk iPad"` or `serial: "ASSET-00417"` to `SmConfig` to set those yourself.

Optional extra details, up to 12 short texts each, show next to the device and the user (never secrets: keys that
look like them are dropped):

```swift
SmConfig(..., deviceDetails: ["branch": "Aden", "counter": "3"]) { done in ... }
SmartMaintenance.setUser(user.id, name: user.fullName, details: ["role": "Cashier"])
```

Care shows the device and the user on the installation, on each error (with how many users an incident hit), in the
session header and in the bug text sent to Work. Each error keeps the user who was signed in when it happened.
Phones don't give apps their serial number, so `serial` is yours to give: an asset tag, or the serial from your device
management. Leave it out if you have none.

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
