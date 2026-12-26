// The settings window: the machine (processors, memory, disk), what the Mac
// shares with Linux (folders, the clipboard), what Linux and the Mac's apps
// do for each other, the devices Linux gets and what it follows the Mac in,
// the keys, and the logs. It is a window of macOS's side:
// the guest's screens are put away while it shows (App.showSettings).
import AppKit
import AVFoundation
import Combine
import SwiftUI

/// What the guest was started with, to say when a change waits for a restart.
struct MachineSettings: Equatable {
    var cpus = Bundled.cpus
    var memoryMiB = Bundled.memoryMiB
    var diskBytes = Bundled.diskBytes
    var nativeBridgeInterface = Machines.current.nativeBridgeInterface
    var shares = Config.shares
}

final class SettingsModel: ObservableObject {
    private let d = UserDefaults.standard

    @Published var cpus: Double { didSet { Machines.update { $0.cpus = Int(cpus) } } }
    @Published var memoryGB: Double { didSet { Machines.update { $0.memoryMiB = Int(memoryGB) * 1024 } } }
    @Published var diskGB: Int { didSet { Machines.update { $0.diskGiB = diskGB } } }
    /// The Mac interface Linux is bridged to; nil shares the Mac's network.
    @Published var nativeBridgeInterface = Machines.current.nativeBridgeInterface {
        didSet { Machines.update { $0.nativeBridgeInterface = nativeBridgeInterface } }
    }
    /// What can be bridged to, by BSD name, and what macOS calls each.
    @Published var hostInterfaces = LAN.hostInterfaces
    @Published var interfaceNames = LAN.interfaceNames
    @Published var shares: [SharedFolder] { didSet { Config.shares = shares; liveShares?.update(shares) } }
    var liveShares: LiveShares?
    @Published var clipToLinux: Bool { didSet { Config.clipboardToLinux = clipToLinux } }
    @Published var clipToMac: Bool { didSet { Config.clipboardToMac = clipToMac } }
    @Published var forwardPorts: Bool { didSet { Config.forwardPorts = forwardPorts } }
    @Published var openOnMac: Bool { didSet { Config.openOnMac = openOnMac } }
    @Published var macApps = MacApps.all
    @Published var touchID = Touch.shared.enabled {
        didSet {
            if touchID != Touch.shared.enabled { Touch.shared.enabled = touchID }
            if !touchID {
                do {
                    try LoginKey.forgetCurrent()
                } catch {
                    NSLog("Underlay: couldn’t forget the saved Linux login password: %@", error.localizedDescription)
                }
            }
        }
    }
    @Published var noticesOnMac = Notices.enabled { didSet { Notices.enabled = noticesOnMac } }
    @Published var mediaInLinux = Media.enabled { didSet { if mediaInLinux != Media.enabled { Media.enabled = mediaInLinux } } }
    @Published var commandInstalled = Bundled.commandInstalled
    @Published var commandFailure: String?
    @Published var followTimeZone: Bool { didSet { d.set(followTimeZone, forKey: "followTimeZone"); onPrefs() } }
    @Published var followScrolling: Bool { didSet { d.set(followScrolling, forKey: "followScrolling"); onPrefs() } }
    @Published var hud: Bool { didSet { d.set(hud, forKey: "hud"); onHUD() } }
    @Published var startAtLogin: Bool { didSet { if startAtLogin != Config.startAtLogin { Config.startAtLogin = startAtLogin } } }

    @Published var keysAllowed = Permissions.keys
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    /// Whether Linux may use the Mac's camera: the running machine's switch.
    /// It takes effect at once, so it is not one of `MachineSettings`.
    @Published var camera = Machines.current.camera ?? false {
        didSet {
            Machines.update { $0.camera = camera }
            Camera.shared.setSharing(camera)
        }
    }
    @Published var cameraPermission = CameraDevices.permission
    @Published var cameras = Camera.shared.devices.all
    /// The camera the person pinned, nil for Automatic.
    @Published var cameraPin = Camera.shared.devices.pin {
        didSet { if cameraPin != Camera.shared.devices.pin { Camera.shared.devices.pin = cameraPin } }
    }
    @Published var cameraStatus = Camera.shared.status
    @Published var diskUsed = Config.diskUsedBytes
    /// What the running guest has; nil when none runs.
    @Published var booted: MachineSettings?
    /// The pane showing, kept for the next time the window opens.
    @Published var tab = UserDefaults.standard.integer(forKey: "settingsTab") { didSet { d.set(tab, forKey: "settingsTab") } }
    /// The displays connected now; whose each is, is kept by Screens.
    @Published var displays = Screens.connected()
    @Published var newDisplayOwner = Screens.newOwner { didSet { Screens.newOwner = newDisplayOwner } }
    /// This reshapes the guest's screens at once: the Mac's windows and the
    /// guest's modes follow (App.syncScreens).
    @Published var capScanoutToPanel = Config.capScanoutToPanel {
        didSet { Config.capScanoutToPanel = capScanoutToPanel; onDisplays() }
    }
    var onDisplays: () -> Void = {}

