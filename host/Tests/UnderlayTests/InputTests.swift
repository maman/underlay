import AppKit
import CoreGraphics
import Testing
@testable import Underlay

extension PointerCapture {
    convenience init(trackpad: TrackpadInput?, mouse: MouseInput) {
        self.init(trackpad: trackpad, mouse: mouse, mouseMac: MouseInput { _ in Issue.record("Unexpected Mac input") })
    }
}

private func contact(_ id: Int, _ x: Double) -> Contact {
    Contact(id: id, x: x, y: 0.5, major: 10, minor: 6)
}

private func mouseEvent(_ type: CGEventType, _ button: CGMouseButton) throws -> NSEvent {
    let cg = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: .zero, mouseButton: button))
    return try #require(NSEvent(cgEvent: cg))
}

@Test @MainActor func inputStalledRawFrameReleasesDragAndFallsBackToAppKit() {
    var time = 0.0
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000), now: { time }) { events += $0 }
    pad.enable(true)
    pad.resetAfterWake()
    pad.updateRaw([contact(1, 0.25)])
    pad.pressure(stage: 1)
    events = []
    time = 0.03
    pad.updateAppKit([contact(8, 0.35)])
    #expect(events.isEmpty)
    time = 0.4
    pad.updateAppKit([contact(8, 0.5)])
    #expect(!pad.raw && pad.active)
    #expect(events.contains { $0.code == Evdev.btnLeft && $0.value == 0 })
    #expect(events.filter { $0.code == Evdev.absMtTrackingID }.map(\.value) == [-1, 1])
    #expect(events.contains { $0.code == Evdev.absMtPositionX && $0.value == 7000 })

    // A resumed raw stream cannot duplicate the ongoing fallback gesture.
    events = []
    pad.updateRaw([contact(2, 0.6)])
    #expect(events.isEmpty)
    pad.updateAppKit([])
    pad.updateRaw([contact(3, 0.7)])
    #expect(pad.raw && pad.active)
}

@Test @MainActor func inputRelativeMotionSurvivesSilentTouchFeeds() throws {
    var time = 0.0
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000), now: { time }) { _ in }
    let capture = PointerCapture(trackpad: pad, mouse: MouseInput { events += $0 })
    pad.enable(true)
    pad.updateRaw([contact(1, 0.4), contact(2, 0.6)])
    capture.moved(dx: 4, dy: 0)
    #expect(events.isEmpty)
    // No lift arrived. A single mouse delta must be enough to recover.
    time = 0.5
    let move = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
    move.setIntegerValueField(.mouseEventSubtype, value: Int64(NSEvent.EventSubtype.touch.rawValue))
    move.setIntegerValueField(.mouseEventDeltaX, value: 5)
    move.setIntegerValueField(.mouseEventDeltaY, value: -2)
    capture.moved(try #require(NSEvent(cgEvent: move)))
    #expect(!pad.active && !pad.raw)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [5, -2])
    events = []
    pad.updateRaw([contact(1, .nan)])
    pad.updateRaw([])
    capture.moved(dx: 6, dy: 0)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [6])
}

@Test @MainActor func inputScalesRelativeMotionForGuestScale() {
    var events = [Proto.Event]()
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { events += $0 }, mouseMac: MouseInput { _ in })
    // BenQ at 225%: 2276x1280 guest logical pixels in a 2560x1440 view.
    capture.motionScale = { CGSize(width: 2276.0 / 2560.0, height: 1280.0 / 1440.0) }
    capture.moved(dx: 90, dy: 45)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [80, 40])
    events = []
    capture.motionScale = { CGSize(width: 0.5, height: 0.5) }
    capture.moved(dx: 1, dy: 0)
    capture.moved(dx: 1, dy: 0)
    #expect(events.filter { $0.type == Evdev.rel }.map(\.value) == [1])
}

@Test @MainActor func discreteWheelDoesNotInheritTrackpadDirection() throws {
    let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                     wheel1: 1, wheel2: 0, wheel3: 0))
    let event = try #require(NSEvent(cgEvent: wheel))
    #expect(!PointerCapture.trackpadScroll(event, touching: 0, touched: Date()))
    #expect(!PointerCapture.trackpadScroll(event, touching: 1, touched: Date()))
}

@Test @MainActor func inputMacStyleMotionUsesItsOwnMouse() {
    var raw = [Proto.Event](), mac = [Proto.Event]()
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { raw += $0 },
                                 mouseMac: MouseInput { mac += $0 })
    capture.moved(dx: 4, dy: 0)
    capture.macStyle = true
    capture.moved(dx: 0, dy: -3)
    #expect(raw.filter { $0.type == Evdev.rel }.map(\.value) == [4])
    #expect(mac.filter { $0.type == Evdev.rel }.map(\.value) == [-3])
}

