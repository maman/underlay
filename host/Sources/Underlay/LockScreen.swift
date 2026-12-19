// The lock over Linux's screens while its disk waits for a key. It is a
// window of its own above each of the guest's: an alert sits below a
// covering window, and keys typed in a ScreenWindow are the guest's
// (KeyTap, ScreenView). Touch ID starts as the lock comes to the front,
// in the field itself (LAAuthenticationView) rather than in macOS's sheet,
// which goes away when it loses the focus; the passphrase can be typed
// meanwhile, and the fingerprint button starts Touch ID again. Once Linux
// says the volume opened, the lock slides off to the right and the
// guest's screen comes up from under it.
import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import SwiftUI

final class LockScreen {
    /// The lock showing now.
    private(set) static var current: LockScreen?
    /// Told when a lock comes up (true) and when it has gone (false).
    static var changed: (Bool) -> Void = { _ in }

    let model = LockModel()
    private var windows: [LockWindow] = []
    private var answer: (([Data], DiskUnlockMethod?) -> Void)?
    /// Whether the keychain may have a key for Touch ID, and how to read it
    /// only after Touch ID succeeds.
    private var hasKey = false
    private var keyProvider: (() -> Data?)?
    private var context: LAContext?
    /// Whether Touch ID starts by itself when the lock is next in front.
    private var autoTouch = false
    /// Whether the last key given was the passphrase typed.
    private var typedLast = false
    private var observers: [NSObjectProtocol] = []

    /// The lock, over each of the guest's screens; nil with none to cover.
    static func show(name: String) -> LockScreen? {
        if let current { return current }
        let screens = NSApp.windows.compactMap { $0 as? ScreenWindow }
        guard !screens.isEmpty else { return nil }
        let primary = NSApp.keyWindow as? ScreenWindow ?? screens.first { $0.screen == NSScreen.main } ?? screens[0]
        let lock = LockScreen(over: [primary] + screens.filter { $0 !== primary }, name: name)
        current = lock
        changed(true)
        return lock
    }

    /// Covers the windows; the passphrase is asked for on the first.
    init(over parents: [NSWindow], name: String) {
        model.name = name
        model.submit = { [weak self] in self?.typed() }
        model.touch = { [weak self] in self?.startTouch() }
        for (i, parent) in parents.enumerated() {
            let w = LockWindow(over: parent, content: LockView(model: model, form: i == 0))
            windows.append(w)
            observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: parent,
                                                                    queue: .main) { [weak w] _ in w?.fit() })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                                object: windows[0], queue: .main) { [weak self] _ in
            guard let self, autoTouch else { return }
            autoTouch = false
            startTouch()
        })
    }

    /// A key is wanted, for the attempt-th time: the keychain's (by Touch
    /// ID) when `hasKey`, or the passphrase.
    func ask(attempt: Int, hasKey: Bool, key: @escaping () -> Data?, answer: @escaping ([Data], DiskUnlockMethod?) -> Void) {
        self.answer = answer
        self.hasKey = hasKey
        keyProvider = key
        context?.invalidate()
        context = nil
        model.passphrase = ""
        model.wrong = attempt > 1 && typedLast
        if model.wrong { model.shakes += 1 }
        model.biometry = hasKey && LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
            ? .idle : .none
        model.phase = .asking
        autoTouch = model.biometry == .idle
        focus()
        if autoTouch, windows[0].isKeyWindow {
            autoTouch = false
            startTouch()
        }
    }

    /// Linux opened the volume with the key it was given: the latch lets
    /// go with a jolt, and the doors, heavy, slide away.
    func opened() {
        guard model.phase != .opened else { return }
        model.phase = .opened
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in
            model.doors = .cracked
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [self] in
                model.doors = .open
                DispatchQueue.main.asyncAfter(deadline: .now() + LockView.reveal + 0.05) { [self] in close() }
            }
        }
    }

    /// Brings the lock's field to the front, with the keys.
    func focus() {
        guard model.phase == .asking else { return }
        windows[0].makeKeyAndOrderFront(nil)
        model.focusAsks += 1
    }

    var windowNumber: Int { windows[0].windowNumber }

    func close() {
        context?.invalidate()
        context = nil
        answer = nil
        keyProvider = nil
        hasKey = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        windows.forEach { $0.parent?.removeChildWindow($0); $0.orderOut(nil) }
        windows = []
        if LockScreen.current === self {
            LockScreen.current = nil
            LockScreen.changed(false)
        }
    }

    private func typed() {
        guard model.phase == .asking, !model.passphrase.isEmpty else { return }
        give([Data(model.passphrase.utf8)], .passphrase)
    }

    private func give(_ keys: [Data], _ method: DiskUnlockMethod?) {
        guard let answer else { return }
        self.answer = nil
        keyProvider = nil
        hasKey = false
        typedLast = method == .passphrase
        context?.invalidate()
        context = nil
        if model.biometry == .waiting { model.biometry = .idle }
        model.phase = .checking
        // The lock takes the key: in, and back up.
        model.sunk = true
        DispatchQueue.main.asyncAfter(deadline: .now() + LockBadge.press + 0.05) { [self] in
            if model.phase != .opened { model.sunk = false }
        }
        answer(keys, method)
    }

    private func startTouch() {
        guard hasKey, let provider = keyProvider, model.phase == .asking, context == nil else { return }
        let c = LAContext()
        c.localizedFallbackTitle = ""
        guard c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            model.biometry = .none
            return
        }
        context = c
        // The view takes the prompt when it is made with the context, so
        // it is, before the context is asked.
        model.glyph = LAAuthenticationView(context: c, controlSize: .regular)
        model.biometry = .waiting
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            guard context === c else { return }
            c.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "unlock Linux's disk") { ok, error in
                DispatchQueue.main.async { [self] in
                    guard context === c else { return }
                    context = nil
                    if ok {
                        if let key = provider() { return give([key], .biometric) }
                        // The item vanished after the prompt began: ask for
                        // the passphrase instead of reading anything else.
                        hasKey = false
                        keyProvider = nil
                        model.biometry = .none
                        focus()
                        return
                    }
                    model.biometry = .idle
                    // Lost with the focus: again when the lock is back in front.
                    let code = (error as? LAError)?.code
                    autoTouch = [.systemCancel, .appCancel, .notInteractive].contains(code)
                }
            }
        }
    }
}

