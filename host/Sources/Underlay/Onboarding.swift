// The first run: before the guest's first boot, a window that says what
// Underlay is, asks for the Linux account (which the agent hands to the
// guest's first-boot service, so nothing is typed on a console), walks
// through the two permissions the app can use, asks what of the Mac's to
// share, names the keys that stay with the app, and then makes the disk
// where its progress can be seen. Shown when there is no disk yet, after
// the opening (Intro.swift), as a pane of glass over its stars that comes
// up around the opening's mark;
// `--onboarding` shows it in a development run.
import AppKit
import AVFoundation
import SwiftUI

struct FirstAccount {
    let name: String
    let password: String
    let autologin: Bool
    let desktop: Desktop
    /// The guest's host name; empty leaves the image's.
    var host = ""

    /// The rules useradd and the guest's firstboot hold a name to.
    static func nameProblem(_ n: String) -> String? {
        if n.isEmpty { return "" }
        guard n.count <= 32, let first = n.unicodeScalars.first,
              CharacterSet.lowercaseLetters.contains(first) || first == "_",
              n.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" })
        else { return "Lower-case letters, digits, - and _, starting with a letter." }
        let taken = ["root", "bin", "daemon", "mail", "ftp", "http", "nobody", "dbus", "polkitd", "alpm", "git", "avahi"]
        if taken.contains(n) || n.hasPrefix("systemd-") { return "\(n) is one of the system's own." }
        return nil
    }
}

/// What the guest sets itself up with on its first boot (setup-desktop in
/// the guest package); the raw values are the protocol's.
enum Desktop: UInt8, CaseIterable {
    case plasma = 2, hyprland = 1, gnome = 3, none = 0

    var title: String {
        switch self {
        case .plasma: "KDE Plasma"
        case .hyprland: "Hyprland"
        case .gnome: "GNOME"
        case .none: "None"
        }
    }

    var line: String {
        switch self {
        case .plasma: "Fedora KDE Plasma Desktop: panel, windows, settings for everything."
        case .hyprland: "Tiling and keyboard first, with a bar, a launcher and a terminal."
        case .gnome: "Fedora Workstation, with GNOME: quiet and simple, made around the trackpad."
        case .none: "The console. Add what you like with dnf."
        }
    }

    /// The desktops offered on the Fedora machine this fork builds.
    static let offered: [Desktop] = [.plasma, .gnome, .none]

    init?(name: String) {
        guard let d = Desktop.allCases.first(where: { "\($0)" == name }) else { return nil }
        self = d
    }
}

final class OnboardingModel: ObservableObject {
    static let steps = ["Welcome", "Account", "Desktop", "Permissions", "Sharing", "Keys"]
    static let setup = 6

    @Published var page = 0
    @Published var name = FirstAccount.nameProblem(NSUserName()) == nil ? NSUserName() : ""
    @Published var password = ""
    @Published var again = ""
    @Published var autologin = true {
        didSet { if !autologin { saveLogin = false } }
    }
    @Published var desktop = Desktop.plasma {
        didSet { if desktop == .none || desktop == .hyprland { saveLogin = false } }
    }
    @Published var encrypt = false {
        didSet {
            if !encrypt {
                encryption = nil
                saveLogin = false
            }
        }
    }
    /// Whether to save the Linux account password in the Mac's Keychain
    /// for the desktop keyring or wallet after Touch ID unlocks the disk.
    @Published var saveLogin = false
    /// The disk key and passphrase chosen for this new encrypted machine.
    var encryption: DiskCreation?
    var canSaveLogin: Bool {
        autologin && encrypt && DiskLock.touchAvailable && (desktop == .plasma || desktop == .gnome)
    }

    @Published var keysAllowed = Permissions.keys
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    /// The Accessibility list was opened from here: say what to do there.
    @Published var askedKeys = false

    @Published var shareHome = false
    @Published var folders: [URL] = []
    @Published var readOnly = false
    @Published var clipboard = true