@Test @MainActor func inputFocusLossDropsContactsAndLatePressure() {
    var events = [Proto.Event]()
    let pad = TrackpadInput(size: (14000, 8000)) { events += $0 }
    pad.enable(true)
    pad.updateRaw([contact(1, 0.5)])
    pad.pressure(stage: 1)
    pad.enable(false)
    #expect(!pad.active && !pad.raw)
    #expect(events.filter { $0.code == Evdev.btnLeft }.map(\.value) == [1, 0])
    events = []
    pad.pressure(stage: 1)
    pad.updateRaw([contact(2, 0.7)])
    pad.updateAppKit([contact(2, 0.7)])
    #expect(events.isEmpty)
    pad.enable(true)
    #expect(!pad.representsMotion())
    pad.updateAppKit([contact(9, 0.5)])
    #expect(events.contains { $0.type == Evdev.abs && $0.code == Evdev.absX })
}

@Test @MainActor func inputFocusLossReleasesKeyboardAndAbsolutePointerOnce() throws {
    var keyboard = [Proto.Event](), pointer = [Proto.Event]()
    let input = InputTranslator(scanout: 2) { device, events in
        if device == Proto.keyboard { keyboard += events }
        if device == Proto.pointer(2) { pointer += events }
    }
    let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              eventNumber: 1, clickCount: 1, pressure: 1))
    input.key(42, down: true)
    input.button(down, down: true)
    input.releaseAll()
    input.releaseAll()
    input.button(down, down: false)
    #expect(keyboard.filter { $0.code == 42 }.map(\.value) == [1, 0])
    #expect(pointer.filter { $0.code == Evdev.btnLeft }.map(\.value) == [1, 0])
}

@Test func inputTapTracksGrantsRevocationAndInvalidation() {
    #expect(KeyTap.action(trusted: false, installed: false, enabled: false) == .keep)
    #expect(KeyTap.action(trusted: true, installed: false, enabled: false) == .install)
    #expect(KeyTap.action(trusted: true, installed: true, enabled: true) == .keep)
    #expect(KeyTap.action(trusted: true, installed: true, enabled: false) == .install)
    #expect(KeyTap.action(trusted: false, installed: true, enabled: true) == .remove)
}

private func keyPairs(_ events: [Proto.Event]) -> [[Int]] {
    events.filter { $0.type == Evdev.key }.map { [Int($0.code), Int($0.value)] }
}

@Test func bridgeFastPathParsesActiveApp() {
    var payload = Data([10])
    payload.append(contentsOf: "active-app".utf8)
    payload.append(contentsOf: "org.kde.konsole\0ignored".utf8)
    #expect(Bridge.activeApp(payload) == "org.kde.konsole")

    var empty = Data([10])
    empty.append(contentsOf: "active-app".utf8)
    #expect(Bridge.activeApp(empty) == "")

    var desktop = Data([7])
    desktop.append(contentsOf: "desktop".utf8)
    desktop.append(contentsOf: "plasma".utf8)
    #expect(Bridge.desktop(desktop) == "plasma")

    var other = Data([5])
    other.append(contentsOf: "other".utf8)
    #expect(Bridge.activeApp(other) == nil)
    #expect(Bridge.desktop(other) == nil)
}