final class LockModel: ObservableObject {
    enum Phase { case asking, checking, opened }
    enum Biometry { case none, idle, waiting }

    @Published var phase = Phase.asking
    @Published var biometry = Biometry.none
    @Published var passphrase = ""
    @Published var wrong = false
    /// The lock pressed in, as it takes a key.
    @Published var sunk = false
    /// Counters: a shake of the field, a call for the field to take the keys.
    @Published var shakes = 0
    @Published var focusAsks = 0
    enum Doors { case shut, cracked, open }
    @Published var doors = Doors.shut
    var glyph: LAAuthenticationView?
    var name = ""
    var submit: () -> Void = {}
    var touch: () -> Void = {}
}

private final class LockWindow: NSWindow {
    init(over parent: NSWindow, content: LockView) {
        super.init(contentRect: parent.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = parent.level
        collectionBehavior = parent.collectionBehavior
        contentView = NSHostingView(rootView: content)
        fit(parent)
        parent.addChildWindow(self, ordered: .above)
    }

    /// Over the parent's content: the whole of a covering window.
    func fit(_ to: NSWindow? = nil) {
        guard let p = to ?? parent else { return }
        setFrame(p.styleMask.contains(.titled) ? p.convertToScreen(p.contentLayoutRect) : p.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

// The picture: two doors meeting at a seam, the lock set into both.

private func dynamic(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1, darkAlpha: CGFloat? = nil) -> Color {
    func color(_ rgb: UInt32, _ alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }
    return Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? color(dark, darkAlpha ?? alpha) : color(light, alpha)
    })
}

private enum Palette {
    static let leftTop = dynamic(0xEEF0F4, 0x1C1D21)
    static let leftBottom = dynamic(0xE7E9EE, 0x18191C)
    static let rightTop = dynamic(0xF5F6F9, 0x232428)
    static let rightBottom = dynamic(0xEEF0F4, 0x1E1F23)
    /// The left door's edge, and the light the right one's catches.
    static let edge = dynamic(0xC6C6CC, 0x0E0E10)
    static let edgeLight = dynamic(0xFFFFFF, 0xFFFFFF, alpha: 0.55, darkAlpha: 0.07)
    /// The lock's well, and the lower lip of it, in the light.
    static let wellTop = dynamic(0xD3D5DB, 0x0E0F11)
    static let wellBottom = dynamic(0xF7F8FA, 0x1D1E21)
    static let lip = dynamic(0xFFFFFF, 0xFFFFFF, alpha: 0.7, darkAlpha: 0.1)
    /// The bright edge of glass where it meets the light.
    static let rim = dynamic(0xFFFFFF, 0xFFFFFF, alpha: 0.95, darkAlpha: 0.28)
    /// Over the field's glass, white enough on the light door to read as a field.
    static let fieldWash = dynamic(0xFFFFFF, 0x323336, alpha: 0.72, darkAlpha: 0.35)
    /// Under the lens, a little shade toward its foot.
    static let lensTop = dynamic(0xFFFFFF, 0x2A2D33, alpha: 0.6, darkAlpha: 0.7)
    static let lensBottom = dynamic(0xE2E4E8, 0x17181B, alpha: 0.6, darkAlpha: 0.7)
}

struct LockView: View {
    /// How long the doors take to slide away.
    static let reveal = 0.85
    /// How far apart the latch lets the doors jump.
    static let crack: CGFloat = 6

    @ObservedObject var model: LockModel
    /// The lock alone on the other screens; the field on this one.
    let form: Bool
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            let seam = min(max(geo.size.width * 0.223, 260), 420).rounded()
            let row = (geo.size.height * 0.455).rounded()
            // The lock rides on the left door, over the seam, and the field
            // on the right: far enough for the lock to leave the screen whole.
            let travel = LockBadge.size / 2 + 24
            ZStack(alignment: .topLeading) {
                // Over the guest's screen, lifting as the doors part.
                Color.black.opacity(model.doors == .open ? 0 : 0.45)
                ZStack(alignment: .topLeading) {
                    door(left: true, seam: seam, size: geo.size)
                    LockBadge(sunk: model.sunk).position(x: seam, y: row)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .offset(x: model.doors == .open ? -(seam + travel) : model.doors == .cracked ? -LockView.crack : 0)
                // Over the right door, its half of the lock included; nothing
                // on it takes a click, and the field under it must.
                .zIndex(1)
                .allowsHitTesting(false)
                ZStack(alignment: .topLeading) {
                    door(left: false, seam: seam, size: geo.size)
                    if form {
                        LockForm(model: model, focused: $focused)
                            .padding(.leading, seam + 166)
                            .padding(.top, row - 95)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .offset(x: model.doors == .open ? geo.size.width - seam + 24 : model.doors == .cracked ? LockView.crack : 0)
            }
            // The latch's jolt springs and settles; then the weight: slow to
            // get going, gathering speed as they go.
            .animation(model.doors == .open ? .timingCurve(0.7, 0, 0.9, 0.5, duration: LockView.reveal)
                                            : .spring(response: 0.2, dampingFraction: 0.4), value: model.doors)
        }
        .ignoresSafeArea()
        .onChange(of: model.focusAsks) { focused = true }
        .onChange(of: model.phase) { if model.phase != .asking { focused = false } }
        .onAppear { focused = form && model.phase == .asking }
    }

    /// One door: its panel and its edge at the seam.
    private func door(left: Bool, seam: CGFloat, size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: left ? [Palette.leftTop, Palette.leftBottom] : [Palette.rightTop, Palette.rightBottom],
                           startPoint: .top, endPoint: .bottom)
            Rectangle()
                .fill(left ? Palette.edge : Palette.edgeLight)
                .frame(width: 1, height: size.height)
                .offset(x: left ? seam - 1 : seam)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .mask(alignment: left ? .topLeading : .topTrailing) {
            Rectangle().frame(width: left ? seam : size.width - seam)
        }
    }
}

private struct LockForm: View {
    @ObservedObject var model: LockModel
    var focused: FocusState<Bool>.Binding
    @State private var plain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            avatar
            field.padding(.top, 22)
            Text(status)
                .font(.system(size: 15))
                .foregroundStyle(model.wrong && model.phase == .asking ? Color.red : Color.secondary)
                .padding(.leading, 1)
                .padding(.top, 14)
        }
    }

