// What the app shows of itself: an item in the menu bar (seen whenever
// macOS is in front, as the guest's screens cover the bar), the settings
// window, a main menu while one of the app's own windows is in front, and
// the list of the app's keys over the guest while Ctrl-Option-Command is
// held.
import AppKit
import SwiftUI

extension App: NSMenuDelegate {
    /// While the guest is in front nothing of macOS shows and nothing of
    /// it answers: no Dock, no menu bar, and with process switching off no
    /// Cmd-Tab and no Mission Control, whose keys and trackpad gestures
    /// are the guest's then. The app's own chords are the way out.
    static func guestPresentation(captured: Bool) -> NSApplication.PresentationOptions {
        // AppKit can make the guest key before switching to its Space.
        var options: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]
        if captured { options.insert(.disableProcessSwitching) }
        return options
    }

    func setupStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Brand.menuBarImage()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else {
            if menu.supermenu === statusItem?.menu { updateUSBMenu(menu) }
            return
        }
        menu.removeAllItems()
        let running = vm?.isRunning == true
        let state: String
        let name = options.bundled ? Machines.current.name : "Linux"
        if !running {
            state = "\(name) is starting"
        } else if sleep.paused {
            state = "\(name) is suspended"
        } else {
            state = "\(name) is running · " + Self.since(bootedAt)
        }
        menu.addItem(withTitle: state, action: nil, keyEquivalent: "")
        if let m = bootedWith {
            var line = "\(m.cpus) processors · \(m.memoryMiB / 1024) GB"
            if options.bundled { line += " · \(Config.gigabytes(Config.diskUsedBytes)) on disk" }
            menu.addItem(withTitle: line, action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())
        let chord: NSEvent.ModifierFlags = [.control, .option, .command]
        let add = { (title: String, action: Selector, key: String, symbol: String) in
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = key.isEmpty ? [] : chord
            i.target = self
            i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        if sleep.paused {
            add("Resume Linux", #selector(menuGoToLinux), "h", "play")
        } else {
            add("Go to Linux", #selector(menuGoToLinux), "h", "arrow.uturn.backward")
        }
        if running, !sleep.paused, !stopping {
            add("Suspend Linux", #selector(menuSuspend), "s", "pause")
        }
        add("Restart Linux", #selector(menuRestart), "r", "arrow.clockwise")
        add("Shut Down and Quit", #selector(menuStop), "q", "power")
        if options.bundled {
            let usb = menu.addItem(withTitle: "USB Devices", action: nil, keyEquivalent: "")
            usb.image = NSImage(systemSymbolName: "cable.connector", accessibilityDescription: nil)
            usb.submenu = NSMenu()
            usb.submenu?.delegate = self
        }
        menu.addItem(.separator())
        add("Settings…", #selector(menuSettings), ",", "gearshape")
        if options.bundled { add("Show Logs", #selector(menuLogs), "", "doc.text") }
        add(UserDefaults.standard.bool(forKey: "hud") ? "Hide Frame Statistics" : "Show Frame Statistics",
            #selector(menuHUD), "f", "waveform.path.ecg")
    }

    private static func since(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date)) / 60
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }

    @objc func menuGoToLinux() { goToLinux() }
    @objc func menuSuspend() { suspendGuest() }
    @objc func menuRestart() { restartGuest() }
    @objc func menuStop() { stop() }
    @objc func menuSettings() { showSettings() }

    private func updateUSBMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let boot = USBAttachments.Boot.current else {
            menu.addItem(withTitle: "Start Linux to share USB devices", action: nil, keyEquivalent: "")
            return
        }
        let loading = menu.addItem(withTitle: "Looking for USB Devices…", action: nil, keyEquivalent: "")
        Task { @MainActor in
            let attached = await USBAttachments.attached(in: boot)
            let choices = try? await Task.detached { try USBChoice.scan() }.value
            guard loading.menu === menu else { return }
            guard USBAttachments.Boot.current == boot else {
                loading.title = "Machine changed. Reopen USB Devices."
                return
            }
            menu.removeItem(loading)
            populateUSBMenu(menu, boot: boot, choices: choices, attached: attached)
        }
    }

    private func populateUSBMenu(_ menu: NSMenu, boot: USBAttachments.Boot, choices: [USBChoice]?,
                                 attached: [String: Set<pid_t>]) {
        if USBAttachments.shared.busy {
            menu.addItem(withTitle: "Updating USB devices…", action: nil, keyEquivalent: "")
        }
        if choices?.isEmpty != false {
            menu.addItem(withTitle: choices == nil ? "Couldn’t List USB Devices" : "No External USB Devices",
                         action: nil, keyEquivalent: "")
        }
        for choice in choices ?? [] {
            // Vendor, product and port distinguish identical products.
            let identity = choice.id.prefix(18)
            let item = menu.addItem(withTitle: "\(choice.name) (\(identity))",
                                    action: #selector(menuToggleDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = USBMenuSelection(boot: boot, choice: choice)
            item.state = attached[choice.id] == nil ? .off : .on
        }
        if !attached.isEmpty {
            menu.addItem(.separator())
            let all = menu.addItem(withTitle: "Take Back All Devices…",
                                   action: #selector(menuDetachDevices(_:)), keyEquivalent: "")
            all.target = self
            all.representedObject = boot
        }
    }

    private struct USBMenuSelection {
        let boot: USBAttachments.Boot
        let choice: USBChoice
    }

    @objc func menuDetachDevices(_ item: NSMenuItem) {
        guard let boot = item.representedObject as? USBAttachments.Boot,
              USBAttachments.Boot.current == boot else { return }
        Task { await USBAttachments.shared.detach(in: boot, app: self) }
    }

    @objc func menuToggleDevice(_ item: NSMenuItem) {
        guard let selected = item.representedObject as? USBMenuSelection,
              USBAttachments.Boot.current == selected.boot else { return }
        let detach = item.state == .on
        Task { @MainActor in
            let attachments = USBAttachments.shared
            if detach {
                await attachments.detach(selected.choice.id, in: selected.boot, app: self)
            } else if await USBAttachments.attached(in: selected.boot)[selected.choice.id] == nil {
                await attachments.copyCommand(selected.choice, in: selected.boot, app: self)
            }
        }
    }

    @objc func menuLogs() { showLogs() }
    @objc func menuHUD() { toggleHUD() }

    func toggleHUD() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "hud"), forKey: "hud")
        for slot in windows.keys { showHUD(slot) }
    }

    func showLogs() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundled.underlaydLog, Bundled.consoleLog])
    }

    /// A menu bar of the app's own, for its own windows: with the guest in
    /// front there is none, so Cmd-Q and the rest reach Linux.
    func installMainMenu(_ on: Bool, guest: Bool = true) {
        guard on else { NSApp.mainMenu = nil; return }
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "About Underlay", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        if guest {
            app.addItem(.separator())
            app.addItem(withTitle: "Settings…", action: #selector(menuSettings), keyEquivalent: ",").target = self
            app.addItem(withTitle: "Go to Linux", action: #selector(menuGoToLinux), keyEquivalent: "").target = self
        }
        app.addItem(.separator())
        app.addItem(withTitle: guest ? "Shut Down Linux and Quit" : "Quit Underlay",
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "Underlay", action: nil, keyEquivalent: "").submenu = app
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
        NSApp.mainMenu = main
    }

    /// Puts the guest's screens away and shows the settings in their place.
    func showSettings(tab: Int? = nil) {
        if settings == nil {
            let s = SettingsWindow()
            s.model.onPrefs = { [weak self] in self?.prefs.resend() }
            s.model.onHUD = { [weak self] in self?.windows.keys.forEach { self?.showHUD($0) } }
            s.model.onRestart = { [weak self] in self?.restartGuest() }
            s.model.onLogs = { [weak self] in self?.showLogs() }
            s.model.diagnostics = { [weak self] in self?.diagnostics() ?? Diagnostics(text: "No machine running") }
            s.model.onDisplays = { [weak self] in self?.syncScreens() }
            s.onClose = { [weak self] in self?.settingsClosed() }
            settings = s
        }
        settings?.model.booted = vm?.isRunning == true ? bootedWith : nil
        connectShares()
        if let tab { settings?.model.tab = tab }
        hideEscape()
        desktopReturn.cancel()
        if !away && !options.windowed {
            settingsFromLinux = guestVisible && NSApp.isActive && !NSApp.isHidden
            away = true
            windows.values.forEach { $0.view.input.releaseAll() }
            releasePointer()
            if settingsFromLinux { clipboard.leaving() }
            windows.values.forEach { $0.orderOut(nil) }
            NSApp.presentationOptions = []
            if NSApp.isHidden {
                // Unhiding brings back what was showing: put it away again
                // before anything is drawn.
                NSApp.unhideWithoutActivation()
                windows.values.forEach { $0.orderOut(nil) }
            }
        }
        installMainMenu(true)
        NSApp.activate(ignoringOtherApps: true)
        settings?.show()
    }

    /// Back to where the settings were opened from: Linux, or macOS with
    /// the guest parked in the menu bar.
    func settingsClosed() {
        guard away else {
            if options.windowed { installMainMenu(false) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.away else { return }
            self.away = false
            self.installMainMenu(false)
            guard self.settingsFromLinux, self.guestVisible, !self.stopping else {
                self.parkGuest()
                return
            }
            self.goToLinux()
        }
    }

    /// Keep the guest's windows and display links, but release all input
    /// before returning to macOS. Opening the settings must not undo this.
    func parkGuest() {
        desktopReturn.cancel()
        parked = true
        settingsFromLinux = false
        // Give macOS control back before sending any guest key releases.
        NSApp.presentationOptions = []
        releasePointer()
        hideEscape()
        windows.values.forEach { $0.orderOut(nil) }
        recordDesktop(.park)
        if settings?.isVisible != true, NSApp.isActive { NSApp.hide(nil) }
        windows.values.forEach { $0.view.input.releaseAll() }
        Gamepads.shared.focusChanged()
        clipboard.leaving()
    }

    /// Only an explicit return to Linux releases a guest pause.
    func goToLinux() {
        guard launched, !options.background, !stopping,
              NSApp.modalWindow == nil, settings?.window.attachedSheet == nil else { return }
        // Sample before syncScreens or unhide can start capture, hide
        // the cursor or park it at the edge of a display.
        if !options.windowed, !capture.on, !sleep.paused {
            placeGuestPointer(at: NSEvent.mouseLocation)
        }
        if !options.windowed || windows.isEmpty {
            giveLinuxADisplay()
            syncScreens()
        }
        guard !windows.isEmpty else { return }
        away = false
        parked = false
        if settings?.isVisible == true { settings?.window.close() }
        installMainMenu(false)
        NSApp.presentationOptions = options.windowed ? [] : App.guestPresentation(captured: capture.on)
        if sleep.paused {
            sleep.resume()
            recordDesktop(.resume)
        }
        recordDesktop(.open)
        activateGuest()
        verifyReturn()
    }

    func activateGuest(recovering: Bool = false) {
        guard !screenTime.lockedOut else { return }
        let pointerWindow = options.windowed ? nil : coveringWindow(at: NSEvent.mouseLocation)
        // Unhide before activation so the old Space's saved window order
        // cannot overwrite our selection. Leave sheets and alerts in front.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if let focus = pointerWindow ?? windows.values.first(where: { $0.screen == NSScreen.main }) ?? windows.values.first {
            if options.windowed {
                if focus.isMiniaturized { focus.deminiaturize(nil) }
                if recovering { focus.recoverOnCurrentSpace() } else { focus.makeKeyAndOrderFront(nil) }
                focus.makeFirstResponder(focus.view)
            } else {
                GuestSpace.restore(Array(windows.values), focus: focus)
            }
        }
        // Already active when returning from the settings. Otherwise
        // didBecomeActive restores display links, input and clipboard.
        if NSApp.isActive { cameBack() }
        else { NSApp.activate(ignoringOtherApps: true) }
    }

    /// The guest's screens are in front again.
    func cameBack() {
        guard !screenTime.lockedOut, guestVisible else { return }
        // Every one of them: unhiding is left to bring back only what it
        // remembers, and with several displays that has not been all.
        windows.values.forEach { $0.orderFront(nil) }
        // Hiding the app can stop a view's display link just as ordering
        // its window out for the settings does. Rebind once it is on screen.
        windows.keys.forEach(reattachLinks)
        // Not from under a window of the app's own that has them (an alert).
        if let lock = LockScreen.current {
            lock.focus()
        } else if NSApp.keyWindow == nil, NSApp.modalWindow == nil {
            (windows.values.first { $0.screen == NSScreen.main } ?? windows.values.first)?.makeKeyAndOrderFront(nil)
        }
        windows.values.forEach { $0.makeFirstResponder($0.view) }
        takePointer()
        Gamepads.shared.focusChanged()
        sendClipboard()
    }

    /// Suspends the guest as closing a lid would, the Mac staying awake,
    /// and leaves for macOS. Coming back to Linux wakes it.
    func suspendGuest() {
        guard vm?.isRunning == true, agentUp, !stopping, !restarting, sleep.pause() else { return }
        NSLog("Underlay: suspending Linux")
        control?.send(Proto.sleep())
    }

    /// Shuts the guest down and starts it again, with the settings as they
    /// are now.
    func restartGuest() {
        guard vm?.isRunning == true, !restarting, !stopping else { return }
        NSLog("Underlay: restarting the guest")
        restarting = true
        Gamepads.shared.focusChanged()
        sleep.resume()
        hideEscape()
        requestPowerOff()
        if away || parked { goToLinux() }
    }

    // MARK: The keys, over the guest

    /// Every change of the modifiers, from the key tap or AppKit: the list
    /// shows once all three have been held a moment with no key.
    func modifiers(_ flags: NSEvent.ModifierFlags) {
        let held = flags.isSuperset(of: [.control, .option, .command])
        if held, escapeTimer == nil, escape == nil, guestVisible, NSApp.isActive {
            escapeTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
                self?.escapeTimer = nil
                self?.showEscape()
            }
        } else if !held {
            hideEscape()
        }
    }

    func showEscape() {
        guard escape == nil, let w = (NSApp.keyWindow as? ScreenWindow) ?? windows.values.first else { return }
        escape = EscapeOverlay(over: w, stopping: stopping)
    }

    func hideEscape() {
        escapeTimer?.invalidate()
        escapeTimer = nil
        escape?.close()
        escape = nil
    }
}

/// The app's keys, shown over a guest window. It takes no clicks and no
/// keys: the chords work as they always do.
final class EscapeOverlay {
    private let panel: NSPanel

    init(over window: NSWindow, stopping: Bool) {
        let host = NSHostingView(rootView: EscapeView(stopping: stopping))
        let size = host.fittingSize
        let f = window.frame
        panel = NSPanel(contentRect: NSRect(x: f.midX - size.width / 2, y: f.midY - size.height / 2,
                                            width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.contentView = host
        panel.orderFront(nil)
    }

    var windowNumber: Int { panel.windowNumber }

    func close() { panel.orderOut(nil) }
}

private struct EscapeView: View {
    let stopping: Bool

    private func item(_ symbol: String, _ title: String, _ key: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 20, weight: .regular)).frame(height: 24)
            Text(title).font(.system(size: 12))
            Keycap(key).foregroundStyle(.secondary)
        }
        .frame(width: 100)
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 4) {
                item("macwindow", "macOS", "H")
                item("gearshape", "Settings", ",")
                item("pause", "Suspend", "S")
                item("arrow.clockwise", "Restart", "R")
                item("power", stopping ? "Force stop" : "Shut down", "Q")
            }
            if stopping {
                Text("Linux is shutting down. Q again stops it at once.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 20)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(24)
    }
}
