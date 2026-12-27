// Pictures of the app's own windows, for looking at the interface without
// clicking through it:
//
//   Underlay --ui-snapshots DIR
//
// shows each page of the first run, each tab of the settings and the list
// of keys in turn, has screencapture take the window, and exits. No guest
// runs. Needs the Screen Recording permission for whatever started it.
import AppKit

enum Snapshots {
    private static var keep: [AnyObject] = []

    static func run(to dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSApp.setActivationPolicy(.accessory)
        let onboarding = Onboarding(prepare: nil) { _ in }
        let settings = SettingsWindow()
        settings.model.booted = MachineSettings(cpus: 2)
        let backdrop = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 760, height: 260),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        backdrop.backgroundColor = .darkGray
        let screen = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1512, height: 982),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        screen.backgroundColor = .black
        let lock = LockScreen(over: [screen], name: "underlay")
        keep = [onboarding, settings, backdrop, screen, lock]

        var steps: [(String, () -> Int)] = []
        for page in 0...OnboardingModel.setup {
            steps.append(("onboarding-\(page)", {
                onboarding.show(page: page)
                return onboarding.windowNumber
            }))
        }
        for tab in [0, 1, 3, 4, 6] {
            steps.append(("settings-\(tab)", {
                settings.model.tab = tab
                settings.window.orderBack(nil)
                return settings.window.windowNumber
            }))
        }
        for (name, confirmation) in [("login-enrollment", ""), ("login-enrollment-mismatch", "different"),
                                      ("login-enrollment-ready", "preview-only")] {
            steps.append((name, {
                let form = LoginEnrollment()
                keep.append(form)
                if !confirmation.isEmpty {
                    form.name.stringValue = "ada"
                    form.password.stringValue = "preview-only"
                    form.confirmation.stringValue = confirmation
                    NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: form.confirmation)
                }
                form.alert.layout()
                form.alert.window.orderFront(nil)
                return form.alert.window.windowNumber
            }))
        }
        steps.append(("keys", {
            backdrop.orderFront(nil)
            let overlay = EscapeOverlay(over: backdrop, stopping: false)
            keep.append(overlay)
            return overlay.windowNumber
        }))
        for (name, dark, wrong) in [("lock", false, false), ("lock-dark", true, false), ("lock-wrong", true, true)] {
            steps.append((name, {
                NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                screen.orderFront(nil)
                lock.model.biometry = .idle
                lock.model.wrong = wrong
                lock.focus()
                return lock.windowNumber
            }))
        }

        func take(_ i: Int) {
            guard i < steps.count else { exit(0) }
            let window = steps[i].1()
            // Off every screen: nothing shows while the pictures are taken.
            NSApp.windows.forEach { $0.setFrameOrigin(NSPoint(x: -20000, y: -20000)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-o", "-l", String(window), dir.appendingPathComponent(steps[i].0 + ".png").path]
                try? p.run()
                p.waitUntilExit()
                take(i + 1)
            }
        }
        take(0)
    }
}