    @Published var progress = 0.0
    @Published var status = "Getting ready"
    @Published var failure: String?
    /// Sets up again after a failure.
    var retry: (() -> Void)?
    /// Whether the Fedora cloud image is built on first run.
    let downloads = ImageBuild.available

    var onStart: () -> Void = {}
    /// Where the Welcome page draws the mark, in the window's content.
    var markFrame = CGRect.zero

    /// Why the account will not do; "" when it is only unfinished.
    var accountProblem: String? {
        if let why = FirstAccount.nameProblem(name) { return why }
        if password.isEmpty { return "" }
        if password.contains(where: \.isNewline) { return "The password cannot have a line break." }
        if password.utf8.count > 1024 || password.contains("\0") { return "The password can be up to 1,024 bytes on a single line." }
        if password != again { return again.isEmpty ? "" : "The passwords differ." }
        return nil
    }

    /// The way back to macOS was pressed on its page: Linux does not start
    /// for someone who has not found the key that leaves it.
    @Published var pressedBack = false

    /// The button, other than the default one, that has focus: Return
    /// presses it rather than the default.
    @Published var focusedButton: UUID?
    var defaultAction: KeyboardShortcut? { focusedButton == nil ? .defaultAction : nil }

    var canContinue: Bool {
        switch page {
        case 1: accountProblem == nil
        case Self.setup - 1: pressedBack
        default: true
        }
    }

    var shared: [(path: String, mount: String)] {
        var taken: [String] = []
        let urls = (shareHome ? [FileManager.default.homeDirectoryForCurrentUser] : []) + folders
        return urls.map { url in
            let n = SharedFolder.name(for: url.path, taken: taken)
            taken.append(n)
            return ((url.path as NSString).abbreviatingWithTildeInPath, "/mnt/mac/\(n)")
        }
    }

    func next() {
        guard canContinue else { return }
        page += 1
        if page == Self.setup { onStart() }
    }

    func refresh() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic != microphone { microphone = mic }
        let keys = Permissions.keys
        guard keys != keysAllowed else { return }
        keysAllowed = keys
        if keys, askedKeys {
            // Back from System Settings with the switch on. Leave System
            // Settings in front until the person comes back.
            askedKeys = false
        }
    }
}

final class Onboarding: NSObject, NSWindowDelegate {
    /// Makes the disk, reporting how far it is (0 to 1) and what it is
    /// doing, off the main thread. `encryption` makes it a LUKS2 volume.
    typealias Prepare = (DiskCreation?, @escaping (Double, String) -> Void) throws -> Void

    private let window: NSWindow
    private let host: NSHostingController<OnboardingView>
    private let prepare: Prepare?
    private let done: (FirstAccount) -> Void
    private let model = OnboardingModel()

