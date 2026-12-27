// One full-screen window per display, showing one scanout and taking the
// input meant for it.
import AppKit

final class ScreenView: NSView {
    let input: InputTranslator
    let capture: PointerCapture
    private(set) var preferredRate: CAFrameRateRange = .default
    var onRateChange: (() -> Void)?
    var pointerLayout: (() -> PointerLayout?)?

    func setRefreshRate(_ hz: Int) {
        guard hz > 0, Float(hz) != preferredRate.preferred else { return }
        let fps = Float(hz)
        preferredRate = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
        onRateChange?()
    }

    /// The guest's cursor, drawn while the guest owns the pointer.
    let overlay = CursorOverlay()
    /// The guest's screen.
    let tiles = Tiles()
    /// Frame rate and stutter, on request.
    let hud = StutterHUD()
    /// A cursor of transparent pixels. An image with a size and no pixels
    /// can come out as the arrow.
    private let blank: NSCursor = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 16, height: 16)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return NSCursor(image: image, hotSpot: .zero)
    }()

    init(frame: NSRect, input: InputTranslator, capture: PointerCapture) {
        self.input = input
        self.capture = capture
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer!.backgroundColor = NSColor.black.cgColor
        layer!.isOpaque = true
        layer!.addSublayer(tiles.layer)
        layer!.addSublayer(overlay.layer)
        layer!.addSublayer(hud.layer)
        layerContentsRedrawPolicy = .never
        // The trackpad's touches, for the guest's touchpad. Resting ones
        // (a palm, a thumb waiting to click) macOS keeps to itself.
        allowedTouchTypes = [.indirect]
        wantsRestingTouches = false
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Motion while the guest has the pointer, as the event gives it.
    var onCapturedMotion: ((CGFloat, CGFloat, Bool) -> Void)?
    /// The Mac's pointer came onto the view.
    var onEntered: (() -> Void)?

    // Told also while another app is active (the tracking area below):
    // with a display of macOS's beside this one, the pointer coming over
    // is what makes the app active.
    override func mouseEntered(with e: NSEvent) { onEntered?() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The guest's cursor as the host's, while macOS has the pointer: it
    /// follows the mouse with no frame of delay. Hidden while the guest
    /// draws its own or has none.
    private var cursor: NSCursor?
    /// What `cursor` was made from, to make it again when the scanout's
    /// scale changes.
    private var guestCursor: (image: CGImage, hot: CGPoint)?
    private var cursorScale: CGFloat?

    /// Sets the guest's cursor from its pixels, which are the scanout's:
    /// `scale` is the scanout's pixels per point, the window's backing
    /// scale when not given.
    func setCursor(_ c: (image: CGImage, hot: CGPoint)?, scale: CGFloat? = nil) {
        guestCursor = c
        cursorScale = scale
        if let c {
            let scale = scale ?? window?.backingScaleFactor ?? 2
            let size = NSSize(width: CGFloat(c.image.width) / scale, height: CGFloat(c.image.height) / scale)
            cursor = NSCursor(image: NSImage(cgImage: c.image, size: size),
                              hotSpot: NSPoint(x: c.hot.x / scale, y: c.hot.y / scale))
        } else {
            cursor = nil
        }
        refreshCursor()
    }

    /// The scanout's pixels per point changed (the scale cap was switched):
    /// the guest's cursor, in the scanout's pixels, is drawn again at its
    /// size in points.
    func rescaleCursor(_ scale: CGFloat) {
        guard scale != cursorScale else { return }
        setCursor(guestCursor, scale: scale)
    }

    /// Shows the cursor for who has the pointer now. Hiding the Mac's
    /// cursor is not enough on its own: macOS shows it again when the app
    /// leaves the front, so after a trip to macOS the count of hides can be
    /// short and the parked cursor would show.
    func refreshCursor() {
        window?.invalidateCursorRects(for: self)
        // The parked cursor does not move, so no cursor update would come.
        if capture.on {
            blank.set()
        } else if let w = window, w.isKeyWindow, bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) {
            shownCursor.set()
        }
    }

    /// While the guest has the pointer the Mac's cursor waits, parked, and
    /// the overlay draws the guest's: a cursor set then would show at the
    /// parking place, so it is the blank one.
    private var shownCursor: NSCursor { capture.on ? blank : cursor ?? blank }

    override func resetCursorRects() { addCursorRect(bounds, cursor: shownCursor) }

    override func cursorUpdate(with event: NSEvent) { shownCursor.set() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func layout() {
        super.layout()
        tiles.relayout()
        overlay.relayout()
        hud.place(in: bounds, scale: window?.backingScaleFactor ?? 2)
    }

    private func move(_ e: NSEvent) {
        if capture.on {
            // The absolute handoff already includes motion queued before
            // the sample. Applying those deltas again jumps past the target.
            guard capture.acceptsMotion(at: e.timestamp) else { return }
            // macOS can drop a cursor set while the app was coming to the
            // front, and the parked cursor never moves to ask again.
            if NSCursor.current != blank { blank.set() }
            capture.moved(e)
            onCapturedMotion?(e.deltaX, e.deltaY, capture.dragging(e.type, buttons: NSEvent.pressedMouseButtons))
        } else {
            input.move(to: convert(e.locationInWindow, from: nil), in: tiles.rect(in: bounds), layout: pointerLayout?())
        }
    }

    private func button(_ e: NSEvent, down: Bool) {
        if capture.on {
            if down { input.pointerInteraction() }
            capture.button(e, down: down)
        } else {
            if down { move(e) }
            input.button(e, down: down)
        }
    }

    override func keyDown(with e: NSEvent) { input.key(e, down: true) }
    override func keyUp(with e: NSEvent) { input.key(e, down: false) }
    override func flagsChanged(with e: NSEvent) { input.flagsChanged(e) }
    override func mouseMoved(with e: NSEvent) { move(e) }
    override func mouseDragged(with e: NSEvent) { move(e) }
    override func rightMouseDragged(with e: NSEvent) { move(e) }
    override func otherMouseDragged(with e: NSEvent) { move(e) }
    override func mouseDown(with e: NSEvent) { button(e, down: true) }
    override func mouseUp(with e: NSEvent) { button(e, down: false) }
    override func rightMouseDown(with e: NSEvent) { button(e, down: true) }
    override func rightMouseUp(with e: NSEvent) { button(e, down: false) }
    override func otherMouseDown(with e: NSEvent) { button(e, down: true) }
    override func otherMouseUp(with e: NSEvent) { button(e, down: false) }
    override func scrollWheel(with e: NSEvent) {
        if capture.on {
            input.pointerInteraction()
            capture.scroll(e)
        } else {
            input.scroll(e)
        }
    }

    override func touchesBegan(with e: NSEvent) {
        if capture.on {
            input.pointerInteraction()
            capture.touches(e, in: self)
        }
    }
    override func touchesMoved(with e: NSEvent) {
        if capture.on {
            input.pointerInteraction()
            capture.touches(e, in: self)
        }
    }
    override func touchesEnded(with e: NSEvent) {
        if capture.on {
            input.pointerInteraction()
            capture.touches(e, in: self)
        }
    }
    override func touchesCancelled(with e: NSEvent) {
        if capture.on {
            input.pointerInteraction()
            capture.touches(e, in: self)
        }
    }
    override func pressureChange(with e: NSEvent) {
        if capture.on {
            input.pointerInteraction()
            capture.pressure(e)
        }
    }

    // Key equivalents (Cmd+…) belong to the guest, not to a menu.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        input.key(e, down: true)
        return true
    }
}