    func give(_ display: String, to owner: Owner) {
        Screens.setOwner(owner, of: display)
        displays = Screens.connected()
        onDisplays()
    }

    /// The notch choice belongs to the display, for every machine.
    func hideNotch(_ display: String, _ on: Bool) {
        Screens.setHideNotch(on, of: display)
        displays = Screens.connected()
        onDisplays()
    }

    /// A cable in or out while the page shows.
    func refreshDisplays() {
        let now = Screens.connected()
        if now.map(\.id) != displays.map(\.id) || now.map(\.owner) != displays.map(\.owner)
            || now.map(\.hideNotch) != displays.map(\.hideNotch)
            || now.map(\.screen.frame) != displays.map(\.screen.frame) { displays = now }
    }

    let minDiskGB: Int
    let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    let maxMemoryGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)

    var onPrefs: () -> Void = {}
    var onHUD: () -> Void = {}
    var onRestart: () -> Void = {}
    var onLogs: () -> Void = {}
    var diagnostics: () -> Diagnostics = { Diagnostics(text: "No machine running") }

    init() {
        let flag = { (key: String, value: Bool) in UserDefaults.standard.object(forKey: key) as? Bool ?? value }
        cpus = Double(Bundled.cpus)
        memoryGB = Double(max(1, Bundled.memoryMiB / 1024))
        let disk = Int(Bundled.diskBytes >> 30)
        let size = (try? FileManager.default.attributesOfItem(atPath: Bundled.disk.path)[.size] as? NSNumber)?.intValue ?? 0
        // The disk only grows: never offer less than it is.
        minDiskGB = max(16, (size + (1 << 30) - 1) >> 30)
        diskGB = max(disk, minDiskGB)
        shares = Config.shares
        clipToLinux = Config.clipboardToLinux
        clipToMac = Config.clipboardToMac
        forwardPorts = Config.forwardPorts
        openOnMac = Config.openOnMac
        followTimeZone = flag("followTimeZone", true)
        followScrolling = flag("followScrolling", true)
        hud = d.bool(forKey: "hud")
        startAtLogin = Config.startAtLogin
    }

    var machine: MachineSettings {
        MachineSettings(cpus: Int(cpus), memoryMiB: Int(memoryGB) * 1024, diskBytes: UInt64(diskGB) << 30,
                        nativeBridgeInterface: nativeBridgeInterface, shares: shares)
    }

    var needsRestart: Bool { booted.map { $0 != machine } ?? false }

    /// Once a second while the window shows. Only what changed is set:
    /// setting a published value redraws the window whether or not it
    /// differs.
    func refresh() {
        Touch.shared.refreshEnrollment()
        if touchID != Touch.shared.enabled { touchID = Touch.shared.enabled }
        if tab == 6 { refreshDisplays() }
        if tab == 0 {
            let interfaces = LAN.hostInterfaces
            if interfaces != hostInterfaces { hostInterfaces = interfaces }
            let names = LAN.interfaceNames
            if names != interfaceNames { interfaceNames = names }
        }
        let keys = Permissions.keys
        if keys != keysAllowed { keysAllowed = keys }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic != microphone { microphone = mic }
        let permission = CameraDevices.permission
        if permission != cameraPermission {
            cameraPermission = permission
            Camera.shared.permissionChanged()
        }
        let cams = Camera.shared.devices.all
        if cams != cameras { cameras = cams }
        let pin = Camera.shared.devices.pin
        if pin != cameraPin { cameraPin = pin }
        let status = Camera.shared.status
        if status != cameraStatus { cameraStatus = status }
        let used = Config.diskUsedBytes
        if used != diskUsed { diskUsed = used }
        let h = d.bool(forKey: "hud")
        if h != hud { hud = h }
    }

    func addApp(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose applications Linux may open or bring to the front."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            panel.urls.forEach(MacApps.add)
            self.macApps = MacApps.all
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }

    func addFolder(in window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.message = "Choose folders for Linux to see under /mnt/mac."
        let add = { [weak self] (r: NSApplication.ModalResponse) in
            guard r == .OK, let self else { return }
            for url in panel.urls { Config.share(url, readOnly: false) }
            self.shares = Config.shares
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: add) } else { add(panel.runModal()) }
    }
}

/// The width of the second column's lists and notes.
private let noteWidth: CGFloat = 400