    private var status: String {
        if model.phase == .opened { return "Unlocked." }
        if model.phase == .checking { return "Unlocking…" }
        if model.wrong { return "Wrong passphrase. Try again." }
        return model.biometry == .none
            ? "\(model.name)'s disk is locked. Enter its passphrase."
            : "\(model.name)'s disk is locked. Use Touch ID or enter its passphrase."
    }

    @ViewBuilder private var avatar: some View {
        if Brand.icon != nil {
            // The icon's square is about four fifths of its picture.
            Mark(size: 114).frame(width: 92, height: 92)
        } else {
            Mark(size: 66)
                .frame(width: 92, height: 92)
                .background(RoundedRectangle(cornerRadius: 21, style: .continuous).fill(Brand.ink))
        }
    }

    private var asking: Bool { model.phase == .asking }

    /// The input and its buttons, glass that runs together where they meet.
    private var field: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                input
                if asking {
                    Button { plain.toggle() } label: {
                        Image(systemName: plain ? "eye.slash" : "eye")
                            .font(.system(size: 18, weight: .semibold))
                            .frame(width: 56, height: 56)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .help(plain ? "Hide the passphrase" : "Show the passphrase")
                    .transition(.opacity)
                }
                if model.biometry != .none || !asking {
                    trailing.frame(width: 56, height: 56)
                }
            }
            .frame(width: 464, alignment: .leading)
        }
        .opacity(asking ? 1 : 0.7)
        .animation(.easeOut(duration: 0.15), value: asking)
        .modifier(Shake(travel: CGFloat(model.shakes)))
        .animation(.linear(duration: 0.4), value: model.shakes)
    }

    private var input: some View {
        Group {
            if plain {
                TextField("Enter the disk passphrase", text: $model.passphrase)
            } else {
                SecureField("Enter the disk passphrase", text: $model.passphrase)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 20))
        .focused(focused)
        .onSubmit(model.submit)
        .disabled(!asking)
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56)
        // The field's colour over the glass keeps the text on it plain: a
        // tint alone leaves the glass grey on the light door.
        .background(Capsule().fill(Palette.fieldWash))
        .glassEffect(.regular.interactive(), in: Capsule())
        .overlay(
            Capsule()
                .stroke(Color.primary.opacity(0.18), lineWidth: 4)
                .padding(-3)
                .opacity(focused.wrappedValue && asking ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: focused.wrappedValue && asking)
        )
    }

    /// Touch ID's button, and in its place what came of the key.
    @ViewBuilder private var trailing: some View {
        switch model.phase {
        case .opened:
            Image(systemName: "checkmark")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Color.green.opacity(0.85)))
                .glassEffect(.regular, in: Circle())
                .transition(.scale(scale: 0.4).combined(with: .opacity))
        case .checking:
            ProgressView().controlSize(.small)
                .frame(width: 56, height: 56)
                .glassEffect(.regular, in: Circle())
        case .asking:
            if model.biometry == .waiting, let glyph = model.glyph {
                TouchGlyph(view: glyph)
                    .frame(width: 34, height: 34)
                    .frame(width: 56, height: 56)
                    .glassEffect(.regular, in: Circle())
            } else {
                Button(action: model.touch) {
                    Image(systemName: "touchid")
                        .font(.system(size: 28))
                        .frame(width: 56, height: 56)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .background(Circle().fill(Palette.fieldWash))
                .glassEffect(.regular.interactive(), in: Circle())
                .help("Unlock using Touch ID")
            }
        }
    }
}

