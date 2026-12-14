// The ready-made "Get help" screen: the user picks what support may do, reads the code, sees who took it, and taps
// Allow or Stop. A Stop button stays visible the whole time.
#if canImport(SwiftUI) && !os(Linux)
import SwiftUI

@available(iOS 14.0, macOS 11.0, *)
final class SmHelpModel: ObservableObject {
    let sm: SmartMaintenance?
    @Published var session: SmSession?
    @Published var chosen: Set<String>
    @Published var consent: Set<String>?
    @Published var minutes: Int
    @Published var busy = false
    @Published var error: String?
    @Published var sawOpen = false
    let offered: [String]
    let minuteChoices: [Int]
    private var listener: UUID?

    init(sm: SmartMaintenance?, minuteChoices: [Int]) {
        self.sm = sm
        self.minuteChoices = minuteChoices
        minutes = minuteChoices.contains(30) ? 30 : (minuteChoices.first ?? 30)
        var seen = Set<String>()
        offered = (sm?.capabilities ?? []).compactMap { scopeOf($0) }.filter { seen.insert($0).inserted }
        chosen = Set(offered.filter { $0 == "health.read" || $0 == "logs.read" })
        session = sm?.session
        if session?.open == true { sawOpen = true }
        listener = sm?.addSessionListener { [weak self] s in
            self?.session = s
            if s?.open == true { self?.sawOpen = true }
        }
    }

    deinit { if let l = listener { sm?.removeSessionListener(l) } }

    func work(_ action: (@escaping (Error?) -> Void) -> Void) {
        busy = true
        error = nil
        action { [weak self] e in
            DispatchQueue.main.async {
                self?.busy = false
                if let e = e { self?.error = (e as? SmApiError)?.message ?? "Something went wrong. Try again." }
                self?.session = self?.sm?.session
            }
        }
    }

    func ask() {
        let scopes = offered.filter { chosen.contains($0) }
        work { done in sm?.requestHelp(scopes: scopes, minutes: minutes) { r in done(r.failureError) } }
    }

    func allow() {
        let scopes = (session?.scopes ?? []).filter { consent?.contains($0) ?? true }
        work { done in sm?.allow(scopes: scopes) { r in done(r.failureError) } }
    }

    func stop() { work { done in sm?.stop { r in done(r.failureError) } } }
}

private extension Result {
    var failureError: Error? { if case .failure(let e) = self { return e }; return nil }
}

/// The "Get help" screen. Show it in a sheet: `.sheet(isPresented: $help) { SmHelpView() }`.
@available(iOS 14.0, macOS 11.0, *)
public struct SmHelpView: View {
    @StateObject private var m: SmHelpModel
    @Environment(\.presentationMode) private var presentation

    public init(sm: SmartMaintenance? = SmartMaintenance.shared, minutes: [Int] = [15, 30, 60]) {
        _m = StateObject(wrappedValue: SmHelpModel(sm: sm, minuteChoices: minutes))
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if m.sm == nil {
                    Text("Help isn’t available right now.").font(.headline)
                } else if let s = m.session, s.open || m.sawOpen {
                    switch s.state {
                    case "requested": waiting(s)
                    case "claimed": claimed(s)
                    case "active": active(s)
                    default: ended(s)
                    }
                } else {
                    askView
                }
                if let e = m.error { Text(e).foregroundColor(.red).font(.footnote) }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func toggle(_ scope: String, _ on: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: set)) { Text(smScopeText[scope] ?? scope) }
    }

    private func bigButton(_ title: String, _ color: Color, disabled: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).bold().frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(disabled || m.busy ? Color.gray.opacity(0.4) : color)
                .foregroundColor(.white).cornerRadius(10)
        }
        .disabled(disabled || m.busy)
        .buttonStyle(PlainButtonStyle())
    }

    private var askView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Get help from support").font(.title2).bold()
            Text("Choose what support may do. You can stop at any time.").foregroundColor(.secondary)
            ForEach(m.offered, id: \.self) { scope in
                toggle(scope, m.chosen.contains(scope)) { on in if on { m.chosen.insert(scope) } else { m.chosen.remove(scope) } }
            }
            Text("For how long").font(.headline)
            Picker("For how long", selection: $m.minutes) {
                ForEach(m.minuteChoices, id: \.self) { Text("\($0) min").tag($0) }
            }
            .pickerStyle(SegmentedPickerStyle())
            bigButton(m.busy ? "Asking…" : "Ask for help", .blue, disabled: m.chosen.isEmpty) { m.ask() }
        }
    }

    private func waiting(_ s: SmSession) -> some View {
        let code = s.code ?? "…"
        return VStack(alignment: .leading, spacing: 14) {
            Text("Read this code to support").font(.title3).bold()
            Text("\u{2066}" + (code.count == 8 ? "\(code.prefix(4)) \(code.suffix(4))" : code) + "\u{2069}") // isolated left to right
                .font(.system(size: 40, weight: .bold, design: .monospaced))
                .environment(\.layoutDirection, .leftToRight) // an Arabic app would show "1234 5678" as "5678 1234"
                .frame(maxWidth: .infinity)
            Text("It works once, for 10 minutes. Waiting for support…").foregroundColor(.secondary)
            bigButton("Stop", .red) { m.stop() }
        }
    }

    private func claimed(_ s: SmSession) -> some View {
        let set = m.consent ?? Set(s.scopes)
        return VStack(alignment: .leading, spacing: 14) {
            Text("\(s.operatorName ?? "Support") from support wants to help").font(.title3).bold()
            Text("They may do only what you allow, for \(s.minutes) minutes:").foregroundColor(.secondary)
            ForEach(s.scopes, id: \.self) { scope in
                toggle(scope, set.contains(scope)) { on in
                    var next = m.consent ?? Set(s.scopes)
                    if on { next.insert(scope) } else { next.remove(scope) }
                    m.consent = next
                }
            }
            bigButton(m.busy ? "Allowing…" : "Allow", .blue, disabled: set.isEmpty) { m.allow() }
            bigButton("Stop", .red) { m.stop() }
        }
    }

    private func active(_ s: SmSession) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(s.operatorName ?? "Support") is helping").font(.title3).bold()
            ForEach(s.scopes, id: \.self) { Text("✓ " + (smScopeText[$0] ?? $0)) }
            if let until = s.expiresAt {
                Text("Until \(DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short))").foregroundColor(.secondary)
            }
            bigButton("Stop now", .red) { m.stop() }
        }
    }

    private func ended(_ s: SmSession) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Help ended").font(.title3).bold()
            Text(s.state == "expired" ? "The time you allowed is over." : "Support can no longer do anything in the app.")
                .foregroundColor(.secondary)
            bigButton("Close", .blue) { presentation.wrappedValue.dismiss() }
        }
    }
}

#if canImport(UIKit)
import UIKit

public extension SmartMaintenance {
    /// The "Get help" screen for UIKit apps: `present(SmartMaintenance.helpViewController(), animated: true)`.
    @available(iOS 14.0, *)
    static func helpViewController(minutes: [Int] = [15, 30, 60]) -> UIViewController {
        UIHostingController(rootView: SmHelpView(sm: shared, minutes: minutes))
    }
}
#endif
#endif