    init(prepare: Prepare?, done: @escaping (FirstAccount) -> Void) {
        self.prepare = prepare
        self.done = done
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 500),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        host = NSHostingController(rootView: OnboardingView(model: model, window: window))
        super.init()
        window.title = "Underlay"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        // The window is a pane of glass, dark as the night it is shown
        // against; it keeps its size, and the view fills it, title bar
        // included.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: .darkAqua)
        host.sizingOptions = []
        let glass = NSGlassEffectView()
        glass.cornerRadius = 26
        glass.contentView = host.view
        window.contentView = glass
        // Tab finds the fields only if AppKit builds the key loop: SwiftUI
        // builds it for the windows it owns, not for this one.
        window.autorecalculatesKeyViewLoop = true
        // An empty toolbar: the buttons sit as far in from the corner as
        // the glass's rounding needs, as on the system's own windows.
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 620, height: 500))
        model.onStart = { [weak self] in self?.setUp() }
        if prepare == nil { model.status = "Starting Linux" }
    }

    /// For Snapshots.swift: one page, as it first shows.
    var windowNumber: Int { window.windowNumber }
    func show(page n: Int) {
        model.page = n
        if !window.isVisible { window.orderBack(nil) }
    }

    /// For Remote.swift: the account given, every other page as it comes.
    func fill(name n: String, password p: String, desktop d: Desktop) {
        model.pressedBack = true
        model.desktop = d
        model.name = n
        model.password = p
        model.again = p
        model.page = OnboardingModel.setup
        setUp()
    }

    /// In place but not yet seen, so that its mark has a place on the
    /// screen (Intro.swift flies the opening's mark there).
    func place() {
        guard !window.isVisible else { return }
        window.center()
        window.alphaValue = 0
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(activationChanged), name: name, object: nil)
        }
        activationChanged()
        window.orderFront(nil)
        host.view.layoutSubtreeIfNeeded()
    }

    /// Over the opening's stars while Underlay is in front, which are over
    /// every other app's windows; an ordinary window while another app is,
    /// so that System Settings, from the Permissions page, is seen.
    @objc private func activationChanged() {
        window.level = NSApp.isActive ? Intro.windowLevel : .normal
    }

    /// The Welcome page's mark, on the screen.
    var markOnScreen: NSRect? {
        guard model.markFrame.width > 0 else { return nil }
        return window.convertToScreen(host.view.convert(model.markFrame, to: nil))
    }

    func start() {
        place()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.6
            window.animator().alphaValue = 1
        }
    }

    /// Closing the window rather than starting quits: there is nothing to
    /// run yet.
    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    /// Keeps what was chosen, unpacks the disk, and hands over to the guest.
    private func setUp() {
        if model.shareHome {
            Config.share(FileManager.default.homeDirectoryForCurrentUser, readOnly: model.readOnly)
        }
        for f in model.folders { Config.share(f, readOnly: model.readOnly) }
        Config.clipboardToLinux = model.clipboard
        Config.clipboardToMac = model.clipboard

        let account = FirstAccount(name: model.name, password: model.password, autologin: model.autologin,
                                   desktop: model.desktop)
        let encryption = model.encrypt ? model.encryption : nil
        let saveLogin = model.saveLogin && model.canSaveLogin && encryption?.remember == true
        model.password = ""
        model.again = ""
        let finish = { [self] in
            model.progress = 1
            model.status = "Starting Linux"
            window.delegate = nil
            window.close()
            done(account)
        }
        guard let prepare else { return finish() }
        model.failure = nil
        model.retry = { [weak self] in self?.setUp() }
        var shown = ""
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try prepare(encryption) { fraction, status in
                    // A report per megabyte; the window needs one per change.
                    let text = "\(Int(fraction * 100)) \(status)"
                    guard text != shown else { return }
                    shown = text
                    DispatchQueue.main.async { [self] in
                        model.progress = fraction
                        model.status = status
                    }
                }
                DispatchQueue.main.async { [self] in
                    if let encryption { DiskLock.shared.created(encryption) }
                    if saveLogin, let id = Machines.loginCredentialID() {
                        do {
                            try LoginKey.save(id, name: account.name, password: account.password)
                        } catch {
                            let alert = NSAlert()
                            alert.messageText = "Couldn’t save your Linux password"
                            alert.informativeText = "The desktop keyring or wallet may still ask for it at startup. You can unlock it in Linux."
                            alert.runModal()
                        }
                    } else if let id = Machines.current.credentialID {
                        do {
                            try LoginKey.forget(id)
                        } catch {
                            NSLog("Underlay: couldn’t forget the earlier saved Linux login password: %@", error.localizedDescription)
                        }
                    }
                    finish()
                }
            } catch {
                DispatchQueue.main.async { [self] in model.failure = error.localizedDescription }
            }
        }
    }
}

// MARK: The window
//
// One quiet column: a title, a line under it, what the page asks, and one
// button that matters. Groups and buttons are Liquid Glass, and nothing is
// in an accent colour: switches are graphite grey, and what is on or done
// shows in the text's own colours.

private struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    let window: NSWindow
    @State private var choosingPassphrase = false
    @FocusState private var continueFocused: Bool
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private func back() { model.page -= 1 }

    private func refocus() {
        DispatchQueue.main.async {
            // Continue cannot take it while it is disabled; not Back either.
            if model.canContinue { continueFocused = true } else { window.makeFirstResponder(nil) }
        }
    }

    private func advance() {
        if model.page == OnboardingModel.setup - 1 && model.encrypt {
            choosingPassphrase = true
        } else {
            model.next()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                switch model.page {
                case 0: Welcome(model: model)
                case 1: Account(model: model)
                case 2: DesktopPage(model: model)
                case 3: PermissionsPage(model: model)
                case 4: Sharing(model: model, window: window)
                case 5: Keys(model: model)
                default: SetUp(model: model)
                }
            }
            .frame(width: 420, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: model.page == 0 || model.page == OnboardingModel.setup ? .center : .top)
            .padding(.top, model.page == 0 || model.page == OnboardingModel.setup ? 0 : 56)
            if model.page < OnboardingModel.setup {
                ZStack {
                    HStack(spacing: 7) {
                        ForEach(0..<OnboardingModel.steps.count, id: \.self) { i in
                            Circle().fill(i == model.page ? Color.primary.opacity(0.55) : Color.primary.opacity(0.14))
                                .frame(width: 6, height: 6)
                        }
                    }
                    GlassEffectContainer {
                        HStack {
                            if model.page > 0 {
                                Button("Back", action: back).buttonStyle(.glass).controlSize(.large).tabbable(button: true, back)
                            }
                            Spacer()
                            Button(model.page == OnboardingModel.setup - 1
                                   ? (model.encrypt ? "Set Passphrase…" : "Start Linux")
                                   : "Continue", action: advance)
                            .buttonStyle(.glass).controlSize(.large).fontWeight(.semibold)
                            .keyboardShortcut(model.defaultAction)
                            .tabbable(advance, focus: $continueFocused)
                            .disabled(!model.canContinue)
                        }
                    }
                }
                .padding(.horizontal, 28).padding(.bottom, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        // A page's controls come and go, and focus would fall on Back, which
        // Return now presses. It goes to Continue, but the Account page's
        // own fields take it.
        .onChange(of: model.page) { _, page in if page != 1 { refocus() } }
        .onChange(of: model.canContinue) { _, _ in if model.page != 1 { refocus() } }
        .sheet(isPresented: $choosingPassphrase) { EncryptionSheet(model: model).environmentObject(model) }
        .onReceive(tick) { _ in model.refresh() }
        .environmentObject(model)
    }
}

extension View {
    /// Puts a control in the Tab order, and lets Space press it, when System
    /// Settings has Keyboard navigation off (its default): AppKit then leaves
    /// buttons and switches out of the order, and with them whole pages.
    /// With it on they are in already. A `button` is also pressed by Return
    /// while it has focus, as the page's default button is when none does.
    fileprivate func tabbable(button: Bool = false, _ press: @escaping () -> Void,
                              focus: FocusState<Bool>.Binding? = nil) -> some View {
        modifier(Tabbable(button: button, press: press, focus: focus))
    }
}

private struct Tabbable: ViewModifier {
    @EnvironmentObject var model: OnboardingModel
    @FocusState private var ownFocus: Bool
    @State private var id = UUID()
    let button: Bool
    let press: () -> Void
    /// Where the caller keeps the focus, to set it.
    var focus: FocusState<Bool>.Binding?

    private var focused: FocusState<Bool>.Binding { focus ?? $ownFocus }

    @ViewBuilder func body(content: Content) -> some View {
        if NSApp.isFullKeyboardAccessEnabled {
            tracked(content)
        } else {
            tracked(content.focusable().onKeyPress(.space) { press(); return .handled })
        }
    }

    private func tracked(_ content: some View) -> some View {
        content
            .focused(focused)
            .onKeyPress(.return) {
                guard button else { return .ignored }
                press()
                return .handled
            }
            .onChange(of: focused.wrappedValue) { _, now in
                guard button else { return }
                if now { model.focusedButton = id } else if model.focusedButton == id { model.focusedButton = nil }
            }
            .onDisappear { if model.focusedButton == id { model.focusedButton = nil } }
    }
}

private struct Heading: View {
    let title: String
    let lead: String

    init(_ title: String, _ lead: String) {
        self.title = title
        self.lead = lead
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 22, weight: .semibold))
            Text(lead).font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 26)
    }
}