@Test func commandKeysClassifyTerminalsAndMapping() {
    #expect(CommandKeys.isTerminal("org.kde.konsole"))
    #expect(CommandKeys.isTerminal("konsole"))
    #expect(CommandKeys.isTerminal("org.kde.kwi"))
    #expect(CommandKeys.isTerminal("kwi"))
    #expect(CommandKeys.isTerminal("org.gnome.Console"))
    #expect(CommandKeys.isTerminal("org.gnome.Ptyxis"))
    #expect(CommandKeys.isTerminal("org.gnome.Ptyxis.Profile"))
    #expect(CommandKeys.isTerminal("org.gnome.Terminal"))
    #expect(CommandKeys.isTerminal("com.mitchellh.ghostty"))
    #expect(CommandKeys.isTerminal("ghostty-debug"))
    #expect(CommandKeys.isTerminal("rex-linux"))
    #expect(CommandKeys.isTerminal("com.superlogical.Rex"))
    #expect(!CommandKeys.isTerminal("kitty"))
    #expect(!CommandKeys.isTerminal("xfce4-terminal"))
    #expect(!CommandKeys.isTerminal("chromium"))
    #expect(!CommandKeys.isTerminal("org.kde.dolphin"))
    #expect(!CommandKeys.isTerminal(""))
    #expect(CommandKeys.isSigintProne("org.kde.konsole"))
    #expect(CommandKeys.isSigintProne("org.gnome.Ptyxis"))
    #expect(!CommandKeys.isSigintProne("org.gnome.Console"))
    #expect(!CommandKeys.isSigintProne("org.kde.kwi"))
    #expect(!CommandKeys.isSigintProne("com.mitchellh.ghostty"))
    #expect(!CommandKeys.isSigintProne("rex-linux"))

    let gui = KeyShortcuts(terminal: false)
    let term = KeyShortcuts(terminal: true)
    let safeTerm = KeyShortcuts(terminal: true, sigintProne: true)

    #expect(CommandKeys.commandChords(linux: Evdev.keyC, shift: false, option: false,
                                      control: false, state: gui) == nil)
    #expect(CommandKeys.commandChords(linux: Evdev.leftArrow, shift: false, option: false,
                                      control: false, state: gui) == [KeyChord(code: Evdev.home)])
    #expect(CommandKeys.commandChords(linux: Evdev.upArrow, shift: true, option: false,
                                      control: false, state: gui)
        == [KeyChord(code: Evdev.home, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.space, shift: false, option: false,
                                      control: false, state: gui)
        == [.metaTap])
    #expect(CommandKeys.commandChords(linux: Evdev.leftBrace, shift: true, option: false,
                                      control: false, state: gui)
        == [KeyChord(code: Evdev.pageUp, ctrl: true)])
    #expect(CommandKeys.switcherKey(Evdev.tab, option: false, control: false))
    #expect(CommandKeys.switcherKey(Evdev.grave, option: false, control: false))
    #expect(!CommandKeys.switcherKey(Evdev.tab, option: true, control: false))
    #expect(!CommandKeys.switcherKey(Evdev.tab, option: false, control: true))
    #expect(CommandKeys.commandChords(linux: Evdev.tab, shift: false, option: false,
                                      control: false, state: gui) == nil)
    #expect(CommandKeys.commandChords(linux: Evdev.keyC, shift: false, option: false,
                                      control: false, state: term)
        == [KeyChord(code: Evdev.keyC, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyC, shift: false, option: false,
                                      control: false, state: safeTerm)
        == [KeyChord(code: Evdev.insert, ctrl: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyK, shift: false, option: false,
                                      control: false, state: term)
        == [KeyChord(code: Evdev.keyL, ctrl: true)])
    #expect(CommandKeys.optionChords(linux: Evdev.leftArrow, shift: true, control: false, terminal: false)
        == [KeyChord(code: Evdev.leftArrow, ctrl: true, shift: true)])
    #expect(CommandKeys.optionChords(linux: Evdev.backspace, shift: false, control: false, terminal: true)
        == [KeyChord(code: Evdev.keyW, ctrl: true)])
    #expect(CommandKeys.optionChords(linux: Evdev.deleteForward, shift: false, control: false, terminal: true)
        == [KeyChord(code: Evdev.esc), KeyChord(code: Evdev.keyD)])
    #expect(CommandKeys.controlChords(linux: Evdev.keyA, terminal: false) == [KeyChord(code: Evdev.home)])
    #expect(CommandKeys.controlChords(linux: Evdev.keyK, terminal: false)
        == [KeyChord(code: Evdev.end, shift: true), KeyChord(code: Evdev.backspace)])
    #expect(CommandKeys.controlChords(linux: Evdev.keyA, terminal: true) == nil)
}

@Test func windowHideAndMinimizeUseDesktopBindings() {
    let gnome = KeyShortcuts(terminal: false, desktop: .gnome)
    let gnomeTerminal = KeyShortcuts(terminal: true, desktop: .gnome)
    let plasma = KeyShortcuts(terminal: false, desktop: .plasma)
    let plasmaTerminal = KeyShortcuts(terminal: true, desktop: .plasma)
    let unknown = KeyShortcuts(terminal: false)

    for code in [Evdev.keyH, Evdev.keyM] {
        #expect(CommandKeys.commandChords(linux: code, shift: false, option: false,
                                          control: false, state: gnome)
            == [KeyChord(code: Evdev.keyH, meta: true)])
        #expect(CommandKeys.commandChords(linux: code, shift: false, option: false,
                                          control: false, state: gnomeTerminal)
            == [KeyChord(code: Evdev.keyH, meta: true)])
        #expect(CommandKeys.commandChords(linux: code, shift: false, option: false,
                                          control: false, state: plasma)
            == [KeyChord(code: Evdev.pageDown, meta: true)])
        #expect(CommandKeys.commandChords(linux: code, shift: false, option: false,
                                          control: false, state: plasmaTerminal)
            == [KeyChord(code: Evdev.pageDown, meta: true)])
        #expect(CommandKeys.commandChords(linux: code, shift: false, option: false,
                                          control: false, state: unknown)
            == [KeyChord(code: Evdev.keyH, meta: true)])
    }
    #expect(CommandKeys.commandChords(linux: Evdev.keyM, shift: true, option: false,
                                      control: false, state: gnome) == nil)
}

