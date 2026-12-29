import AppKit
import ApplicationServices

/// UserNotifications only exposes our own notices. Observe newly created
/// Notification Center banners, never the user's notification history.
final class MacBanners {
    static let shared = MacBanners()
    static let topic = "mac-notice-v1"
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "noticesInLinux") as? Bool ?? true
    }

    var hasFocus: () -> Bool = { false }
    private weak var recipient: Control?
    private var process: NSRunningApplication?
    private var observer: AXObserver?
    private let reader = DispatchQueue(label: "Underlay.banner-reader", qos: .utility)
    private var actions: [(id: String, app: NSRunningApplication)] = []

    func ready(_ control: Control, _ capabilities: [String]) {
        actions.removeAll()
        recipient = capabilities.contains(Self.topic) ? control : nil
    }

    // Linux can return a one-use reference, never a bundle ID or launch URL.
    func clicked(_ id: String) {
        guard let index = actions.firstIndex(where: { $0.id == id }) else { return }
        let app = actions.remove(at: index).app
        guard Self.enabled, hasFocus(), recipient != nil, recipient === Bridge.current,
              AXIsProcessTrusted(), !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        if app.activate(options: [.activateAllWindows]), let host = NSApp.delegate as? App, !host.options.windowed {
            host.parkGuest()
        }
    }

    // The focus timer also catches permission changes and Notification Center restarts.
    func check() {
        let listen = Self.enabled && recipient != nil && recipient === Bridge.current && AXIsProcessTrusted()
        if !listen { actions.removeAll() }
        if let observer {
            if listen, process?.isTerminated == false { return }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.observer = nil
            process = nil
        }
        guard listen, let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.1)
        var created: AXObserver?
        guard AXObserverCreate(app.processIdentifier, { _, window, _, _ in
            MacBanners.shared.created(window)
        }, &created) == .success, let created,
              AXObserverAddNotification(created, element, kAXWindowCreatedNotification as CFString, nil) == .success else { return }
        process = app
        observer = created
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    private func created(_ window: AXUIElement) {
        guard Self.enabled, hasFocus(), let control = recipient, control === Bridge.current else { return }
        let connection = Bridge.agentConnection
        // The window precedes its text. Keep cross-process AX reads off the input thread.
        reader.asyncAfter(deadline: .now() + 0.15) {
            guard let banner = Self.read(window) else { return }
            DispatchQueue.main.async {
                guard Self.enabled, self.hasFocus(), control === self.recipient, control === Bridge.current,
                      connection == Bridge.agentConnection else { return }
                self.forward(banner)
            }
        }
    }

    struct Banner: Equatable {
        let source: String
        let summary: String
        let body: String
    }

    private func forward(_ banner: Banner) {
        let matches = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.localizedName?.caseInsensitiveCompare(banner.source) == .orderedSame
        }
        var bundle = "", action = "", icon = Data()
        if matches.count == 1, let app = matches.first, app != .current,
           let id = app.bundleIdentifier, MacApps.valid(id), let url = app.bundleURL {
            bundle = id
            icon = MacApps.icon(of: url, side: 64) ?? Data()
            action = UUID().uuidString
            if actions.count == 128 { actions.removeFirst() }
            actions.append((action, app))
        }
        Bridge.post(Self.topic, [banner.source, bundle, action, banner.summary, banner.body], attachment: icon)
    }

    private static func read(_ window: AXUIElement) -> Banner? {
        var pending = [window]
        var visited = Set<AXUIElement>()
        var parts = [String: String]()
        var banner = false
        while let node = pending.popLast() {
            guard visited.insert(node).inserted else { continue }
            guard visited.count <= 128 else { return nil }
            func attribute(_ name: String) -> AnyObject? {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(node, name as CFString, &value)
                return value
            }
            switch attribute(kAXSubroleAttribute) as? String {
            case "AXNotificationCenterPanel": return nil
            case "AXNotificationCenterBanner", "AXNotificationCenterAlert", "AXNotificationCenterNotification",
                 "AXNotificationCenterBannerWindow", "AXNotificationCenterAlertStack":
                banner = true
                let description = attribute("AXAttributedDescription")
                if let value = (description as? NSAttributedString)?.string ?? description as? String {
                    parts["source"] = value.components(separatedBy: ",").first
                }
            default: break
            }
            if let id = attribute(kAXIdentifierAttribute) as? String {
                if id == "widget-editor-button" { return nil }
                if ["title", "header", "subtitle", "body"].contains(id), let text = attribute(kAXValueAttribute) as? String {
                    parts[id] = text
                }
            }
            for name in [kAXChildrenAttribute, "AXOrderedChildren"] {
                if let children = attribute(name) as? [AXUIElement] { pending += children }
            }
        }
        return banner ? fields(parts) : nil
    }

    static func fields(_ parts: [String: String]) -> Banner? {
        func text(_ key: String) -> String {
            (parts[key] ?? "").replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\u{200e}\u{200f}")))
        }
        let source = text("source").isEmpty ? text("header") : text("source")
        guard source.caseInsensitiveCompare("Underlay") != .orderedSame else { return nil }
        let title = text("title")
        let body = [text("subtitle"), text("body")].filter { !$0.isEmpty }.joined(separator: "\n")
        guard !title.isEmpty || !body.isEmpty else { return nil }
        let name = source.isEmpty ? "macOS" : String(source.prefix(100))
        return Banner(source: name, summary: title.isEmpty ? name : String(title.prefix(200)), body: String(body.prefix(600)))
    }
}