/// A row of the classic layout: a label ending in a colon at the right of
/// the first column, the controls in the second, and what they do in small
/// grey type under them.
private struct Row<Content: View>: View {
    let label: String
    let note: String?
    let content: Content

    init(_ label: String = "", note: String? = nil, @ViewBuilder content: () -> Content) {
        self.label = label
        self.note = note
        self.content = content()
    }

    var body: some View {
        LabeledContent {
            VStack(alignment: .leading, spacing: 5) {
                content
                if let note { Note(note) }
            }
        } label: {
            Text(label.isEmpty ? "" : "\(label):")
        }
        // More than the 5 points between a row's own controls, so the gap
        // between rows reads as one.
        .padding(.vertical, 4)
    }
}

/// Small grey type: what a control does.
private struct Note: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: noteWidth, alignment: .leading)
    }
}

/// A checkbox, and what it does under its title.
private struct Check: View {
    let title: String
    @Binding var isOn: Bool
    var note: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: $isOn)
            if let note { Note(note).padding(.leading, 20) }
        }
    }
}

/// The + and − under a list.
private struct PlusMinus: View {
    let add: () -> Void
    /// Nil while nothing that can go is selected.
    let remove: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Button(action: add) { Image(systemName: "plus").frame(width: 24, height: 20) }
            Divider().frame(height: 14)
            Button { remove?() } label: { Image(systemName: "minus").frame(width: 24, height: 20) }
                .disabled(remove == nil)
        }
        .buttonStyle(.borderless)
    }
}

/// A pane: the rows in two columns, its height whatever they come to, up
/// to what the screen has room for; past that it scrolls.
private struct Pane<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        ScrollView {
            Form { content }
                .formStyle(.columns)
                .padding(.vertical, 20)
                .fixedSize(horizontal: false, vertical: true)
                // Across the window, so the scroller is at its edge.
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: pageWidth)
        .frame(maxHeight: (NSScreen.main?.visibleFrame.height ?? 800) - 160)
    }
}

/// A line between groups that differ, as wide as the second column, so
/// the rows keep to the middle of the window.
private struct Separator: View {
    var body: some View { Divider().frame(width: noteWidth).padding(.vertical, 8) }
}

private struct RestartNote: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if model.needsRestart {
            Separator()
            Section {
                Row("Restart", note: "Linux is running with the earlier settings; the changes apply at its next start.") {
                    Button("Restart Linux") { model.onRestart() }
                }
            }
        }
    }
}