@Test func screenshotKeybinds() {
    let gnome = KeyShortcuts(terminal: false, desktop: .gnome)
    let plasma = KeyShortcuts(terminal: false, desktop: .plasma)
    let unknown = KeyShortcuts(terminal: false)

    #expect(CommandKeys.screenshotAction(linux: Evdev.key3, shift: true, option: false,
                                         control: false, state: gnome)
        == .keys([KeyChord(code: Evdev.printScreen, shift: true)]))
    #expect(CommandKeys.screenshotAction(linux: Evdev.key4, shift: true, option: false,
                                         control: false, state: gnome)
        == .keys([KeyChord(code: Evdev.printScreen)]))
    #expect(CommandKeys.screenshotAction(linux: Evdev.key5, shift: true, option: false,
                                         control: false, state: gnome)
        == .keys([KeyChord(code: Evdev.printScreen)]))
    #expect(CommandKeys.screenshotAction(linux: Evdev.key4, shift: true, option: false,
                                         control: true, state: gnome)
        == .keys([KeyChord(code: Evdev.printScreen)]))
    #expect(CommandKeys.screenshotAction(linux: Evdev.key3, shift: true, option: false,
                                         control: false, state: unknown)
        == .keys([KeyChord(code: Evdev.printScreen, shift: true)]))

    #expect(CommandKeys.screenshotAction(linux: Evdev.key3, shift: true, option: false,
                                         control: false, state: plasma)
        == .guest(.full, clipboard: false))
    #expect(CommandKeys.screenshotAction(linux: Evdev.key4, shift: true, option: false,
                                         control: true, state: plasma)
        == .guest(.area, clipboard: true))
    #expect(CommandKeys.screenshotAction(linux: Evdev.key5, shift: true, option: false,
                                         control: false, state: plasma)
        == .guest(.ui, clipboard: false))

    #expect(CommandKeys.screenshotAction(linux: Evdev.key3, shift: false, option: false,
                                         control: false, state: plasma) == nil)
    #expect(CommandKeys.screenshotAction(linux: Evdev.key3, shift: true, option: true,
                                         control: false, state: plasma) == nil)
    #expect(CommandKeys.screenshotAction(linux: Evdev.keyC, shift: true, option: false,
                                         control: false, state: plasma) == nil)
}

@Test func ghosttyAndRexTerminalOverrides() {
    let ghostty = KeyShortcuts(terminal: true, appClass: "com.mitchellh.ghostty")
    let rex = KeyShortcuts(terminal: true, appClass: "rex-linux")
    let kwi = KeyShortcuts(terminal: true, appClass: "org.kde.kwi")
    let plain = KeyShortcuts(terminal: true, appClass: "org.kde.konsole")

    #expect(CommandKeys.commandChords(linux: Evdev.keyK, shift: false, option: false,
                                      control: false, state: kwi)
        == [KeyChord(code: Evdev.keyL, ctrl: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyK, shift: false, option: false,
                                      control: false, state: plain)
        == [KeyChord(code: Evdev.keyK, ctrl: true, shift: true)])

    #expect(CommandKeys.commandChords(linux: Evdev.keyEqual, shift: false, option: false,
                                      control: false, state: ghostty)
        == [KeyChord(code: Evdev.keyEqual, ctrl: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyEqual, shift: false, option: false,
                                      control: false, state: plain)
        == [KeyChord(code: Evdev.keyEqual, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyD, shift: false, option: false,
                                      control: false, state: ghostty)
        == [KeyChord(code: Evdev.keyO, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyD, shift: true, option: false,
                                      control: false, state: ghostty)
        == [KeyChord(code: Evdev.keyE, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyK, shift: false, option: false,
                                      control: false, state: ghostty)
        == [KeyChord(code: Evdev.keyL, ctrl: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyI, shift: false, option: true,
                                      control: false, state: ghostty)
        == [KeyChord(code: Evdev.keyI, ctrl: true, shift: true)])

    #expect(CommandKeys.commandChords(linux: Evdev.keyD, shift: false, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.keyD, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyD, shift: true, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.keyE, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyEqual, shift: false, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.keyEqual, ctrl: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyK, shift: false, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.keyK, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.keyP, shift: false, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.keyP, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.leftBrace, shift: true, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.leftBrace, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.enter, shift: true, option: false,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.keyZ, ctrl: true, shift: true)])
    #expect(CommandKeys.commandChords(linux: Evdev.leftArrow, shift: false, option: true,
                                      control: false, state: rex)
        == [KeyChord(code: Evdev.leftArrow, ctrl: true, shift: true)])
}

@Test @MainActor func commandUsesVirtualRightControl() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    input.commandKey(0x37, down: true)
    input.keyByMac(0x08, down: true)
    input.keyByMac(0x08, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[97, 1], [46, 1], [46, 0], [97, 0]])

    events = []
    input.commandKey(0x37, down: true)
    input.keyByMac(0x31, down: true)
    input.keyByMac(0x31, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[125, 1], [125, 0]])
}

