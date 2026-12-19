// The first run's opening, after Mac OS X Leopard's: the desktop fades to
// black, stars drift, and Underlay's mark comes up in the middle; the stars
// stream past, and the mark flies to its place on the first run's window,
// which comes up around it as the stars slow to a drift, over every other
// app's windows for as long as Underlay is in front. Every frame is drawn
// here; there is no film.
// Any key or click goes straight to the window. With Reduce Motion the
// mark does not fly: the window comes up where it is.
import AppKit
import SwiftUI

final class Intro {
    /// How long the desktop takes to go to black.
    static let fade = 1.0
    /// From the first star until the mark sets off.
    static let length = 3.2
    /// The mark's flight to the window.
    static let flight = 0.9
    /// How long the window takes to come up around the mark.
    static let window = 0.6
    /// While Underlay is in front, the stars are over the windows of other
    /// apps, and the first run's window over the stars.
    static let starsLevel = NSWindow.Level.floating
    static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)

    private let clock: IntroClock
    private let windows: [IntroWindow]
    private let target: () -> NSRect?
    private var then: (() -> Void)?
    private var activation: [NSObjectProtocol] = []

    /// Covers every screen; the mark comes on the main one. `target` is
    /// where on the screen the mark ends; `then` shows the window there,
    /// once the mark has arrived or the opening is skipped.
    init(target: @escaping () -> NSRect?, then: @escaping () -> Void) {
        self.target = target
        self.then = then
        let main = NSScreen.main, clock = IntroClock()
        self.clock = clock
        windows = NSScreen.screens.map { IntroWindow(screen: $0, content: IntroView(clock: clock, mark: $0 == main)) }
        for w in windows { w.skip = { [weak self] in self?.finish() } }
    }

    private var main: IntroWindow? { windows.first { $0.screen == NSScreen.main } ?? windows.first }

    func play() {
        NSApp.activate()
        // Hidden for the whole first run, while Underlay is in front:
        // changing to auto-hidden later shows the Dock for a moment.
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        for w in windows {
            w.alphaValue = 0
            w.orderFrontRegardless()
        }
        main?.makeKey()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = Intro.fade
            for w in windows { w.animator().alphaValue = 1 }
        } completionHandler: { [weak self] in
            guard let self, then != nil else { return }
            clock.start = .now
            DispatchQueue.main.asyncAfter(deadline: .now() + Intro.length) { [weak self] in self?.finish() }
        }
    }

    /// The mark flies to the window's place for it; then the stars go
    /// behind the window, and the window comes up around the mark.
    private func finish() {
        guard let then, clock.flight == nil, let main else { return }
        if clock.start.map({ Date.now.timeIntervalSince($0) < Intro.length }) ?? true {
            clock.start = Date.now.addingTimeInterval(-Intro.length)
        }
        let f = main.frame
        let r = target() ?? NSRect(x: f.midX - 56, y: f.midY - 56, width: 112, height: 112)
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        clock.flight = IntroClock.Flight(to: CGPoint(x: r.midX - f.minX, y: f.maxY - r.midY),
                                         size: r.width, start: still ? .distantPast : .now)
        DispatchQueue.main.asyncAfter(deadline: .now() + (still ? 0 : Intro.flight)) { [self] in
            self.then = nil
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                activation.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.follow()
                })
            }
            follow()
            then()
            // Under the window's own mark by now; the window can be moved.
            DispatchQueue.main.asyncAfter(deadline: .now() + Intro.window) { [weak self] in self?.clock.landed = true }
        }
    }

    /// Over the other apps' windows while Underlay is in front, and under
    /// all of them once another app is, so that its windows are seen.
    private func follow() {
        let level = NSApp.isActive ? Intro.starsLevel : NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        for w in windows { w.level = level }
    }

    func close() {
        then = nil
        activation.forEach(NotificationCenter.default.removeObserver)
        activation = []
        NSApp.presentationOptions = []
        let windows = windows
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.4
            for w in windows { w.animator().alphaValue = 0 }
        } completionHandler: {
            for w in windows { w.orderOut(nil) }
        }
    }
}

private final class IntroClock: ObservableObject {
    struct Flight {
        /// The mark's centre at the end, in the window's top-left points.
        var to: CGPoint
        /// Its size there.
        var size: CGFloat
        var start: Date
    }

    /// When the first star showed; nil while the desktop fades.
    @Published var start: Date?
    @Published var flight: Flight?
    /// The window's mark is over this one.
    @Published var landed = false
}

private final class IntroWindow: NSWindow {
    var skip: () -> Void = {}

    init(screen: NSScreen, content: IntroView) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        backgroundColor = .black
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        contentView = NSHostingView(rootView: content)
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) { skip() }
    override func mouseDown(with event: NSEvent) { skip() }
    // Over the menu bar too.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private struct Star {
    var x, y, z: Double
    var brightness: Double

    static let field: [Star] = (0..<900).map { _ in
        Star(x: .random(in: -1.6...1.6), y: .random(in: -1.6...1.6), z: .random(in: 0...1),
             brightness: .random(in: 0.35...1))
    }
}