/// Rows that belong together, with hairlines between them, on one pane of
/// glass.
private struct Rows<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct Hairline: View {
    var body: some View { Divider().opacity(0.6).padding(.leading, 14) }
}

private struct Welcome: View {
    let model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            Mark(size: 112)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.markFrame = $0 }
            Text("Underlay").font(.system(size: 28, weight: .semibold)).padding(.top, 18)
            Text("Fedora on your Mac, full screen,\nas if it were installed on it.")
                .font(.system(size: 14)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(3)
                .padding(.top, 8)
            Text("A few questions first. Nothing of your Mac's is shared unless you say so.")
                .font(.system(size: 12)).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                .padding(.top, 28)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct Account: View {
    @ObservedObject var model: OnboardingModel
    @FocusState private var focus: Int?

    private func field(_ label: String, @ViewBuilder _ control: () -> some View) -> some View {
        HStack {
            Text(label).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
            control().textFieldStyle(.plain).font(.system(size: 13))
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    var body: some View {
        Heading("Your Linux account", "It can use sudo. Root has no password of its own.")
        Rows {
            field("Name") { TextField("", text: $model.name).focused($focus, equals: 0) }
            Hairline()
            field("Password") { SecureField("", text: $model.password).focused($focus, equals: 1) }
            Hairline()
            field("Once more") { SecureField("", text: $model.again).focused($focus, equals: 2) }
        }
        Text(model.accountProblem ?? "").font(.system(size: 12)).foregroundStyle(.red).frame(height: 16).padding(.top, 6)
        Toggle(isOn: $model.autologin) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Log in automatically").font(.system(size: 13))
                Text("Your Mac asked for your password already. sudo still asks.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).tint(.gray).controlSize(.small).padding(.top, 10)
        .tabbable { model.autologin.toggle() }
        Toggle(isOn: $model.encrypt) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Encrypt Linux's disk").font(.system(size: 13))
                Text(model.encrypt
                     ? "You'll choose a separate disk passphrase on the next step."
                     : "The Linux account password does not encrypt the disk.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).tint(.gray).controlSize(.small).padding(.top, 10)
        .tabbable { model.encrypt.toggle() }
        .onAppear { focus = model.name.isEmpty ? 0 : 1 }
        if model.canSaveLogin {
            Toggle(isOn: $model.saveLogin) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Save my Linux password for the keyring or wallet").font(.system(size: 13))
                    Text("In this Mac’s Keychain. Released after Touch ID unlocks the disk to open the desktop keyring or wallet. Linux can read it, so use a Linux-only password.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).tint(.gray).controlSize(.small).padding(.top, 10)
            .tabbable { model.saveLogin.toggle() }
        }
    }
}

/// Keeps the recovery credential out of the account model.
private struct EncryptionSheet: View {
    @ObservedObject var model: OnboardingModel
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var remember = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    private func create() {
        do {
            let keys = try DiskCreation(passphrase: passphrase, remember: remember || model.saveLogin)
            passphrase = ""
            confirmation = ""
            model.encryption = keys
            dismiss()
            model.next()
        } catch {
            failure = "Couldn’t generate a disk key. Try again."
        }
    }

    var body: some View {
        let problem = DiskCreation.problem(passphrase, confirmation)
        VStack(alignment: .leading, spacing: 16) {
            Label("Encrypt the Linux disk", systemImage: "lock.shield")
                .font(.title2.bold())
            Text("Use at least eight characters. Store the passphrase safely. Underlay can’t recover it.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Disk passphrase", text: $passphrase).focused($focused)
            SecureField("Confirm disk passphrase", text: $confirmation)
            if DiskLock.touchAvailable {
                Toggle("Save a key in Keychain for Touch ID", isOn: Binding(
                    get: { remember || model.saveLogin },
                    set: { if !model.saveLogin { remember = $0 } }
                ))
                .toggleStyle(.switch).tint(.gray).controlSize(.small)
                .tabbable { remember.toggle() }
                .disabled(model.saveLogin)
                if model.saveLogin {
                    Text("Required to release the saved Linux password after Touch ID unlocks the disk.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Changing your Linux password won’t change the disk passphrase.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let message = failure ?? problem, !message.isEmpty {
                Text(message).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Back", action: dismiss.callAsFunction).buttonStyle(.glass).keyboardShortcut(.cancelAction)
                    .tabbable(button: true, dismiss.callAsFunction)
                Button("Create Encrypted Machine", action: create)
                    .buttonStyle(.glass).fontWeight(.semibold)
                    .keyboardShortcut(model.defaultAction).tabbable(create).disabled(problem != nil)
            }
        }
        .padding(24).frame(width: 440)
        .onAppear { focused = true }
    }
}

private struct DesktopPage: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        Heading("Your desktop", "Set up for you with sound, network and a browser, and a starting configuration that is yours to change.")
        Rows {
            ForEach(Array(Desktop.offered.enumerated()), id: \.element) { i, d in
                if i > 0 { Hairline() }
                let choose = { model.desktop = d }
                Button(action: choose) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.title).font(.system(size: 13, weight: .medium))
                            Text(d.line).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                            .opacity(model.desktop == d ? 1 : 0)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .tabbable(button: true, choose)
            }
        }
        Text(model.desktop == .none
             ? "Nothing more is downloaded. A console has no desktop keyring or wallet to unlock."
             : "Downloaded from Fedora's repositories when Linux first starts: a gigabyte or two, a few minutes.")
            .font(.system(size: 12)).foregroundStyle(.tertiary).padding(.top, 12)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PermissionsPage: View {
    @ObservedObject var model: OnboardingModel

    private func row(_ title: String, _ text: String, allowed: Bool, button: String,
                     action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if allowed {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(.secondary)
            } else {
                Button(button, action: action).buttonStyle(.glass).controlSize(.small).tabbable(button: true, action)
            }
        }
        .padding(14)
    }

    var body: some View {
        Heading("Permissions", "macOS asks before an app may do these. Both are optional.")
        Rows {
            row("System shortcuts",
                "⌘Tab, ⌘Space and Mission Control's keys go to Linux. macOS calls this \(Permissions.systemSettingsName).",
                allowed: model.keysAllowed, button: "Allow") {
                model.askedKeys = true
                Permissions.askKeys()
            }
            if model.askedKeys && !model.keysAllowed {
                VStack(alignment: .leading, spacing: 5) {
                    if Permissions.requiresFullAccess {
                        step(1, "In System & App Protection Override, click + and choose Underlay.")
                        step(2, "Choose Override System Protections, not Choose Apps. Confirm the warnings and allow it.")
                    } else {
                        step(1, "If macOS asks, choose Open System Settings. Otherwise \(Permissions.systemSettingsName) opens by itself.")
                        step(2, "Turn on the switch beside Underlay. It is off, even if it was on for an earlier copy.")
                    }
                    step(3, "Come back. This page notices by itself.")
                }
                .padding(.horizontal, 14).padding(.bottom, 14)
            }
            Hairline()
            row("Microphone", "For Linux apps that record.",
                allowed: model.microphone == .authorized,
                button: model.microphone == .notDetermined ? "Allow" : "Open Settings") {
                if model.microphone == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { model.refresh() } }
                } else {
                    Permissions.openMicrophoneSettings()
                }
            }
        }
        Text("macOS may ask later about devices on your local network, and before Linux first reads Desktop, Documents or Downloads in a folder you share.")
            .font(.system(size: 11)).foregroundStyle(.tertiary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            .padding(.top, 14)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).frame(width: 12)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Sharing: View {
    @ObservedObject var model: OnboardingModel
    let window: NSWindow

    var body: some View {
        Heading("Sharing", "Linux sees none of your Mac's files unless you share a folder.")
        Rows {
            Toggle(isOn: $model.shareHome) {
                Text("Home folder").font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).tint(.gray).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 11)
            .tabbable { model.shareHome.toggle() }
            ForEach(model.shared, id: \.path) { s in
                Hairline()
                HStack {
                    Text(s.path).font(.system(size: 12))
                    Spacer()
                    Text(s.mount).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
            }
            Hairline()
            HStack {
                Button("Add a folder…", action: choose).buttonStyle(.glass).controlSize(.small).tabbable(button: true, choose)
                Spacer()
                if !model.shared.isEmpty {
                    Toggle("Read only", isOn: $model.readOnly).toggleStyle(.checkbox).tint(.gray).controlSize(.small)
                        .tabbable { model.readOnly.toggle() }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
        }
        Rows {
            Toggle(isOn: $model.clipboard) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clipboard").font(.system(size: 13))
                    Text("Copy on one side, paste on the other.").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch).tint(.gray).controlSize(.small).padding(.horizontal, 14).padding(.vertical, 11)
            .tabbable { model.clipboard.toggle() }
        }
        .padding(.top, 12)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Share"
        panel.beginSheetModal(for: window) { r in
            guard r == .OK else { return }
            for url in panel.urls where !model.folders.contains(url) { model.folders.append(url) }
        }
    }
}

private struct Keys: View {
    @ObservedObject var model: OnboardingModel
    @State private var monitor: Any?

    private func row(_ key: String, _ what: String) -> some View {
        HStack {
            Text(what).font(.system(size: 13))
            Spacer()
            Chord(key: key)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    var body: some View {
        Heading("Getting back to macOS",
                "Linux takes the whole screen and every key, ⌘Q too. These stay with Underlay. Hold ⌃⌥⌘ in Linux and it shows them.")
        Rows {
            HStack {
                Text("Back to macOS, and to Linux again").font(.system(size: 13))
                if model.pressedBack { Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary) }
                Spacer()
                Chord(key: "H")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(model.pressedBack ? Color.clear : Color.primary.opacity(0.07))
            Hairline()
            row(",", "Settings")
            Hairline()
            row("S", "Suspend")
            Hairline()
            row("R", "Restart")
            Hairline()
            row("Q", "Shut down and quit")
        }
        Text(model.pressedBack ? "That is the way back. Linux can start."
             : "Press ⌃⌥⌘H now to go on. It is the key that brings macOS back.")
            .font(.system(size: 12)).foregroundStyle(model.pressedBack ? .secondary : .primary).padding(.top, 14)
            .onAppear {
                // The hot key itself is registered when Linux starts; here
                // the chord is an ordinary key press to the window.
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                    guard e.keyCode == 4, e.modifierFlags.isSuperset(of: [.control, .option, .command]) else { return e }
                    model.pressedBack = true
                    return nil
                }
            }
            .onDisappear {
                monitor.map(NSEvent.removeMonitor)
                monitor = nil
            }
    }
}

private struct SetUp: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            Mark(size: 72)
            Text("Setting up Linux").font(.system(size: 20, weight: .semibold)).padding(.top, 16)
            if let failure = model.failure {
                Text("Linux could not be set up: \(failure)").font(.system(size: 13)).foregroundStyle(.red)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
                HStack(spacing: 10) {
                    let quit = { NSApp.terminate(nil) }, retry = { model.retry?(); return }
                    Button("Quit", action: quit).buttonStyle(.glass).controlSize(.large).tabbable(button: true, quit)
                    Button("Try Again", action: retry).buttonStyle(.glass).controlSize(.large).fontWeight(.semibold)
                        .keyboardShortcut(model.defaultAction).tabbable(retry)
                }.padding(.top, 18)
            } else {
                ProgressView(value: model.progress).progressViewStyle(.linear).frame(width: 260).padding(.top, 22)
                Text(model.status).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit().padding(.top, 10)
                Text(model.downloads ? "Fedora's cloud image is downloaded and prepared: a few minutes, once. Then the screen goes to Linux."
                    : "About a minute, once. Then the screen goes to Linux.")
                    .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
