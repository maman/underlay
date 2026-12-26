// The app's settings, in its defaults (`defaults read <bundle id>`): what
// the settings window shows and the rest of the app reads. A setting of the
// machine itself (processors, memory, disk, shared folders) is kept with
// the machine (Machines.swift) and read when the guest starts, so a change
// waits for the next start.
import AppKit
import ServiceManagement

/// A folder of the Mac's the guest sees, at /mnt/mac/NAME.
struct SharedFolder: Codable, Equatable, Identifiable {
    var path: String
    var name: String
    var readOnly: Bool

    var id: String { path }
    /// The virtio-fs tag the guest's mount-shares looks for.
    var tag: String { "mac-" + name }

    /// A name for the guest's mount point from the folder's own: what a
    /// path takes without quoting, short enough for a virtio-fs tag (36
    /// bytes with the prefix), and not one of `taken`.
    static func name(for path: String, taken: [String]) -> String {
        let last = (path as NSString).lastPathComponent
        var base = String(last.unicodeScalars.map { s -> Character in
            let ok = ("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s) || s == "-" || s == "_"
            return ok ? Character(s) : "-"
        }.prefix(28))
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "folder" }
        var name = base
        var n = 2
        while taken.contains(name) {
            name = "\(base)-\(n)"
            n += 1
        }
        return name
    }
}

enum Config {
    private static var d: UserDefaults { .standard }

    private static func flag(_ key: String, default value: Bool) -> Bool {
        d.object(forKey: key) as? Bool ?? value
    }

    /// The running machine's.
    static var shares: [SharedFolder] {
        get { Machines.current.shares }
        set { Machines.update { $0.shares = newValue } }
    }

    /// Adds a folder unless it is shared already.
    static func share(_ url: URL, readOnly: Bool) {
        var all = shares
        let path = url.standardizedFileURL.path
        guard !all.contains(where: { $0.path == path }) else { return }
        all.append(SharedFolder(path: path, name: SharedFolder.name(for: path, taken: all.map(\.name)),
                                readOnly: readOnly))
        shares = all
    }

    /// underlayd's arguments for the shared folders that still exist.
    static var shareArguments: [String] {
        shares.flatMap { s -> [String] in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: s.path, isDirectory: &isDir), isDir.boolValue else {
                NSLog("Underlay: shared folder %@ is gone; not shared", s.path)
                return []
            }
            return [s.readOnly ? "--share-ro" : "--share", "\(s.tag)=\(s.path)"]
        }
    }

    /// underlayd's arguments for the Mac's font folders, read-only as
    /// `underlay-fonts-*`; the guest mounts them under /usr/share/fonts/macos.
    static var fontShareArguments: [String] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let folders = [("system", "/System/Library/Fonts"), ("local", "/Library/Fonts"),
                       ("user", home + "/Library/Fonts")]
        var args: [String] = []
        for (name, path) in folders {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            args += ["--share-ro", "underlay-fonts-\(name)=\(path)"]
        }
        return args
    }

    /// What the Mac copies goes to the guest, and the other way. The older
    /// "clipboard" switch turns both off.
    static var clipboardToLinux: Bool {
        get { flag("clipboard", default: true) && flag("clipboardToLinux", default: true) }
        set { d.set(newValue, forKey: "clipboardToLinux") }
    }

    static var clipboardToMac: Bool {
        get { flag("clipboard", default: true) && flag("clipboardToMac", default: true) }
        set { d.set(newValue, forKey: "clipboardToMac") }
    }

    /// What a display with a notch does until a choice is made for it
    /// (Screens.setHideNotch). On, unless the old single switch was turned
    /// off: that setting stays the default for displays not chosen for.
    static var hideNotchDefault: Bool { flag("hideNotch", default: true) }

    /// A display in a scaled mode gives the guest no more pixels than the
    /// panel has, not macOS's backing store (twice the "looks like" size).
    /// Off unless switched on; read at each start. The key is the one
    /// `defaults write me.mahardi.underlay capScanoutToPanel -bool true`
    /// sets.
    static var capScanoutToPanel: Bool {
        get { flag("capScanoutToPanel", default: false) }
        set { d.set(newValue, forKey: "capScanoutToPanel") }
    }

    /// The Mac's localhost reaches what listens in Linux (underlayd,
    /// forward.rs). On unless switched off; read at each start.
    static var forwardPorts: Bool {
        get { flag("forwardPorts", default: true) }
        set { d.set(newValue, forKey: "forwardPorts") }
    }

    /// Memory that Linux frees goes back to the Mac (underlayd,
    /// --reclaim-memory). No switch in the settings; off with
    /// `defaults write` of `reclaimMemory`. Read at each start.
    static var reclaimMemory: Bool { flag("reclaimMemory", default: true) }

    /// Linux may have the Mac open a web address or show a shared file in
    /// the Finder (`mac-open` there; underlayd, hostopen.rs). Likewise.
    static var openOnMac: Bool {
        get { flag("openOnMac", default: true) }
        set { d.set(newValue, forKey: "openOnMac") }
    }

    static var macStylePointers: Bool {
        get { flag("macStylePointers", default: false) }
        set { d.set(newValue, forKey: "macStylePointers") }
    }

    enum ScrollSource: String {
        case mac, linux, custom

        static func read(_ defaults: UserDefaults) -> Self {
            if let value = defaults.string(forKey: "scrollSource"), let source = Self(rawValue: value) { return source }
            return defaults.object(forKey: "followScrolling") as? Bool == false ? .linux : .mac
        }
    }

    static var scrollSource: ScrollSource {
        get { ScrollSource.read(d) }
        set { d.set(newValue.rawValue, forKey: "scrollSource") }
    }

    static var directions: (trackpad: Bool, mouse: Bool) {
        if scrollSource == .custom { return (naturalTrackpad, naturalMouse) }
        let natural = d.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
        return (natural, natural)
    }

    static var naturalTrackpad: Bool {
        get { flag("naturalTrackpad", default: true) }
        set { d.set(newValue, forKey: "naturalTrackpad") }
    }

    static var naturalMouse: Bool {
        get { flag("naturalMouse", default: false) }
        set { d.set(newValue, forKey: "naturalMouse") }
    }

    /// Opening the app at login, which macOS keeps (System Settings,
    /// General, Login Items). Off unless switched on.
    static var startAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Underlay: login item: %@", error.localizedDescription)
            }
        }
    }

    /// The disk's size on the Mac: the blocks it has, not its length.
    static var diskUsedBytes: UInt64 {
        Machines.current.diskUsedBytes
    }

    static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / Double(1 << 30))
    }
}