private struct IntroView: View {
    @ObservedObject var clock: IntroClock
    /// Whether the mark comes on this screen.
    let mark: Bool
    private let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    /// The mark's size in the middle of the screen.
    private static let size: CGFloat = 180
    /// When it comes up, in seconds from the first star.
    private static let rise = 0.4...1.9

    var body: some View {
        TimelineView(.animation(paused: clock.start == nil)) { timeline in
            let t = clock.start.map { timeline.date.timeIntervalSince($0) } ?? -1
            GeometryReader { geo in
                ZStack {
                    Canvas { g, size in
                        if t >= 0 { stars(&g, size, t) }
                    }
                    if mark, t >= 0, !clock.landed { logo(geo.size, t, timeline.date) }
                }
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
    }

    // MARK: The stars
    //
    // A field of points in depth, drifting at the viewer, streaming past
    // as the mark holds and sets off, and slowing to a drift again under
    // the window.

    private static let warp = 2.0...3.0
    private static let settle = 3.0...4.6
    private let drift = 0.03
    private let rush = 1.6

    private func speed(_ t: Double) -> Double {
        guard t > Self.warp.lowerBound, t < Self.settle.upperBound else { return drift }
        let up = progress(t, Self.warp), down = progress(t, Self.settle)
        return drift + (rush - drift) * up * up * (1 - down * down * (3 - 2 * down))
    }

    /// How far the field has come: the speed, summed.
    private func travelled(_ t: Double) -> Double {
        let end = min(t, Self.settle.upperBound), step = 1.0 / 120
        var d = 0.0, s = 0.0
        while s < end {
            d += speed(s) * min(step, end - s)
            s += step
        }
        return d + drift * max(0, t - Self.settle.upperBound)
    }

    private func stars(_ g: inout GraphicsContext, _ size: CGSize, _ t: Double) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let f = max(size.width, size.height) * 0.42
        let d = still ? drift * t : travelled(t), v = still ? drift : speed(t)
        let shown = min(1, t / 0.8)
        func at(_ s: Star, _ z: Double) -> CGPoint { CGPoint(x: c.x + s.x / z * f, y: c.y + s.y / z * f) }
        for s in Star.field {
            var z = (s.z - d).truncatingRemainder(dividingBy: 1)
            if z < 0 { z += 1 }
            z = 0.015 + z * 0.985
            let head = at(s, z)
            guard head.x > -40, head.y > -40, head.x < size.width + 40, head.y < size.height + 40 else { continue }
            // Born dim far off, brighter as they come.
            let alpha = s.brightness * shown * min(1, (1 - z) * 6) * min(1, 0.25 + (1 - z) * 1.4)
            let width = max(0.7, 2.6 * (1 - z) * (1 - z) + 0.6)
            let tail = at(s, min(1, z + v * 0.08))
            if hypot(head.x - tail.x, head.y - tail.y) > 1.2 {
                var line = Path()
                line.move(to: tail)
                line.addLine(to: head)
                g.stroke(line, with: .color(.white.opacity(alpha)), style: StrokeStyle(lineWidth: width, lineCap: .round))
            } else {
                g.fill(Path(ellipseIn: CGRect(x: head.x - width / 2, y: head.y - width / 2, width: width, height: width)),
                       with: .color(.white.opacity(alpha)))
            }
        }
    }

    // MARK: The mark
    //
    // Up out of the dark in the middle, drawing a little nearer as it
    // comes; then over to the window, easing in and out.

    @ViewBuilder private func logo(_ size: CGSize, _ t: Double, _ now: Date) -> some View {
        let r = progress(t, Self.rise)
        let up = 1 - pow(1 - r, 3)
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        let m = clock.flight.map { min(1, max(0, now.timeIntervalSince($0.start) / Intro.flight)) } ?? 0
        let e = m < 0.5 ? 4 * m * m * m : 1 - pow(-2 * m + 2, 3) / 2
        let to = clock.flight?.to ?? middle
        let scale = (0.92 + 0.08 * up) * (1 + ((clock.flight?.size ?? Self.size) / Self.size - 1) * e)
        ZStack {
            // A little light behind it in the dark; gone by the window.
            Circle()
                .fill(RadialGradient(colors: [.white.opacity(0.12), .clear], center: .center,
                                     startRadius: 0, endRadius: Self.size * 1.1))
                .frame(width: Self.size * 2.2, height: Self.size * 2.2)
                .opacity(up * (1 - e))
            Mark(size: Self.size)
                .opacity(up)
        }
        .scaleEffect(scale)
        .position(x: middle.x + (to.x - middle.x) * e, y: middle.y + (to.y - middle.y) * e)
    }

    private func progress(_ t: Double, _ range: ClosedRange<Double>) -> Double {
        min(1, max(0, (t - range.lowerBound) / (range.upperBound - range.lowerBound)))
    }
}