@Test @MainActor func commandNavigationMapsArrowsAndSelection() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    func chord(_ mac: UInt16, expected: [[Int]]) {
        events = []
        input.commandKey(0x37, down: true)
        input.keyByMac(mac, down: true)
        input.keyByMac(mac, down: false)
        input.commandKey(0x37, down: false)
        #expect(keyPairs(events) == expected)
    }

    chord(0x7B, expected: [[102, 1], [102, 0]])                              // Cmd-Left: Home
    chord(0x7C, expected: [[107, 1], [107, 0]])                              // Cmd-Right: End
    chord(0x7E, expected: [[29, 1], [102, 1], [102, 0], [29, 0]])            // Cmd-Up: Ctrl-Home
    chord(0x7D, expected: [[29, 1], [107, 1], [107, 0], [29, 0]])            // Cmd-Down: Ctrl-End
    chord(0x30, expected: [[56, 1], [15, 1], [15, 0], [56, 0]])              // Cmd-Tab: Alt-Tab
    chord(0x32, expected: [[56, 1], [41, 1], [41, 0], [56, 0]])              // Cmd-`: Alt-`
    chord(0x33, expected: [[29, 1], [42, 1], [14, 1], [14, 0], [42, 0], [29, 0]]) // Cmd-Backspace
    chord(0x2F, expected: [[1, 1], [1, 0]])                                  // Cmd-. : Escape

    events = []
    input.trackModifiers(shift: true, control: false, option: false)
    input.key(Evdev.leftShift, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x21, down: true)                                         // Shift-Cmd-[
    input.keyByMac(0x21, down: false)
    input.commandKey(0x37, down: false)
    input.key(Evdev.leftShift, down: false)
    #expect(keyPairs(events) == [[42, 1], [42, 0], [29, 1], [104, 1], [104, 0], [29, 0], [42, 1], [42, 0]])
}

@Test @MainActor func controlReachesPointerAndKeepsStandaloneSuperTap() throws {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    input.trackModifiers(shift: false, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: false)
    #expect(events.isEmpty)
    let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [.control],
                                                timestamp: 0, windowNumber: 0, context: nil,
                                                eventNumber: 1, clickCount: 1, pressure: 1))
    input.button(click, down: true)
    input.controlKey(0x3B, down: false, terminal: false)
    #expect(keyPairs(events) == [[125, 1], [272, 1], [125, 0]])

    events = []
    input.controlKey(0x3B, down: true, terminal: false)
    input.controlKey(0x3B, down: false, terminal: false)
    #expect(keyPairs(events) == [[125, 1], [125, 0]])
}

@Test @MainActor func pointerClicksCarryCommandShiftOptionAndControlModifiers() throws {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }
    let rightDown = try mouseEvent(.rightMouseDown, .right)
    let rightUp = try mouseEvent(.rightMouseUp, .right)
    let middleDown = try mouseEvent(.otherMouseDown, .center)
    let middleUp = try mouseEvent(.otherMouseUp, .center)

    // Cmd-Shift-right click sends Shift + RightControl + right button.
    input.trackModifiers(shift: true, control: false, option: false)
    input.key(Evdev.leftShift, down: true)
    input.commandKey(0x37, down: true)
    input.button(rightDown, down: true)
    input.button(rightUp, down: false)
    input.commandKey(0x37, down: false)
    input.key(Evdev.leftShift, down: false)
    #expect(keyPairs(events) == [[42, 1], [97, 1], [273, 1], [273, 0], [97, 0], [42, 0]])

    // Cmd-Option-middle click sends Alt + RightControl + middle button.
    events = []
    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.commandKey(0x37, down: true)
    input.button(middleDown, down: true)
    input.button(middleUp, down: false)
    input.commandKey(0x37, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[56, 1], [97, 1], [274, 1], [274, 0], [97, 0], [56, 0]])

    // Option alone still flushes Alt for another right click.
    events = []
    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.button(rightDown, down: true)
    input.button(rightUp, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[56, 1], [273, 1], [273, 0], [56, 0]])
}

@Test @MainActor func commandClickSendsRightControlForCtrlClick() throws {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }
    let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [.command],
                                               timestamp: 0, windowNumber: 0, context: nil,
                                               eventNumber: 1, clickCount: 1, pressure: 1))
    let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [.command],
                                             timestamp: 0, windowNumber: 0, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1))

    input.commandKey(0x37, down: true)
    input.button(down, down: true)
    input.button(up, down: false)
    input.button(down, down: true)
    input.button(up, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[97, 1], [272, 1], [272, 0], [272, 1], [272, 0], [97, 0]])
}

@Test @MainActor func commandHideAndMinimizeUseDesktopBindings() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: true, desktop: .gnome) }

    // Cmd-M in a terminal must minimize the window, not send Control-M,
    // and repeats while held.
    input.commandKey(0x37, down: true)
    input.keyByMac(0x2E, down: true)
    input.keyByMac(0x2E, down: true, repeating: true)
    input.keyByMac(0x2E, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[125, 1], [35, 1], [35, 0], [125, 0],
                                 [125, 1], [35, 1], [35, 0], [125, 0]])

    // Cmd-H on Plasma minimizes with Meta-PageDown.
    events = []
    input.shortcuts = { KeyShortcuts(terminal: false, desktop: .plasma) }
    input.commandKey(0x37, down: true)
    input.keyByMac(0x04, down: true)
    input.keyByMac(0x04, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[125, 1], [109, 1], [109, 0], [125, 0]])
}

@Test @MainActor func commandSpaceTapsSuperWithoutKeyZero() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    input.commandKey(0x37, down: true)
    input.keyByMac(0x31, down: true)
    input.keyByMac(0x31, down: true, repeating: true)
    input.keyByMac(0x31, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[125, 1], [125, 0]])
}