/// The two permissions the app can use, as macOS reports them.
enum Permissions {
    /// What System Settings calls the grant for system shortcuts; macOS 27
    /// renamed it twice.
    static var systemSettingsName: String {
        systemSettingsName(on: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func systemSettingsName(on version: OperatingSystemVersion) -> String {
        if (version.majorVersion, version.minorVersion) >= (27, 3) { return "System & App Protection Override" }
        if version.majorVersion >= 27 { return "Device Control and Data Access" }
        return "Accessibility"
    }

    /// macOS 27.3 drops the ask prompt and lets a grant cover only chosen
    /// apps, which does not carry system shortcuts. Only full access counts.
    static var requiresFullAccess: Bool {
        requiresFullAccess(on: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func requiresFullAccess(on version: OperatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion) >= (27, 3)
    }

    static var keys: Bool {
        guard AXIsProcessTrusted() else { return false }
        guard requiresFullAccess else { return true }
        // The 27.3 check for overriding system protections, not a grant
        // limited to chosen apps.
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionTargetBundleIdentifier": "*"] as CFDictionary)
    }

    /// Only the explicit Allow action may ask for Accessibility. Never
    /// reset a user's existing grants when a build signature changes.
    static func askKeys() {
        guard !keys else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if requiresFullAccess {
            // macOS 27.3 shows no question, but the request lists the app
            // under Recently Requested. The list is where full access is given.
            _ = AXIsProcessTrustedWithOptions(options)
            openAccessibilitySettings()
            return
        }
        // The prompt's Open System Settings button is the system's: yield
        // activation to System Settings so it comes forward over ours.
        let settings = "com.apple.systempreferences"
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: settings).first {
            NSApp.yieldActivation(to: running)
        } else {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: settings)
        }
        _ = AXIsProcessTrustedWithOptions(options)
        // macOS shows its question only once; after that the call returns
        // without a window. Give it a moment to appear, then open the list.
        waitForAccessibilityQuestion(until: Date().addingTimeInterval(1.5))
    }

    private static func waitForAccessibilityQuestion(until deadline: Date) {
        if keys || accessibilityQuestionVisible() { return }
        if Date() >= deadline {
            openAccessibilitySettings()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            waitForAccessibilityQuestion(until: deadline)
        }
    }

    static func openAccessibilitySettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }

    /// The system asks about Accessibility in its own alert window.
    private static func accessibilityQuestionVisible() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.contains { $0[kCGWindowOwnerName as String] as? String == "universalAccessAuthWarn" }
    }

    static func openMicrophoneSettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}