/// The macOS Touch ID glyph that takes the prompt.
private struct TouchGlyph: NSViewRepresentable {
    let view: LAAuthenticationView
    func makeNSView(context: Context) -> LAAuthenticationView { view }
    func updateNSView(_ nsView: LAAuthenticationView, context: Context) {}
}

/// Side to side, twice, for each step of `travel`.
private struct Shake: GeometryEffect {
    var travel: CGFloat
    var animatableData: CGFloat {
        get { travel }
        set { travel = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 9 * sin(travel * .pi * 4), y: 0))
    }
}

/// The lock, set into the door: a well, a puck of glass in it with
/// a ring, and Tux under a lens (the two sheets outside the
/// bundle). Taking a key, the puck presses into the well and rises again,
/// slowly, its ring coming back as it comes up.
private struct LockBadge: View {
    static let size: CGFloat = 196
    /// How long the puck takes to go in.
    static let press = 0.14
    var sunk: Bool

    var body: some View {
        let s = LockBadge.size
        ZStack {
            Circle().fill(LinearGradient(colors: [Palette.wellTop, Palette.wellBottom], startPoint: .top, endPoint: .bottom)
                .shadow(.inner(color: .black.opacity(sunk ? 0.45 : 0.28), radius: sunk ? 9 : 6, y: 4)))
            Circle().strokeBorder(LinearGradient(colors: [.black.opacity(0.12), Palette.lip],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1)
            ZStack {
                Circle()
                    .fill(.clear)
                    .frame(width: s * 0.84, height: s * 0.84)
                    .glassEffect(.regular, in: Circle())
                    .overlay(Circle().strokeBorder(LinearGradient(colors: [Palette.rim, .clear, Palette.rim.opacity(0.4)],
                                                                  startPoint: .top, endPoint: .bottom), lineWidth: 1))
                Circle()
                    .strokeBorder(Palette.edge, lineWidth: 2)
                    .frame(width: s * 0.66, height: s * 0.66)
                    .opacity(sunk ? 0.35 : 1)
                Circle()
                    .fill(LinearGradient(colors: [Palette.lensTop, Palette.lensBottom], startPoint: .top, endPoint: .bottom))
                    .frame(width: s * 0.6, height: s * 0.6)
                    .glassEffect(.clear, in: Circle())
                if let tux = Brand.tux {
                    Image(nsImage: tux).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .frame(height: s * 0.34)
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 2)
                } else {
                    Sheets(size: s * 0.36)
                }
            }
            .scaleEffect(sunk ? 0.9 : 1)
            .offset(y: sunk ? 2 : 0)
            .brightness(sunk ? -0.06 : 0)
        }
        .frame(width: s, height: s)
        // In at once; out slowly, as a heavy thing driven back up.
        .animation(sunk ? .easeIn(duration: LockBadge.press) : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.95), value: sunk)
    }
}