private struct MachineTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Pane {
            Section {
                Row("Processors", note: "Of \(model.maxCPUs) on this Mac.") {
                    HStack {
                        Slider(value: $model.cpus, in: 1...Double(model.maxCPUs), step: 1).labelsHidden().frame(width: 220)
                        Text("\(Int(model.cpus))").monospacedDigit()
                    }
                }
                Row("Memory", note: "Of \(model.maxMemoryGB) GB on this Mac. Linux takes it as it needs it and gives it back.") {
                    HStack {
                        Slider(value: $model.memoryGB, in: 2...Double(max(4, model.maxMemoryGB - 2)), step: 1).labelsHidden().frame(width: 220)
                        Text("\(Int(model.memoryGB)) GB").monospacedDigit()
                    }
                }
                Row("Disk", note: "\(Config.gigabytes(model.diskUsed)) used on the Mac. It can grow, not shrink.") {
                    HStack {
                        Text("\(model.diskGB) GB").monospacedDigit()
                        Stepper("Disk", value: $model.diskGB, in: model.minDiskGB...4096, step: 16).labelsHidden()
                    }
                }
            }
            Separator()
            Section {
                Row("Network", note: model.nativeBridgeInterface == nil
                    ? "Linux reaches the network through the Mac and cannot be reached from it."
                    : "Linux is visible on the local network. Port forwarding is off.") {
                    Picker("Network", selection: $model.nativeBridgeInterface) {
                        Text("Shared with macOS").tag(String?.none)
                        ForEach(model.hostInterfaces, id: \.self) { nic in
                            Text("Bridged via \(LAN.label(for: nic, names: model.interfaceNames))").tag(Optional(nic))
                        }
                        if let nic = model.nativeBridgeInterface, !model.hostInterfaces.contains(nic) {
                            Text("\(LAN.label(for: nic, names: model.interfaceNames)) unavailable").tag(Optional(nic))
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            Separator()
            Section {
                if let volume = Machines.current.encryptedVolume {
                    DiskAccess(volume: volume)
                    LoginAccess(model: model)
                } else {
                    Row("Encryption", note: "The disk is not encrypted. Choose encryption when creating a machine.") {
                        Text("Off")
                    }
                }
            }
            Separator()
            Section {
                Row("Login") { Check(title: "Open Underlay when I log in", isOn: $model.startAtLogin) }
            }
            RestartNote(model: model)
        }
    }
}

/// The encrypted disk's key in this Mac's keychain.
private struct DiskAccess: View {
    let volume: String
    @State private var saved = false
    @State private var confirming = false

    var body: some View {
        Row("Encryption", note: saved
            ? "This Mac's keychain opens the disk after Touch ID. Without that, and on any other computer, the passphrase does."
            : "This Mac has no key for the disk: the passphrase is asked for at each start.") {
            HStack {
                Text("On")
                if saved {
                    Button("Forget This Mac's Key…") { confirming = true }
                        .confirmationDialog("Forget the key for this disk?", isPresented: $confirming) {
                            Button("Forget Key", role: .destructive) {
                                do {
                                    try DiskLock.forget(volume)
                                    saved = false
                                    do {
                                        try LoginKey.forgetCurrent()
                                    } catch {
                                        NSLog("Underlay: couldn’t remove the saved Linux login password: %@", error.localizedDescription)
                                    }
                                    NotificationCenter.default.post(name: LoginKey.changed, object: nil)
                                } catch {
                                    NSLog("Underlay: couldn’t remove the saved disk key: %@", error.localizedDescription)
                                }
                            }
                        } message: {
                            Text("The disk passphrase will be required at startup. Any saved Linux login password is forgotten too.")
                        }
                }
            }
        }
        .onAppear { saved = DiskLock.hasKey(volume) }
    }
}

/// The optional Linux account password saved for the desktop keyring or wallet.
private struct LoginAccess: View {
    @ObservedObject var model: SettingsModel
    @State private var saved = false
    @State private var confirming = false

    var body: some View {
        Row("Linux password", note: saved
            ? "Saved in this Mac’s Keychain. Underlay releases it to Linux only after Touch ID unlocks the disk, so the desktop keyring or wallet opens automatically. A program running as root in Linux can read it, so don’t reuse another password."
            : "No Linux password is saved. The desktop keyring or wallet may stay locked at automatic login until you unlock it in Linux.") {
            HStack {
                Text(saved ? "Saved" : "Off")
                if saved {
                    Button("Forget Saved Password…") { confirming = true }
                        .confirmationDialog("Forget the saved Linux password?", isPresented: $confirming) {
                            Button("Forget Password", role: .destructive) {
                                do {
                                    try LoginKey.forgetCurrent()
                                    saved = false
                                } catch {
                                    NSLog("Underlay: couldn’t remove the saved Linux login password: %@", error.localizedDescription)
                                }
                            }
                        } message: {
                            Text("The desktop keyring or wallet will stay locked at automatic login until you unlock it in Linux.")
                        }
                }
            }
        }
        .onAppear { saved = LoginKey.currentHasSaved() }
        .onChange(of: model.touchID) { saved = LoginKey.currentHasSaved() }
        .onReceive(NotificationCenter.default.publisher(for: LoginKey.changed)) { _ in
            saved = LoginKey.currentHasSaved()
        }
    }
}

/// What the Mac shares with Linux, in three tabs: General (files,
/// the clipboard, the network), Apps and Devices.
private struct SharingTab: View {
    @ObservedObject var model: SettingsModel
    @AppStorage("sharingSegment") private var segment = 0

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $segment) {
                Text("General").tag(0)
                Text("Apps").tag(1)
                Text("Devices").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: noteWidth)
            .padding(.top, 16)
            Group {
                switch segment {
                case 1: AppsSegment(model: model)
                case 2: DevicesSegment(model: model)
                default: GeneralSegment(model: model)
                }
            }
        }
        .padding(20)
        .frame(width: pageWidth)
    }
}