/// A covering window's content when Linux stays below the notch: the black
/// strip at the top is Linux's too. The captured pointer parks in the notch,
/// so a click or a trackpad press there has to reach the screen view.
private final class BelowNotch: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? subviews.first : nil
    }
}

@MainActor protocol GuestSpaceWindow: AnyObject {
    var isOnActiveSpace: Bool { get }
    var isVisible: Bool { get }
    var occlusionState: NSWindow.OcclusionState { get }
    func orderOut(_ sender: Any?)
    func orderFront(_ sender: Any?)
    func makeKeyAndOrderFront(_ sender: Any?)
}

extension GuestSpaceWindow {
    // AppKit can assign key status before the window reaches this Space.
    @preconcurrency @MainActor var presentedOnCurrentDesktop: Bool {
        isVisible && isOnActiveSpace && occlusionState.contains(.visible)
    }
}

@preconcurrency @MainActor enum GuestSpace {
    static func restore<Window: GuestSpaceWindow>(_ windows: [Window], focus: Window) {
        for window in windows where window !== focus {
            if window.isOnActiveSpace {
                window.orderFront(nil)
            } else {
                window.orderOut(nil)
                window.makeKeyAndOrderFront(nil)
            }
        }
        if !focus.isOnActiveSpace { focus.orderOut(nil) }
        focus.makeKeyAndOrderFront(nil)
    }
}