@Test @MainActor func screenshotKeysUseNativeGnomeActionsAndClipboardControl() {
    var events = [Proto.Event]()
    var shots = [(ScreenshotTarget, Bool)]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false, desktop: .gnome) }
    input.screenshot = { shots.append(($0, $1)) }

    // Cmd-Shift-3: full screen through Shift-Print.
    input.trackModifiers(shift: true, control: false, option: false)
    input.key(Evdev.leftShift, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x14, down: true)
    input.keyByMac(0x14, down: false)
    input.commandKey(0x37, down: false)
    input.key(Evdev.leftShift, down: false)
    #expect(keyPairs(events) == [[42, 1], [99, 1], [99, 0], [42, 0]])
    #expect(shots.isEmpty)

    // Cmd-Shift-4: the screenshot UI through Print, releasing Shift first.
    events = []
    input.trackModifiers(shift: true, control: false, option: false)
    input.key(Evdev.leftShift, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x15, down: true)
    input.keyByMac(0x15, down: false)
    input.commandKey(0x37, down: false)
    input.key(Evdev.leftShift, down: false)
    #expect(keyPairs(events) == [[42, 1], [42, 0], [99, 1], [99, 0], [42, 1], [42, 0]])

    // Control-Cmd-Shift-3 in a terminal: physical Control never reaches the
    // guest as Left Control, and its release does not tap Super.
    events = []
    input.shortcuts = { KeyShortcuts(terminal: true, desktop: .gnome) }
    input.trackModifiers(shift: true, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: true)
    input.key(Evdev.leftShift, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x14, down: true)
    input.keyByMac(0x14, down: false)
    input.commandKey(0x37, down: false)
    input.key(Evdev.leftShift, down: false)
    input.controlKey(0x3B, down: false, terminal: true)
    #expect(keyPairs(events) == [[42, 1], [99, 1], [99, 0], [42, 0]])
    #expect(shots.isEmpty)
}

@Test @MainActor func plasmaScreenshotAsksSpectacleAndConsumesClipboardControl() {
    var events = [Proto.Event]()
    var shots = [(ScreenshotTarget, Bool)]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false, desktop: .plasma) }
    input.screenshot = { shots.append(($0, $1)) }

    input.trackModifiers(shift: true, control: false, option: false)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x15, down: true)
    input.keyByMac(0x15, down: true, repeating: true)
    input.keyByMac(0x15, down: false)
    input.commandKey(0x37, down: false)
    #expect(shots.map { $0.0 } == [.area])
    #expect(shots.map { $0.1 } == [false])
    #expect(events.isEmpty)

    shots = []
    events = []
    input.trackModifiers(shift: true, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: false)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x14, down: true)
    input.keyByMac(0x14, down: false)
    input.commandKey(0x37, down: false)
    input.controlKey(0x3B, down: false, terminal: false)
    #expect(shots.map { $0.0 } == [.full])
    #expect(shots.map { $0.1 } == [true])
    #expect(events.isEmpty)

    shots = []
    input.trackModifiers(shift: true, control: false, option: false)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x17, down: true)
    input.keyByMac(0x17, down: false)
    input.commandKey(0x37, down: false)
    #expect(shots.map { $0.0 } == [.ui])
    #expect(shots.map { $0.1 } == [false])
}

@Test @MainActor func shortcutsRepeatOnlyWhileTheirModifiersStayHeld() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    // Cmd-Left repeats Home, then stops when Command releases with Left held.
    input.commandKey(0x37, down: true)
    input.keyByMac(0x7B, down: true)
    input.keyByMac(0x7B, down: true, repeating: true)
    #expect(keyPairs(events) == [[102, 1], [102, 0], [102, 1], [102, 0]])
    input.commandKey(0x37, down: false)
    input.keyByMac(0x7B, down: true, repeating: true)
    input.keyByMac(0x7B, down: false)
    #expect(keyPairs(events) == [[102, 1], [102, 0], [102, 1], [102, 0]])

    // Releasing Shift stops Cmd-Shift-Left instead of repeating Cmd-Left.
    events = []
    input.trackModifiers(shift: true, control: false, option: false)
    input.key(Evdev.leftShift, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x7B, down: true)
    input.keyByMac(0x7B, down: true, repeating: true)
    #expect(keyPairs(events) == [[42, 1], [102, 1], [102, 0], [102, 1], [102, 0]])
    input.trackModifiers(shift: false, control: false, option: false)
    input.key(Evdev.leftShift, down: false)
    input.keyByMac(0x7B, down: true, repeating: true)
    input.keyByMac(0x7B, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[42, 1], [102, 1], [102, 0], [102, 1], [102, 0], [42, 0]])

    // A Command fallback (Cmd-V) repeats through macOS repeats by tapping V,
    // and releasing Command stops it without leaving V repeating unmodified.
    events = []
    input.commandKey(0x37, down: true)
    input.keyByMac(0x09, down: true)
    input.keyByMac(0x09, down: true, repeating: true)
    #expect(keyPairs(events) == [[97, 1], [47, 1], [47, 0], [47, 1], [47, 0]])
    input.commandKey(0x37, down: false)
    input.keyByMac(0x09, down: true, repeating: true)
    input.keyByMac(0x09, down: false)
    #expect(keyPairs(events) == [[97, 1], [47, 1], [47, 0], [47, 1], [47, 0], [97, 0]])

    // Option fallback taps Alt-A while Option is held, then stops on release.
    events = []
    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.keyByMac(0x00, down: true)
    input.keyByMac(0x00, down: true, repeating: true)
    #expect(keyPairs(events) == [[56, 1], [30, 1], [30, 0], [30, 1], [30, 0]])
    input.optionKey(0x3A, down: false)
    input.keyByMac(0x00, down: true, repeating: true)
    input.keyByMac(0x00, down: false)
    #expect(keyPairs(events) == [[56, 1], [30, 1], [30, 0], [30, 1], [30, 0], [56, 0]])

    // A held Shift-arrow repeats on macOS repeats and stops when Shift lifts.
    events = []
    input.trackModifiers(shift: true, control: false, option: false)
    input.key(Evdev.leftShift, down: true)
    input.keyByMac(0x7B, down: true)
    input.keyByMac(0x7B, down: true, repeating: true)
    #expect(keyPairs(events) == [[42, 1], [105, 1], [105, 0], [105, 1], [105, 0]])
    input.trackModifiers(shift: false, control: false, option: false)
    input.key(Evdev.leftShift, down: false)
    input.keyByMac(0x7B, down: true, repeating: true)
    input.keyByMac(0x7B, down: false)
    #expect(keyPairs(events) == [[42, 1], [105, 1], [105, 0], [105, 1], [105, 0], [42, 0]])
}

