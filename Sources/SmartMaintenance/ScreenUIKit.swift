// Screen sharing in a help session, for iPhone and iPad apps. Call SmScreenUIKit.install() once after
// SmartMaintenance.start, and list SCREEN_VIEW (and SCREEN_CONTROL) in capabilities. While support watches, the SDK
// sends pictures of this app's window only (never other apps or the system), with secure text fields and masked views
// painted black. If the user also allowed control, support's taps, scrolls, typing and Back are played in the app.
// A banner with a Stop button shows the whole time support is watching (support sees it in the picture too).
#if canImport(UIKit) && os(iOS)
import UIKit

public final class SmScreenUIKit: NSObject, SmScreenHost {
    public static let shared = SmScreenUIKit()
    private override init() { super.init() }
    private static let masked = NSHashTable<UIView>.weakObjects()

    /// Starts offering screen sharing (the SDK must be started). Call once, after `SmartMaintenance.start`.
    public static func install() {
        SmartMaintenance.shared?.screenHost = shared
    }

    /// Paints this view black in the pictures support sees (card numbers, personal data...). Secure text fields are
    /// hidden without it.
    public static func mask(_ view: UIView) { onMain { masked.add(view) } }
    public static func unmask(_ view: UIView) { onMain { masked.remove(view) } }

    /// The widest picture support can ask for.
    public var maxWidth: CGFloat = 540
    private var banner: UIView?
    private var bannerLabel: UILabel?
    private var onStop: (() -> Void)?
    private var showing = false
    private var control = false

    private static func onMain<T>(_ body: () -> T) -> T {
        Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
    }