final class ScreenWindow: NSWindow, NSWindowDelegate, GuestSpaceWindow {
    let view: ScreenView

    func windowDidResignKey(_ notification: Notification) {
        view.input.releaseAll()
    }

    // User close keeps the scanout alive. Programmatic close() during
    // display removal bypasses this delegate method.
    var onUserClose: (() -> Void)?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let onUserClose else { return true }
        onUserClose()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        view.input.releaseAll()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        if styleMask.contains(.titled), let screen {
            view.setRefreshRate(screen.maximumFramesPerSecond)
        }
    }

    /// Covering windows take the whole panel, the rows beside the notch
    /// included; macOS's own full screen stops below the notch. They sit
    /// above the menu bar, which the app hides while it is active.
    init(screen: NSScreen, input: InputTranslator, capture: PointerCapture, covering: Bool, topInset: CGFloat) {
        view = ScreenView(frame: NSRect(origin: .zero, size: screen.frame.size), input: input, capture: capture)
        super.init(contentRect: screen.frame,
                   styleMask: covering ? [.borderless] : [.titled, .resizable, .closable, .miniaturizable],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = false
        backgroundColor = .black
        if covering {
            let below = BelowNotch(frame: NSRect(origin: .zero, size: screen.frame.size))
            below.addSubview(view)
            contentView = below
            view.clipsToBounds = true
        } else {
            contentView = view
        }
        // Keys go to the first responder, which is the window itself until
        // a click makes it the view: the guest's keys must not wait for one.
        initialFirstResponder = view
        makeFirstResponder(view)
        delegate = self
        if covering {
            level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
            collectionBehavior = [.fullScreenNone, .ignoresCycle, .stationary, .moveToActiveSpace]
            hasShadow = false
        }
        cover(screen, topInset: topInset)
    }

    func cover(_ screen: NSScreen, topInset: CGFloat) {
        view.setRefreshRate(screen.maximumFramesPerSecond > 0 ? screen.maximumFramesPerSecond : 60)
        guard styleMask.contains(.titled) else {
            setFrame(screen.frame, display: true)
            // AppKit's origin is at the bottom. Leave only the top strip black.
            view.frame = NSRect(x: 0, y: 0, width: screen.frame.width, height: screen.frame.height - topInset)
            return
        }
        let aspect = screen.frame.size
        guard aspect.width > 0, aspect.height > 0 else { return }
        contentAspectRatio = aspect
        let visible = screen.visibleFrame
        let avail = contentRect(forFrameRect: visible).size
        guard avail.width > 0, avail.height > 0 else { return }
        let k = min(avail.width / aspect.width, avail.height / aspect.height)
        let content = NSSize(width: floor(aspect.width * k), height: floor(aspect.height * k))
        let size = frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        let origin = NSPoint(x: visible.minX + floor((visible.width - size.width) / 2),
                             y: visible.minY + floor((visible.height - size.height) / 2))
        setFrame(NSRect(origin: origin, size: size), display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    // Borderless windows are otherwise kept below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        styleMask.contains(.titled) ? super.constrainFrameRect(frameRect, to: screen) : frameRect
    }
}

extension NSAlert {
    /// Shows the alert over the guest's covering windows: as a sheet on the
    /// screen window showing it, or modally when no screen window is
    /// visible. A plain modal alert sits at the modal-panel level, below the
    /// covering window, and would be hidden behind the guest.
    func present(overGuest then: @escaping (NSApplication.ModalResponse) -> Void) {
        let screens = NSApp.windows.compactMap { $0 as? ScreenWindow }
        let parent = NSApp.keyWindow as? ScreenWindow ?? screens.first { $0.isVisible }
        if let parent {
            beginSheetModal(for: parent, completionHandler: then)
        } else {
            then(runModal())
        }
    }
}
