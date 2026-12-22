// Screen Time locks an app by having AppKit show an NSLockoutUI window in
// the app's own process and make it key. Underlay's covering guest windows
// sit above the menu bar, so AppKit's normal-level lockout window ends up
// behind them: the block screen is never seen, while its key status stops
// clicks reaching the guest. If Screen Time then lets the app through,
// AppKit can leave that lockout behind as well. This follows the same
// lockout notifications AppKit uses, lifts the system window over the
// guest while it shows, and gives the guest its key window and pointer
// back when the lockout ends.
import AppKit
import Darwin

final class ScreenTimeLockout {
    private(set) var lockedOut = false
    /// Called on the main thread when the lockout starts or ends.
    var onChange: ((Bool) -> Void)?

    private static let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW)
    static let notificationName = Notification.Name(constant("kSLSCoordinatedScreenTimeSuppressedNotificationName",
                                                              fallback: "AppleScreenTimeLockout"))
    static let pidKey = constant("kSLSScreenTimeSuppressPIDKey", fallback: "kSLSScreenTimeSuppressPIDKey")
    static let stateKey = constant("kSLSScreenTimeSuppressStateKey", fallback: "kSLSScreenTimeSuppressStateKey")

    private final class Raised {
        weak var window: NSWindow?
        let level: NSWindow.Level

        init(_ window: NSWindow) {
            self.window = window
            level = window.level
        }
    }

    private var started = false
    private var systemLocked: Bool?
    private var center: NotificationCenter?
    private var observer: NSObjectProtocol?
    private var windowObservers: [NSObjectProtocol] = []
    private var raised: [ObjectIdentifier: Raised] = [:]
    private var releaseToken = 0

    deinit {
        if let observer { center?.removeObserver(observer) }
        windowObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Starts watching. Safe to call once, after NSApplication exists.
    func start() {
        guard !started else { return }
        started = true
        if let center = Self.coordinatedCenter() {
            self.center = center
            observer = center.addObserver(forName: Self.notificationName, object: nil, queue: .main) { [weak self] note in
                self?.received(note)
            }
        }
        let names: [Notification.Name] = [NSWindow.didBecomeKeyNotification,
                                         NSWindow.didBecomeMainNotification,
                                         NSWindow.didChangeOcclusionStateNotification]
        for name in names {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                guard let self, let window = note.object as? NSWindow,
                      Self.isLockoutWindow(window), window.isVisible else { return }
                if self.lockedOut { self.liftAll() } else { self.engage() }
            })
        }
        if appEngaged() || !visibleLockoutWindows().isEmpty { engage() }
    }

    /// Checks AppKit's state in case a notification arrived before start()
    /// or a lockout window changed without one.
    func poll() {
        guard started else { return }
        let active = appEngaged() || !visibleLockoutWindows().isEmpty
        if active {
            if !lockedOut { engage() } else { liftAll() }
        } else if lockedOut {
            if systemLocked != true {
                releaseToken += 1
                finishRelease()
            }
        } else {
            restoreHidden()
        }
    }

    private func received(_ note: Notification) {
        guard let state = Self.state(in: note, pid: getpid()) else { return }
        systemLocked = state
        if state {
            engage()
        } else {
            release()
        }
    }

    private func engage() {
        releaseToken += 1
        if !lockedOut {
            lockedOut = true
            onChange?(true)
        }
        liftAll()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lockedOut else { return }
            self.liftAll()
        }
    }

    private func release() {
        releaseToken += 1
        let token = releaseToken
        guard lockedOut else {
            restoreHidden()
            return
        }
        waitForRelease(token, attempt: 0)
    }

    private static let releaseGrace = 12

    /// AppKit dismisses its lockout windows after the state change, usually
    /// at once and with an animation. Wait briefly, then clear a lockout
    /// AppKit left behind once Screen Time has let the app through.
    private func waitForRelease(_ token: Int, attempt: Int) {
        guard token == releaseToken, systemLocked != true else { return }
        let active = appEngaged() || !visibleLockoutWindows().isEmpty
        if active && attempt < Self.releaseGrace {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.waitForRelease(token, attempt: attempt + 1)
            }
            return
        }
        if active {
            NSLog("Underlay: Screen Time lockout stayed engaged after release; disengaging it")
            forceDisengage()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, token == self.releaseToken, self.systemLocked != true else { return }
                if self.appEngaged() || !self.visibleLockoutWindows().isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self, token == self.releaseToken, self.systemLocked != true else { return }
                        self.waitForRelease(token, attempt: 0)
                    }
                } else {
                    self.finishRelease()
                }
            }
            return
        }
        finishRelease()
    }

    private func finishRelease() {
        restoreHidden()
        guard lockedOut else { return }
        lockedOut = false
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.lockedOut else { return }
            self.onChange?(false)
        }
    }

    /// Keeps the system's blocker above Underlay's covering windows, which
    /// sit above the menu bar where AppKit does not expect app windows.
    private func liftAll() {
        let lockout = visibleLockoutWindows()
        guard !lockout.isEmpty else { return }
        let app = NSApplication.shared
        let highest = app.windows
            .filter { !Self.isLockoutWindow($0) && $0.isVisible }
            .map { $0.level.rawValue }
            .max() ?? NSWindow.Level.normal.rawValue
        let target = NSWindow.Level(rawValue: highest + 1)
        for window in lockout {
            let id = ObjectIdentifier(window)
            if window.level.rawValue < target.rawValue {
                if raised[id] == nil { raised[id] = Raised(window) }
                window.level = target
                window.orderFrontRegardless()
                NSLog("Underlay: raised Screen Time lockout window above the guest")
            }
        }
    }

    private func restoreHidden() {
        for (id, entry) in raised {
            guard let window = entry.window else {
                raised.removeValue(forKey: id)
                continue
            }
            guard !window.isVisible else { continue }
            window.level = entry.level
            raised.removeValue(forKey: id)
        }
    }

    private func visibleLockoutWindows() -> [NSWindow] {
        NSApplication.shared.windows.filter { Self.isLockoutWindow($0) && $0.isVisible }
    }

    private func appEngaged() -> Bool {
        let app = NSApplication.shared
        let selector = Selector(("_lockoutEngaged"))
        guard app.responds(to: selector) else { return false }
        return (app.value(forKey: "_lockoutEngaged") as? Bool) ?? false
    }

    private func forceDisengage() {
        let app = NSApplication.shared
        let set = Selector(("_setLockoutEngaged:"))
        if app.responds(to: set) {
            let fn = unsafeBitCast(app.method(for: set), to: (@convention(c)(AnyObject, Selector, Bool) -> Void).self)
            fn(app, set, false)
        }
        let disengage = Selector(("_disengageLockoutUIWithDuration:"))
        if app.responds(to: disengage) {
            let fn = unsafeBitCast(app.method(for: disengage), to: (@convention(c)(AnyObject, Selector, Double) -> Void).self)
            fn(app, disengage, 0)
        }
    }

    static func isLockoutWindow(_ window: NSWindow) -> Bool {
        let name = String(describing: type(of: window))
        return name.contains("LockoutUI") || name.contains("LockoutWindow")
    }

    static func state(in note: Notification, pid: Int32) -> Bool? {
        guard let info = note.userInfo,
              let target = int32(info[pidKey]), target == pid,
              let value = info[stateKey], let state = boolean(value) else { return nil }
        return state
    }

    private static func int32(_ value: Any?) -> Int32? {
        if let number = value as? NSNumber { return number.int32Value }
        if let value = value as? Int { return Int32(clamping: value) }
        if let value = value as? Int32 { return value }
        return nil
    }

    private static func boolean(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        if let value = value as? Bool { return value }
        return nil
    }

    private static func coordinatedCenter() -> NotificationCenter? {
        guard let sky, let symbol = dlsym(sky, "SLSCoordinatedLocalNotificationCenter") else { return nil }
        typealias Function = @convention(c) () -> AnyObject
        return unsafeBitCast(symbol, to: Function.self)() as? NotificationCenter
    }

    private static func constant(_ name: String, fallback: String) -> String {
        guard let sky, let symbol = dlsym(sky, name) else { return fallback }
        guard let pointer = symbol.load(as: UnsafeRawPointer?.self) else { return fallback }
        let object = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
        return object as? String ?? fallback
    }
}