    private var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        return (active.isEmpty ? scenes : active).flatMap { $0.windows }.first { $0.isKeyWindow }
    }

    // MARK: pictures

    public func capture(maxWidth asked: Int) -> SmFrame? {
        Self.onMain { () -> SmFrame? in
            guard UIApplication.shared.applicationState == .active, let w = window, w.bounds.width > 0 else { return nil }
            let size = w.bounds.size
            var scale = min(UIScreen.main.scale, (min(CGFloat(asked), maxWidth) - 1) / size.width)
            let masks = masksOf(w) // the banner stays in the picture: support sees what the user sees
            for _ in 0..<2 {
                let format = UIGraphicsImageRendererFormat()
                format.scale = scale
                format.opaque = true
                let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                    w.drawHierarchy(in: w.bounds, afterScreenUpdates: false)
                    UIColor.black.setFill()
                    for m in masks { ctx.fill(m) }
                }
                // JPEG: several times smaller than PNG for app screens, so each picture reaches support faster
                if let jpg = image.jpegData(compressionQuality: 0.7) {
                    let b64 = jpg.base64EncodedString()
                    if b64.count <= 650_000 {
                        return SmFrame(base64: b64, mime: "image/jpeg", width: Int(size.width * scale), height: Int(size.height * scale))
                    }
                }
                scale *= 0.6 // too big: once more, smaller
            }
            return nil
        }
    }

    /// Where secure text fields and masked views are, in window points.
    private func masksOf(_ w: UIWindow) -> [CGRect] {
        var out: [CGRect] = []
        func visit(_ v: UIView) {
            if v.isHidden || v.alpha < 0.01 || v === banner { return }
            if Self.masked.contains(v) || (v as? UITextField)?.isSecureTextEntry == true {
                out.append(v.convert(v.bounds, to: w).insetBy(dx: -2, dy: -2))
                return
            }
            v.subviews.forEach(visit)
        }
        visit(w)
        return out
    }

    // MARK: support's taps and typing

    public func play(_ input: SmScreenInput) {
        Self.onMain { () -> Void in
            guard let w = window else { return }
            let point = CGPoint(x: (input.x ?? 0) * w.bounds.width, y: (input.y ?? 0) * w.bounds.height)
            switch input.type {
            case "tap", "long_press":
                guard let hit = w.hitTest(point, with: nil) else { return }
                if let b = banner, hit.isDescendant(of: b) { return }
                tap(hit, at: point, in: w)
            case "scroll":
                guard let dy = input.dy, var v = w.hitTest(point, with: nil) else { return }
                while !(v is UIScrollView), let p = v.superview { v = p }
                guard let sv = v as? UIScrollView else { return }
                let minY = -sv.adjustedContentInset.top
                let maxY = max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
                let y = min(maxY, max(minY, sv.contentOffset.y - CGFloat(dy) * w.bounds.height))
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: y), animated: true)
            case "swipe":
                // No public way to fake a finger on iOS: the scroll area under the start moves by the drag, both ways
                // (a paged one snaps to the next page), which covers lists, carousels and page views
                guard let x2 = input.x2, let y2 = input.y2, var v = w.hitTest(point, with: nil) else { return }
                let dx = (x2 - (input.x ?? 0)) * w.bounds.width, dy = (y2 - (input.y ?? 0)) * w.bounds.height
                while !(v is UIScrollView), let p = v.superview { v = p }
                guard let sv = v as? UIScrollView else { return }
                let i = sv.adjustedContentInset
                let maxX = max(-i.left, sv.contentSize.width - sv.bounds.width + i.right), maxY = max(-i.top, sv.contentSize.height - sv.bounds.height + i.bottom)
                var to = CGPoint(x: sv.contentOffset.x - dx, y: sv.contentOffset.y - dy)
                if sv.isPagingEnabled {
                    let pw = max(1, sv.bounds.width), ph = max(1, sv.bounds.height)
                    if abs(dx) > abs(dy) { to.x = (sv.contentOffset.x / pw).rounded() * pw + (dx < 0 ? pw : -pw) } else { to.y = (sv.contentOffset.y / ph).rounded() * ph + (dy < 0 ? ph : -ph) }
                }
                sv.setContentOffset(CGPoint(x: min(maxX, max(-i.left, to.x)), y: min(maxY, max(-i.top, to.y))), animated: true)
            case "text":
                guard let text = input.text, let f = editing(in: w) else { return }
                f.insertText(text)
            case "key":
                switch input.key {
                case "back": back(in: w)
                case "backspace": editing(in: w)?.deleteBackward()
                case "enter":
                    guard let f = editing(in: w) else { return }
                    if let tf = f as? UITextField {
                        if tf.delegate?.textFieldShouldReturn?(tf) ?? true { tf.sendActions(for: .editingDidEndOnExit) }
                    } else {
                        f.insertText("\n")
                    }
                default: return
                }
            default: return
            }
        }
    }

    /// iOS has no public way to fake a touch, so a tap does what the thing under it does when tapped: a control's
    /// action, a table or collection row's selection, focus for a text field, or the accessibility action (SwiftUI).
    private func tap(_ hit: UIView, at point: CGPoint, in w: UIWindow) {
        var v: UIView? = hit
        while let cur = v {
            if let tf = cur as? UITextField { tf.becomeFirstResponder(); return }
            if let tv = cur as? UITextView, tv.isEditable { tv.becomeFirstResponder(); return }
            if let sw = cur as? UISwitch, sw.isEnabled { sw.setOn(!sw.isOn, animated: true); sw.sendActions(for: .valueChanged); return }
            if let c = cur as? UIControl, c.isEnabled, !(cur is UISlider) { c.sendActions(for: .touchUpInside); c.sendActions(for: .primaryActionTriggered); return }
            if let cell = cur as? UITableViewCell, let table = enclosing(UITableView.self, of: cell), let ip = table.indexPath(for: cell) {
                if let d = table.delegate, d.responds(to: #selector(UITableViewDelegate.tableView(_:willSelectRowAt:))),
                   d.tableView?(table, willSelectRowAt: ip) == nil { return }
                table.selectRow(at: ip, animated: true, scrollPosition: .none)
                table.delegate?.tableView?(table, didSelectRowAt: ip)
                return
            }
            if let cell = cur as? UICollectionViewCell, let cv = enclosing(UICollectionView.self, of: cell), let ip = cv.indexPath(for: cell) {
                cv.selectItem(at: ip, animated: true, scrollPosition: [])
                cv.delegate?.collectionView?(cv, didSelectItemAt: ip)
                return
            }
            v = cur.superview
        }
        // SwiftUI and custom views: the accessibility element under the point, as VoiceOver would activate it
        let screenPoint = w.convert(point, to: w.screen.coordinateSpace)
        if let e = smallestElement(in: hit, containing: screenPoint) { _ = e.accessibilityActivate() }
    }

    private func enclosing<T: UIView>(_ type: T.Type, of v: UIView) -> T? {
        var p = v.superview
        while let cur = p { if let t = cur as? T { return t }; p = cur.superview }
        return nil
    }

    private func smallestElement(in root: NSObject, containing p: CGPoint, depth: Int = 0) -> NSObject? {
        guard depth < 12 else { return nil }
        var best: NSObject?
        var bestArea = CGFloat.greatestFiniteMagnitude
        let children: [NSObject] = (root.accessibilityElements as? [NSObject]) ?? ((root as? UIView)?.subviews ?? [])
        for c in children {
            if c.isAccessibilityElement, c.accessibilityFrame.contains(p) {
                let area = c.accessibilityFrame.width * c.accessibilityFrame.height
                if area < bestArea { best = c; bestArea = area }
            }
            if let deeper = smallestElement(in: c, containing: p, depth: depth + 1) {
                let area = deeper.accessibilityFrame.width * deeper.accessibilityFrame.height
                if area < bestArea { best = deeper; bestArea = area }
            }
        }
        return best
    }

    /// The text field or view that has the focus, unless it's a secure one (support never types passwords).
    private func editing(in w: UIWindow) -> (UIView & UIKeyInput)? {
        func find(_ v: UIView) -> UIView? {
            if v.isFirstResponder { return v }
            for s in v.subviews { if let f = find(s) { return f } }
            return nil
        }
        guard let f = find(w) as? (UIView & UIKeyInput) else { return nil }
        if let t = f as? UITextField, t.isSecureTextEntry { return nil }
        if let t = f as? UITextView, t.isSecureTextEntry { return nil }
        return f
    }

    /// Back: closes what's presented on top, or goes back one page in the navigation stack.
    private func back(in w: UIWindow) {
        var top = w.rootViewController
        while let p = top?.presentedViewController { top = p }
        if let nav = (top as? UINavigationController) ?? top?.navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else if let t = top, t.presentingViewController != nil {
            t.dismiss(animated: true)
        } else if let tab = top as? UITabBarController, let nav = tab.selectedViewController as? UINavigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        }
    }

    // MARK: asking before a change to the app's data

    public func ask(_ change: SmChange, timeout: TimeInterval) -> Bool? {
        if Thread.isMainThread { return nil } // never block the screen
        let done = DispatchSemaphore(value: 0)
        var answer: Bool?
        var alert: UIAlertController?
        DispatchQueue.main.async {
            guard let w = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap({ $0.windows }).first(where: { $0.isKeyWindow }),
                  var top = w.rootViewController else { done.signal(); return }
            while let p = top.presentedViewController { top = p }
            var msg = change.text
            if let sql = change.sql, !sql.isEmpty { msg += "\n\n" + String(sql.prefix(600)) }
            msg += "\n\nA backup of the data was taken first."
            let a = UIAlertController(title: "Support wants to change data in this app", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Don’t allow", style: .cancel) { _ in answer = false; done.signal() })
            a.addAction(UIAlertAction(title: "Allow this change", style: .default) { _ in answer = true; done.signal() })
            alert = a
            top.present(a, animated: true)
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            DispatchQueue.main.async { alert?.dismiss(animated: true) }
            return nil
        }
        return answer
    }

    // MARK: the banner

    public func status(watching: Bool, control: Bool, onStop: @escaping () -> Void) {
        DispatchQueue.main.async { [self] in
            self.onStop = onStop
            let changed = watching != showing || control != self.control
            showing = watching
            self.control = control
            if !watching { removeBanner() } else if changed || banner == nil || banner?.window == nil { showBanner() }
        }
    }

    private func showBanner() {
        removeBanner()
        guard let w = window else { return }
        let label = UILabel()
        label.text = control ? "Support can see and control this app" : "Support can see this app"
        label.textColor = .white
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.adjustsFontSizeToFitWidth = true
        let stop = UIButton(type: .system)
        stop.setTitle("Stop", for: .normal)
        stop.setTitleColor(.white, for: .normal)
        stop.addTarget(self, action: #selector(stopTapped), for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: [label, stop])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 8
        row.isLayoutMarginsRelativeArrangement = true
        row.layoutMargins = UIEdgeInsets(top: 6, left: 16, bottom: 6, right: 10)
        row.backgroundColor = UIColor(red: 0.70, green: 0.15, blue: 0.12, alpha: 1)
        row.layer.cornerRadius = 22
        row.translatesAutoresizingMaskIntoConstraints = false
        w.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: w.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: w.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            row.bottomAnchor.constraint(equalTo: w.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        banner = row
        bannerLabel = label
    }

    @objc private func stopTapped() { onStop?() }

    private func removeBanner() {
        banner?.removeFromSuperview()
        banner = nil
        bannerLabel = nil
    }
}
#endif