/// One tab of a tab view: the rows in two columns, its height whatever
/// they come to.
private struct Segment<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        Form { content }
            .formStyle(.columns)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct GeneralSegment: View {
    @ObservedObject var model: SettingsModel
    @State private var folder: String?

    var body: some View {
        Segment {
            Section {
                Row("Folders", note: "Linux sees them under /mnt/mac, and its files there belong to your account in Linux. macOS may ask before Linux first reads Desktop, Documents or Downloads.") {
                    VStack(alignment: .leading, spacing: 0) {
                        List(selection: $folder) {
                            ForEach($model.shares) { $share in
                                HStack {
                                    Image(systemName: "folder").foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text((share.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                                        Text("/mnt/mac/\(share.name)").font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                                        if let message = model.liveShares?.messages[share.name] {
                                            Text(message).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Picker("", selection: $share.readOnly) {
                                        Text("Read and write").tag(false)
                                        Text("Read only").tag(true)
                                    }
                                    .labelsHidden().controlSize(.small).fixedSize()
                                }
                                .tag(share.id)
                            }
                        }
                        .listStyle(.bordered(alternatesRowBackgrounds: true))
                        .frame(width: noteWidth, height: 90)
                        .overlay {
                            if model.shares.isEmpty { Text("No folders are shared.").foregroundStyle(.secondary) }
                        }
                        PlusMinus(add: { model.addFolder(in: NSApp.keyWindow) }, remove: folder.map { path in {
                            model.shares.removeAll { $0.path == path }
                            folder = nil
                        } })
                        ForEach((model.booted?.shares ?? []) + (model.liveShares?.unconfirmed ?? [])) { old in
                            if !model.shares.contains(where: { $0.path == old.path && $0.name == old.name }) {
                                Text("\(old.name): \(model.liveShares?.messages[old.name] ?? "Linux still has access.")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(Array((model.liveShares?.messages ?? [:]).keys.sorted()), id: \.self) { name in
                            if model.liveShares?.canRetry(name) == true {
                                Button("Retry \(name)") { model.liveShares?.retry(name) }
                            }
                        }
                    }
                }
            }
            Separator()
            Section {
                Row("Clipboard") {
                    Check(title: "What I copy on the Mac can be pasted in Linux", isOn: $model.clipToLinux)
                    Check(title: "What I copy in Linux can be pasted on the Mac", isOn: $model.clipToMac)
                }
                Row("USB devices (Experimental)") {
                    USBSection(socket: model.booted != nil ? Bundled.usbSocket : nil)
                }
                Row("Network") {
                    Check(title: "Servers in Linux answer at localhost on the Mac",
                          isOn: Binding(get: { model.forwardPorts && model.nativeBridgeInterface == nil },
                                        set: { model.forwardPorts = $0 }),
                          note: model.nativeBridgeInterface == nil
                              ? "A program listening on a port in Linux (1024 and up) is reached at localhost and the same port on this Mac, and from nowhere else. Applies at the next start of Linux."
                              : "Off while Linux is bridged to the local network (Machine). Reach its servers at its own address.")
                        .disabled(model.nativeBridgeInterface != nil)
                }
            }
            RestartNote(model: model)
        }
    }
}

/// What Linux and the Mac's applications do for each other.
private struct AppsSegment: View {
    @ObservedObject var model: SettingsModel
    @State private var chosenApp: String?

    var body: some View {
        Segment {
            Section {
                Row("Finder") {
                    Check(title: "Linux can open web addresses and show shared files", isOn: $model.openOnMac,
                          note: "In Linux, mac-open opens a web address in the Mac's browser or shows a file from a shared folder in the Finder. Applies at the next start of Linux.")
                }
                if model.openOnMac {
                    Row("Applications", note: "Each appears in Linux's launcher, and mac-open --app opens it or brings it to the front; ⌃⌥⌘H comes back to Linux. Links of an application's own kind opened in Linux go to it. Applies at the next start of Linux.") {
                        VStack(alignment: .leading, spacing: 0) {
                            List(selection: $chosenApp) {
                                ForEach(model.macApps) { app in
                                    HStack {
                                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 18, height: 18)
                                        Text(app.name)
                                    }
                                    .tag(app.id)
                                }
                            }
                            .listStyle(.bordered(alternatesRowBackgrounds: true))
                            .frame(width: noteWidth, height: 72)
                            .overlay {
                                if model.macApps.isEmpty { Text("Linux can open no application on the Mac.").foregroundStyle(.secondary) }
                            }
                            PlusMinus(add: { model.addApp(in: NSApp.keyWindow) }, remove: chosenApp.map { id in {
                                MacApps.remove(id)
                                model.macApps = MacApps.all
                                chosenApp = nil
                            } })
                        }
                    }
                }
            }
            Separator()
            Section {
                Row("Notifications") {
                    Check(title: "Show Linux's notifications on the Mac", isOn: $model.noticesOnMac,
                          note: "While Linux is out of sight. A click on one comes back to Linux.")
                }
                Row("Media") {
                    Check(title: "Show what plays on the Mac in Linux", isOn: $model.mediaInLinux,
                          note: "Spotify and Music appear as a player there, for its media keys and panels. macOS asks once before Underlay may control each.")
                }
            }
            if Bundled.isBundle {
                Separator()
                Section {
                    Row("Terminal", note: "In the Mac's terminal, underlay opens a shell in the running Linux, and underlay followed by a command runs it there. From a shared folder it starts in the same folder. "
                        + (model.commandInstalled ? "Installed at \(Bundled.commandLink.path)." : "Installing links it at \(Bundled.commandLink.path).")) {
                        Button(model.commandInstalled ? "Install the Command Again" : "Install the Command") {
                            model.commandFailure = Bundled.installCommand()
                            model.commandInstalled = Bundled.commandInstalled
                        }
                        if let failure = model.commandFailure {
                            Text(failure).font(.system(size: 11)).foregroundStyle(.red)
                        }
                    }
                }
            }
            RestartNote(model: model)
        }
    }
}

/// What of the Mac's hardware and state Linux gets: the camera, the
/// microphone, Touch ID, and the settings Linux follows.
private struct DevicesSegment: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Segment {
            if Bundled.isBundle {
                CameraSection(model: model)
                Separator()
            }
            Section {
                Row("Microphone", note: "For Linux apps that record.") {
                    switch model.microphone {
                    case .authorized:
                        Label("Allowed", systemImage: "checkmark.circle.fill").symbolRenderingMode(.multicolor)
                    case .notDetermined:
                        Button("Allow") {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                DispatchQueue.main.async { model.refresh() }
                            }
                        }
                    default:
                        Button("Open System Settings") { Permissions.openMicrophoneSettings() }
                    }
                }
                Row("Touch ID") {
                    Check(title: "Use Touch ID for sudo, password prompts and the lock screen", isOn: $model.touchID,
                          note: Touch.shared.available
                        ? "Covers sudo, system prompts and the lock screen. To type the password instead, dismiss the Touch ID prompt. Turning it off forgets any saved Linux login password."
                        : "Touch ID isn't set up on this Mac, so Linux asks for its password.")
                        .disabled(!Touch.shared.available && !model.touchID)
                }
            }
            Separator()
            Section {
                Row("Follow the Mac", note: "Battery, displays and the trackpad's size always come from the Mac.") {
                    Check(title: "Time zone", isOn: $model.followTimeZone, note: "Linux's clock moves with the Mac's when you travel.")
                    Check(title: "Scroll direction", isOn: $model.followScrolling, note: "Natural scrolling as set in System Settings.")
                }
            }
        }
    }
}

private struct CameraSection: View {
    @ObservedObject var model: SettingsModel

    /// What Linux is doing with the camera, under the picker. Nothing while
    /// the sharing is off or macOS has not allowed the camera.
    private var status: String? {
        switch model.cameraStatus {
        case .off, .needsPermission: return nil
        case .noCamera: return "The Mac has no camera to share."
        case .waiting: return "Waiting for Linux."
        case .shared(let name): return "Linux has “\(name)”. No Linux app is using it."
        case .streaming(let name): return "A Linux app is using “\(name)”."
        case .unavailable(let reason): return "Linux cannot share the camera: \(reason)."
        case .failed(let reason): return "Sharing stopped: \(reason). Turn it off and on to try again."
        }
    }

    var body: some View {
        Section {
            Row("Camera") {
                Check(title: "Linux can use the Mac's camera", isOn: $model.camera,
                      note: "The camera turns on only while a Linux app uses it. Linux sees it under the Mac camera's name.")
            }
            if model.camera {
                if model.cameraPermission != .granted {
                    Row("Access", note: "For Linux apps that use a camera.") {
                        if model.cameraPermission == .undetermined {
                            Button("Allow") {
                                CameraDevices.askPermission {
                                    Camera.shared.permissionChanged()
                                    model.refresh()
                                }
                            }
                        } else {
                            Button("Open System Settings") { CameraDevices.openSettings() }
                        }
                    }
                }
                Row("Device") {
                    Picker("", selection: $model.cameraPin) {
                        Text("Automatic").tag(String?.none)
                        ForEach(model.cameras, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                        if let pin = model.cameraPin, !model.cameras.contains(where: { $0.id == pin }) {
                            Text("Pinned camera (not connected)").tag(Optional(pin))
                        }
                    }
                    .labelsHidden().fixedSize()
                    if let status { Note(status).lineLimit(3) }
                }
            }
        }
    }
}

/// Whose each connected display is. The arrangement is the one made in
/// System Settings, drawn to scale; a display is given over by a click on
/// it or by its row.
private struct DisplaysTab: View {
    @ObservedObject var model: SettingsModel

    private func arrangement(in size: CGSize) -> some View {
        let frames = model.displays.map(\.screen.frame)
        let all = frames.reduce(frames.first ?? .zero) { $0.union($1) }
        let k = all.width > 0 && all.height > 0
            ? min((size.width - 24) / all.width, (size.height - 24) / all.height) : 1
        let ox = (size.width - all.width * k) / 2, oy = (size.height - all.height * k) / 2
        return ZStack(alignment: .topLeading) {
            ForEach(model.displays) { d in
                let f = d.screen.frame
                let linux = d.owner == .linux
                Button {
                    model.give(d.id, to: d.owner.other)
                } label: {
                    VStack(spacing: 2) {
                        Text(d.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                        Text(linux ? "Linux" : "macOS").font(.system(size: 10))
                    }
                    .padding(.horizontal, 4)
                    .frame(width: max(f.width * k - 4, 1), height: max(f.height * k - 4, 1))
                    .foregroundStyle(linux ? Color.primary : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(linux ? Color.primary.opacity(0.16) : Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(linux ? Color.primary : Color.primary.opacity(0.3), lineWidth: 1.5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!choice)
                .accessibilityLabel("\(d.name), \(linux ? "Linux" : "macOS")")
                .accessibilityHint("Gives the display to the other system")
                // AppKit's y grows upwards from the main screen's bottom.
                .offset(x: ox + (f.minX - all.minX) * k + 2, y: oy + (all.maxY - f.maxY) * k + 2)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    private func owner(_ d: ConnectedDisplay) -> Binding<Owner> {
        Binding(get: { d.owner }, set: { model.give(d.id, to: $0) })
    }

    /// With one display there is nothing to choose: it is Linux's, and
    /// the way to macOS is the key for that.
    private var choice: Bool { model.displays.count > 1 }

    var body: some View {
        Pane {
            Section {
                Row("Arrangement", note: choice
                    ? "With displays of both, the pointer goes from one system to the other at the edge between them, and the keys go with it. Displays are arranged in System Settings."
                    : "One display is connected, and it shows Linux. With another connected, each can be given to Linux or left to macOS.") {
                    arrangement(in: CGSize(width: noteWidth, height: 150))
                        // The label at its top, as beside a line of text.
                        .alignmentGuide(.firstTextBaseline) { $0[.top] + 13 }
                }
                ForEach(model.displays) { d in
                    if choice {
                        let m = Screens.mode(d.screen, hideNotch: d.hideNotch, cap: model.capScanoutToPanel)
                        Row(d.name, note: "\(m.width) × \(m.height)") {
                            Picker("", selection: owner(d)) {
                                Text("Linux").tag(Owner.linux)
                                Text("macOS").tag(Owner.mac)
                            }
                            .labelsHidden().pickerStyle(.segmented).fixedSize()
                        }
                    }
                    // Under its own display's row; a lone panel has it too.
                    if Screens.notchInset(d.screen) > 0 {
                        let m = Screens.mode(d.screen, hideNotch: true, cap: model.capScanoutToPanel)
                        Row(choice ? "" : d.name) {
                            Check(title: "Hide the notch on \(d.name)",
                                  isOn: Binding(get: { d.hideNotch }, set: { model.hideNotch(d.id, $0) }),
                                  note: "Keeps the Linux desktop below the camera notch, at \(m.width) × \(m.height).")
                        }
                    }
                }
            }
            Separator()
            Section {
                Row("New displays", note: "Where a display connected for the first time goes.") {
                    Picker("", selection: $model.newDisplayOwner) {
                        Text("Linux").tag(Owner.linux)
                        Text("macOS").tag(Owner.mac)
                    }
                    .labelsHidden().fixedSize()
                }
                if choice {
                    Row("Shortcut", note: "Gives the pointer's display to the other system.") { Chord(key: "D") }
                }
                Row("Resolution") {
                    Check(title: "Limit to the panel's pixels", isOn: $model.capScanoutToPanel,
                          note: "In a scaled mode (“Looks like 3200 × 1800” on a 4K panel) macOS draws at twice that size. Linux then gets the panel's own pixels instead, which is fewer to render and send.")
                }
            }
            RestartNote(model: model)
        }
    }
}

private struct KeysTab: View {
    @ObservedObject var model: SettingsModel

    private let keys = [
        ("H", "Back to macOS, and back to Linux"),
        (",", "Settings"),
        ("S", "Suspend Linux"),
        ("R", "Restart Linux"),
        ("Q", "Shut Linux down and quit"),
        ("D", "The pointer's display to the other system"),
        ("F", "Frame rate and stutter"),
    ]

    private var allowed: some View {
        Label("Allowed", systemImage: "checkmark.circle.fill").symbolRenderingMode(.multicolor)
    }

    private var shortcutsNote: String {
        let note = "Sends ⌘Tab, ⌘Space and Mission Control's keys to Linux. macOS calls this \(Permissions.systemSettingsName)."
        guard Permissions.requiresFullAccess, !model.keysAllowed else { return note }
        return note + " In System Settings, click +, choose Underlay, then choose Override System Protections."
    }

    var body: some View {
        Pane {
            Section {
                Row("Shortcuts", note: "Every other key goes to Linux. Hold ⌃⌥⌘ for a moment to see this list over Linux.") {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                        ForEach(keys, id: \.0) { key in
                            GridRow {
                                Chord(key: key.0)
                                Text(key.1)
                            }
                        }
                    }
                }
            }
            Separator()
            Section {
                Row("System shortcuts", note: shortcutsNote) {
                    if model.keysAllowed { allowed } else { Button("Allow") { Permissions.askKeys() } }
                }
            }
        }
    }
}

private struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel
    @State private var report: Diagnostics?

    var body: some View {
        Pane {
            Section {
                Row("Statistics") {
                    Check(title: "Show frame statistics", isOn: $model.hud, note: "Frame rate and stutter in a corner of the screen.")
                }
            }
            Separator()
            Section {
                Row("Logs", note: "Linux's console and the virtual machine's own log.") {
                    Button("Show in Finder") { model.onLogs() }
                    Button("Diagnostic Report…") { report = model.diagnostics() }
                }
                Row("Disk", note: (Bundled.disk.path as NSString).abbreviatingWithTildeInPath) {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundled.disk]) }
                }
            }
        }
        .sheet(item: $report) { DiagnosticPreview(report: $0) }
    }
}

/// The panes, in the order the toolbar shows them, each with the height its
/// window takes. The numbers are the ones `SettingsModel.tab` has always
/// carried.
private let pages: [(tab: Int, name: String, symbol: String)] = [
    (0, "Machine", "cpu"),
    (1, "Sharing", "folder"),
    (6, "Displays", "display.2"),
    (3, "Keys", "keyboard"),
    (4, "Advanced", "gearshape.2"),
]

private let pageWidth: CGFloat = 660

/// Escape and ⌘. close it, as any settings window.
private final class SettingsPanel: NSWindow {
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

/// The settings as macOS draws its own: a pane for each tab of a
/// preferences toolbar, the window fitting itself to each, and closing is
/// the only thing it does besides.
final class SettingsWindow: NSObject, NSWindowDelegate, NSToolbarDelegate {
    let model = SettingsModel()
    let window: NSWindow
    var onClose: () -> Void = {}
    private var hosts: [Int: NSViewController] = [:]
    private var shown: Int?
    private var watch: AnyCancellable?
    private var tick: Timer?

    override init() {
        window = SettingsPanel(contentRect: NSRect(x: 0, y: 0, width: pageWidth, height: 400),
                               styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        let toolbar = NSToolbar(identifier: "Settings")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar
        // Not .preference: it centres the tabs and has no room for a gap.
        window.toolbarStyle = .expanded
        select(model.tab)
        window.center()
        watch = model.$tab.removeDuplicates().sink { [weak self] in self?.select($0) }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            if self?.window.isVisible == true { self?.model.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        tick = t
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        model.refresh()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { onClose() }

    private func page(_ tab: Int) -> some View {
        Group {
            switch tab {
            case 0: MachineTab(model: model)
            case 1: SharingTab(model: model)
            case 3: KeysTab(model: model)
            case 6: DisplaysTab(model: model)
            default: AdvancedTab(model: model)
            }
        }
        .toggleStyle(.checkbox)
        // Graphite, as with no accent colour.
        .tint(.gray)
    }

    /// Empties the window, resizes it to the pane, then shows the pane and
    /// its name: nothing is drawn half way.
    private func select(_ tab: Int) {
        guard let p = pages.first(where: { $0.tab == tab }) ?? pages.first, p.tab != shown else { return }
        shown = p.tab
        window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(String(p.tab))
        let host = hosts[p.tab] ?? {
            let h = NSHostingController(rootView: page(p.tab))
            // The window follows the pane as rows come and go.
            h.sizingOptions = .preferredContentSize
            hosts[p.tab] = h
            return h
        }()
        let size = NSSize(width: pageWidth, height: host.view.fittingSize.height)
        if window.isVisible, let now = window.contentView?.frame.size {
            window.contentViewController = nil
            window.contentView = NSView(frame: NSRect(origin: .zero, size: now))
            var frame = window.frame
            frame.size.height += size.height - now.height
            frame.size.width += size.width - now.width
            frame.origin.y = window.frame.maxY - frame.height
            window.setFrame(frame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
        host.view.frame.size = size
        window.contentViewController = host
        window.setContentSize(size)
        window.title = p.name
    }

    @objc private func pick(_ item: NSToolbarItem) { model.tab = item.tag }

    private var ids: [NSToolbarItem.Identifier] { pages.map { NSToolbarItem.Identifier(String($0.tab)) } }
    /// The tabs from the left edge, and Advanced alone at the right.
    /// An 8-point space at each end keeps the tabs off the window's edges.
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ids + [.flexibleSpace, .space]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.space] + ids.dropLast() + [.flexibleSpace] + ids.suffix(1) + [.space]
    }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let p = pages.first(where: { String($0.tab) == id.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = p.name
        item.image = NSImage(systemSymbolName: p.symbol, accessibilityDescription: p.name)
        item.tag = p.tab
        item.target = self
        item.action = #selector(pick(_:))
        return item
    }
}