@Test @MainActor func optionAndControlMappingsRepeatUntilModifierReleases() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    // Option-Left repeats and Option its tap suppression stays intact.
    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.keyByMac(0x7B, down: true)
    input.keyByMac(0x7B, down: true, repeating: true)
    #expect(keyPairs(events) == [[29, 1], [105, 1], [105, 0], [29, 0],
                                 [29, 1], [105, 1], [105, 0], [29, 0]])
    input.optionKey(0x3A, down: false)
    input.keyByMac(0x7B, down: true, repeating: true)
    input.keyByMac(0x7B, down: false)
    #expect(keyPairs(events) == [[29, 1], [105, 1], [105, 0], [29, 0],
                                 [29, 1], [105, 1], [105, 0], [29, 0]])

    // Control-A repeats the Emacs Home mapping until Control releases.
    events = []
    input.trackModifiers(shift: false, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: false)
    input.keyByMac(0x00, down: true)
    input.keyByMac(0x00, down: true, repeating: true)
    input.controlKey(0x3B, down: false, terminal: false)
    input.keyByMac(0x00, down: true, repeating: true)
    input.keyByMac(0x00, down: false)
    #expect(keyPairs(events) == [[125, 1], [125, 0], [102, 1], [102, 0], [125, 1],
                                 [125, 0], [102, 1], [102, 0], [125, 1],
                                 [125, 0]])
}

@Test @MainActor func commandReleaseEndsSwitcherAndSwallowsHeldKey() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    input.commandKey(0x37, down: true)
    input.keyByMac(0x30, down: true)
    input.keyByMac(0x30, down: true, repeating: true)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [15, 1], [15, 0]])
    input.optionKey(0x3A, down: true)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [15, 1], [15, 0]])
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [15, 1], [15, 0], [56, 0]])

    events = []
    input.keyByMac(0x30, down: true, repeating: true)
    input.keyByMac(0x30, down: false)
    #expect(keyPairs(events).isEmpty)

    events = []
    input.commandKey(0x37, down: true)
    input.keyByMac(0x30, down: true)
    input.keyByMac(0x35, down: true)
    input.keyByMac(0x35, down: false)
    input.keyByMac(0x30, down: true, repeating: true)
    input.keyByMac(0x30, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [1, 1], [1, 0], [56, 0]])
}

@Test @MainActor func commandTabTapsCycleUntilCommandReleases() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    input.commandKey(0x37, down: true)
    input.keyByMac(0x30, down: true)
    input.keyByMac(0x30, down: true, repeating: true)
    input.keyByMac(0x30, down: false)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [15, 1], [15, 0]])

    input.keyByMac(0x30, down: true)
    input.keyByMac(0x30, down: false)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [15, 1], [15, 0],
                                 [15, 1], [15, 0]])
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[56, 1], [15, 1], [15, 0], [15, 1], [15, 0],
                                 [15, 1], [15, 0], [56, 0]])
}

@Test @MainActor func terminalCopyAndKonsolePtyxisFix() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }

    input.shortcuts = { KeyShortcuts(terminal: true) }
    input.commandKey(0x37, down: true)
    input.keyByMac(0x08, down: true)
    input.keyByMac(0x08, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[29, 1], [42, 1], [46, 1], [46, 0], [42, 0], [29, 0]])

    events = []
    input.shortcuts = { KeyShortcuts(terminal: true, sigintProne: true) }
    input.commandKey(0x37, down: true)
    input.keyByMac(0x08, down: true)
    input.keyByMac(0x08, down: false)
    input.commandKey(0x37, down: false)
    #expect(keyPairs(events) == [[29, 1], [110, 1], [110, 0], [29, 0]])

    events = []
    input.shortcuts = { KeyShortcuts(terminal: true) }
    input.trackModifiers(shift: false, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: true)
    input.keyByMac(0x08, down: true)
    input.keyByMac(0x08, down: false)
    input.controlKey(0x3B, down: false, terminal: true)
    #expect(keyPairs(events) == [[29, 1], [46, 1], [46, 0], [29, 0]])
}

@Test @MainActor func rightControlKeepsCommandControlDistinctAndMapsEmacs() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    // GUI physical Control is Super, so Command-Control-C keeps both.
    input.trackModifiers(shift: false, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: false)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x08, down: true)
    input.keyByMac(0x08, down: false)
    input.commandKey(0x37, down: false)
    input.controlKey(0x3B, down: false, terminal: false)
    #expect(keyPairs(events) == [[125, 1], [97, 1], [46, 1], [46, 0], [97, 0], [125, 0]])

    // Physical Control-A in a GUI app is Emacs beginning-of-line.
    events = []
    input.trackModifiers(shift: false, control: true, option: false)
    input.controlKey(0x3B, down: true, terminal: false)
    input.keyByMac(0x00, down: true)
    input.keyByMac(0x00, down: false)
    input.controlKey(0x3B, down: false, terminal: false)
    #expect(keyPairs(events) == [[125, 1], [125, 0], [102, 1], [102, 0], [125, 1], [125, 0]])
}

@Test @MainActor func ghosttyInspectorDoesNotEmitOptionTap() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: true, appClass: "com.mitchellh.ghostty") }

    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x22, down: true)                                         // Option-Cmd-I
    input.keyByMac(0x22, down: false)
    input.commandKey(0x37, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[29, 1], [42, 1], [23, 1], [23, 0], [42, 0], [29, 0]])
}

@Test @MainActor func optionNavigationAndDeletionDoNotLeakAlt() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.keyByMac(0x7B, down: true)
    input.keyByMac(0x7B, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[29, 1], [105, 1], [105, 0], [29, 0]])

    events = []
    input.shortcuts = { KeyShortcuts(terminal: true) }
    input.optionKey(0x3A, down: true)
    input.keyByMac(0x33, down: true)                                         // Option-Backspace
    input.keyByMac(0x33, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[29, 1], [17, 1], [17, 0], [29, 0]])

    events = []
    input.optionKey(0x3A, down: true)
    input.keyByMac(0x75, down: true)                                         // Option-Delete
    input.keyByMac(0x75, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[1, 1], [1, 0], [32, 1], [32, 0]])
}

@Test @MainActor func commandCombinationsKeepOptionAndControlRoles() {
    var events = [Proto.Event]()
    let input = InputTranslator(scanout: 0) { _, e in events += e }
    input.shortcuts = { KeyShortcuts(terminal: false) }

    // Cmd-Option-I: Option is Alt and Command is Right Control.
    input.trackModifiers(shift: false, control: false, option: true)
    input.optionKey(0x3A, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x22, down: true)
    input.keyByMac(0x22, down: false)
    input.commandKey(0x37, down: false)
    input.optionKey(0x3A, down: false)
    #expect(keyPairs(events) == [[56, 1], [97, 1], [23, 1], [23, 0], [97, 0], [56, 0]])

    // Cmd-Ctrl-Option-C also translates; physical Control is Super.
    events = []
    input.trackModifiers(shift: false, control: true, option: true)
    input.controlKey(0x3B, down: true, terminal: false)
    input.optionKey(0x3A, down: true)
    input.commandKey(0x37, down: true)
    input.keyByMac(0x08, down: true)
    input.keyByMac(0x08, down: false)
    input.commandKey(0x37, down: false)
    input.optionKey(0x3A, down: false)
    input.controlKey(0x3B, down: false, terminal: false)
    #expect(keyPairs(events) == [[125, 1], [56, 1], [97, 1], [46, 1], [46, 0], [97, 0], [56, 0], [125, 0]])
}

@Test func scrollingPreservesTheExistingMachinePreference() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(Config.ScrollSource.read(defaults) == .mac)
    defaults.set(false, forKey: "followScrolling")
    #expect(Config.ScrollSource.read(defaults) == .linux)
    defaults.set("custom", forKey: "scrollSource")
    #expect(Config.ScrollSource.read(defaults) == .custom)
}

@Test @MainActor func macMotionScalesAcrossDisplaysWithoutMovingTheRawMouse() {
    var mac = [Proto.Event]()
    let capture = PointerCapture(trackpad: nil, mouse: MouseInput { _ in Issue.record("raw motion") },
                                 mouseMac: MouseInput { mac += $0 })
    capture.macStyle = true
    capture.motionScale = { CGSize(width: 0.5, height: 2) }
    capture.moved(dx: 4, dy: -3)
    #expect(mac.filter { $0.type == Evdev.rel }.map(\.value) == [2, -6])
}
