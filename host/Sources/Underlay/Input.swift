// macOS events to evdev events for the guest.
import AppKit

enum Evdev {
    static let syn: UInt16 = 0x00, key: UInt16 = 0x01, rel: UInt16 = 0x02, abs: UInt16 = 0x03
    static let btnLeft: UInt16 = 0x110, btnRight: UInt16 = 0x111, btnMiddle: UInt16 = 0x112
    static let btnSide: UInt16 = 0x113, btnExtra: UInt16 = 0x114
    static let relHWheel: UInt16 = 0x06, relWheel: UInt16 = 0x08
    static let relWheelHiRes: UInt16 = 0x0b, relHWheelHiRes: UInt16 = 0x0c
    static let relX: UInt16 = 0x00, relY: UInt16 = 0x01
    static let absX: UInt16 = 0x00, absY: UInt16 = 0x01
    static let absMtSlot: UInt16 = 0x2f, absMtPositionX: UInt16 = 0x35, absMtPositionY: UInt16 = 0x36
    static let absMtTouchMajor: UInt16 = 0x30, absMtTouchMinor: UInt16 = 0x31
    static let absMtTrackingID: UInt16 = 0x39
    static let btnTouch: UInt16 = 0x14a
    static let leftCtrl: UInt16 = 29, leftShift: UInt16 = 42, leftAlt: UInt16 = 56
    static let leftMeta: UInt16 = 125, rightCtrl: UInt16 = 97, rightMeta: UInt16 = 126
    static let esc: UInt16 = 1, backspace: UInt16 = 14, tab: UInt16 = 15, enter: UInt16 = 28, space: UInt16 = 57
    static let home: UInt16 = 102, end: UInt16 = 107
    static let pageUp: UInt16 = 104, pageDown: UInt16 = 109
    static let leftArrow: UInt16 = 105, rightArrow: UInt16 = 106
    static let upArrow: UInt16 = 103, downArrow: UInt16 = 108
    static let insert: UInt16 = 110, deleteForward: UInt16 = 111, printScreen: UInt16 = 99
    static let grave: UInt16 = 41, leftBrace: UInt16 = 26, rightBrace: UInt16 = 27
    static let keyMinus: UInt16 = 12, keyEqual: UInt16 = 13, keyDot: UInt16 = 52
    static let key3: UInt16 = 4, key4: UInt16 = 5, key5: UInt16 = 6
    static let keyA: UInt16 = 30, keyB: UInt16 = 48, keyC: UInt16 = 46, keyD: UInt16 = 32
    static let keyE: UInt16 = 18, keyF: UInt16 = 33, keyH: UInt16 = 35, keyI: UInt16 = 23, keyK: UInt16 = 37, keyL: UInt16 = 38
    static let keyM: UInt16 = 50, keyN: UInt16 = 49, keyO: UInt16 = 24, keyP: UInt16 = 25, keyQ: UInt16 = 16, keyS: UInt16 = 31
    static let keyT: UInt16 = 20, keyU: UInt16 = 22, keyV: UInt16 = 47, keyW: UInt16 = 17, keyZ: UInt16 = 44
    static let report = Proto.Event(type: syn, code: 0, value: 0)

    /// The tool key telling a touchpad's driver how many fingers are down.
    static func tool(fingers: Int) -> UInt16? {
        switch fingers {
        case 0: nil
        case 1: 0x145 // BTN_TOOL_FINGER
        case 2: 0x14d // BTN_TOOL_DOUBLETAP
        case 3: 0x14e // BTN_TOOL_TRIPLETAP
        case 4: 0x14f // BTN_TOOL_QUADTAP
        default: 0x148 // BTN_TOOL_QUINTTAP
        }
    }

    /// A mouse button by AppKit's number.
    static func button(_ n: Int) -> UInt16? {
        switch n {
        case 0: btnLeft
        case 1: btnRight
        case 2: btnMiddle
        case 3: btnSide
        case 4: btnExtra
        default: nil
        }
    }

    /// macOS virtual key code to Linux KEY_*, for an ANSI or ISO Magic
    /// Keyboard. The guest applies its own layout.
    static let keys: [UInt16: UInt16] = [
        0x00: 30, 0x01: 31, 0x02: 32, 0x03: 33, 0x04: 35, 0x05: 34, 0x06: 44, 0x07: 45,
        0x08: 46, 0x09: 47, 0x0A: 86, 0x0B: 48, 0x0C: 16, 0x0D: 17, 0x0E: 18, 0x0F: 19,
        0x10: 21, 0x11: 20, 0x12: 2, 0x13: 3, 0x14: 4, 0x15: 5, 0x16: 7, 0x17: 6,
        0x18: 13, 0x19: 10, 0x1A: 8, 0x1B: 12, 0x1C: 9, 0x1D: 11, 0x1E: 27, 0x1F: 24,
        0x20: 22, 0x21: 26, 0x22: 23, 0x23: 25, 0x24: 28, 0x25: 38, 0x26: 36, 0x27: 40,
        0x28: 37, 0x29: 39, 0x2A: 43, 0x2B: 51, 0x2C: 53, 0x2D: 49, 0x2E: 50, 0x2F: 52,
        0x30: 15, 0x31: 57, 0x32: 41, 0x33: 14, 0x35: 1, 0x36: 126, 0x37: 125, 0x38: 42,
        0x39: 58, 0x3A: 56, 0x3B: 29, 0x3C: 54, 0x3D: 100, 0x3E: 97, 0x3F: 464, 0x40: 187,
        0x41: 83, 0x43: 55, 0x45: 78, 0x47: 69, 0x48: 115, 0x49: 114, 0x4A: 113, 0x4B: 98,
        0x4C: 96, 0x4E: 74, 0x4F: 188, 0x50: 189, 0x51: 117, 0x52: 82, 0x53: 79, 0x54: 80,
        0x55: 81, 0x56: 75, 0x57: 76, 0x58: 77, 0x59: 71, 0x5A: 190, 0x5B: 72, 0x5C: 73,
        0x5D: 124, 0x5E: 89, 0x5F: 121, 0x60: 63, 0x61: 64, 0x62: 65, 0x63: 61, 0x64: 66,
        0x65: 67, 0x66: 94, 0x67: 87, 0x68: 92, 0x69: 183, 0x6A: 186, 0x6B: 70, 0x6D: 68,
        0x6F: 88, 0x71: 119, 0x72: 110, 0x73: 102, 0x74: 104, 0x75: 111, 0x76: 62,
        0x77: 107, 0x78: 60, 0x79: 109, 0x7A: 59, 0x7B: 105, 0x7C: 106, 0x7D: 108, 0x7E: 103,
        // The function row's own keys on recent Macs: Launchpad
        // (XF86LaunchB), Mission Control (XF86LaunchA), Dictation, Spotlight
        // (XF86Search), Do Not Disturb.
        0x83: 204, 0xA0: 120, 0xB0: 582, 0xB1: 217, 0xB2: 591,
    ]

    /// Media keys, which macOS sends as system-defined events (NX_KEYTYPE_*),
    /// to Linux KEY_*: volume, mute, play, next, previous, fast-forward,
    /// rewind. Brightness and the keyboard backlight are left to macOS: the
    /// guest has neither to drive.
    static let mediaKeys: [Int: UInt16] = [
        0: 115, 1: 114, 7: 113, 16: 164, 17: 163, 18: 165, 19: 208, 20: 168,
    ]

    /// The modifier flag each modifier key toggles, to tell press from
    /// release in flagsChanged.
    static let modifierFlag: [UInt16: NSEvent.ModifierFlags] = [
        0x38: .shift, 0x3C: .shift, 0x3B: .control, 0x3E: .control,
        0x3A: .option, 0x3D: .option, 0x37: .command, 0x36: .command,
        0x39: .capsLock, 0x3F: .function,
    ]

    // Device-dependent bits telling the left and right modifier apart.
    static let sideMask: [UInt16: UInt] = [
        0x38: 0x02, 0x3C: 0x04, 0x3B: 0x01, 0x3E: 0x2000, 0x3A: 0x20, 0x3D: 0x40,
        0x37: 0x08, 0x36: 0x10,
    ]
}

/// Wheel and two-finger scrolling as high-resolution wheel steps, 120 to a
/// notch, in the device's direction so the guest's natural scrolling applies.
struct WheelSteps {
    private var remainder = (x: 0.0, y: 0.0)

    mutating func events(_ e: NSEvent) -> [Proto.Event] {
        let direction = e.isDirectionInvertedFromDevice ? -1.0 : 1.0
        return events(x: e.scrollingDeltaX * direction, y: e.scrollingDeltaY * direction,
                      precise: e.hasPreciseScrollingDeltas)
    }

    mutating func events(x: Double, y: Double, precise: Bool) -> [Proto.Event] {
        // A desktop wheel notch typically scrolls several lines. AppKit
        // already includes the distance of each momentum frame in points.
        let perPoint = precise ? 120.0 / 36.0 : 120.0
        remainder.x += x * perPoint
        remainder.y += y * perPoint
        let hx = remainder.x.rounded(.towardZero), hy = remainder.y.rounded(.towardZero)
        remainder.x -= hx
        remainder.y -= hy
        var events: [Proto.Event] = []
        if hy != 0 { events.append(.init(type: Evdev.rel, code: Evdev.relWheelHiRes, value: Int32(hy))) }
        // Linux's horizontal axis points the other way.
        if hx != 0 { events.append(.init(type: Evdev.rel, code: Evdev.relHWheelHiRes, value: Int32(-hx))) }
        return events
    }
}

/// Turns one window's events into input frames for its scanout.
final class InputTranslator {
    let scanout: Int
    let send: (UInt8, [Proto.Event]) -> Void
    private var wheel = WheelSteps()
    /// Keys the guest has seen go down and not up.
    private var pointerButtons = Set<UInt16>()
    private var pressed = Set<UInt16>()
    /// Focused-app state, for tests or the current guest report.
    var shortcuts: () -> KeyShortcuts = { KeyShortcuts() }
    /// Runs a screenshot in the guest's desktop instead of sending keys.
    var screenshot: (ScreenshotTarget, Bool) -> Void = { target, clipboard in
        Bridge.post("screenshot", [target.rawValue, clipboard ? "clipboard" : "file"])
    }
    /// Physical modifier keys currently down, as AppKit last reported.
    private var shiftDown = false
    private var controlDown = false
    private var optionDown = false
    /// Command is held back until a key decides whether it is an explicit
    /// mapping or the virtual Right Control key.
    private var commandKeys = Set<UInt16>()
    private var commandSide: UInt16?
    private var commandRightCtrlSent = false
    /// Option is held back so Option-arrow and Option-delete mappings do not
    /// leak an Alt modifier.
    private var optionKeys = Set<UInt16>()
    private var optionSide: UInt16?
    private var optionAltSent = false
    private var optionUsed = false
    /// Physical Control keys currently down: those not yet sent, and the
    /// Linux code each sent one became. A screenshot chord consumes them as
    /// the Mac's clipboard modifier before they become Super or Control.
    private var controlPending: [UInt16: UInt16] = [:]
    private var controlSent: [UInt16: UInt16] = [:]
    private var controlUsed = false
    /// Keys whose press we translated; their release is swallowed too.
    private var swallowed = Set<UInt16>()
    /// A held shortcut repeats on macOS auto-repeat events until its key or
    /// one of the modifiers pressed with it is released.
    private struct RepeatModifiers: OptionSet {
        let rawValue: UInt8
        static let shift = RepeatModifiers(rawValue: 1 << 0)
        static let control = RepeatModifiers(rawValue: 1 << 1)
        static let option = RepeatModifiers(rawValue: 1 << 2)
        static let command = RepeatModifiers(rawValue: 1 << 3)
    }
    private struct HeldRepeat {
        enum Kind {
            case chords([KeyChord])
            case raw(UInt16)
        }
        let kind: Kind
        let modifiers: RepeatModifiers
    }
    private var repeats: [UInt16: HeldRepeat] = [:]
    /// Switcher keys currently tapping in the open Alt switcher.
    private var switcherKeys = Set<UInt16>()
    private var switcherAltHeld = false

    init(scanout: Int, send: @escaping (UInt8, [Proto.Event]) -> Void) {
        self.scanout = scanout
        self.send = send
    }

    private func keyboard(_ events: [Proto.Event]) {
        for e in events where e.type == Evdev.key {
            if e.value == 0 { pressed.remove(e.code) } else { pressed.insert(e.code) }
        }
        send(Proto.keyboard, events + [Evdev.report])
    }

    /// Lets go of every key the guest thinks is down: the app is no longer
    /// in front, and their releases will go elsewhere.
    func releaseAll() {
        wheel = WheelSteps()
        if !pressed.isEmpty {
            keyboard(pressed.sorted().map { .init(type: Evdev.key, code: $0, value: 0) })
        }
        if !pointerButtons.isEmpty {
            pointer(pointerButtons.sorted().map { .init(type: Evdev.key, code: $0, value: 0) })
            pointerButtons.removeAll()
        }
        commandKeys.removeAll()
        commandSide = nil
        commandRightCtrlSent = false
        optionKeys.removeAll()
        optionSide = nil
        optionAltSent = false
        optionUsed = false
        controlPending.removeAll()
        controlSent.removeAll()
        controlUsed = false
        swallowed.removeAll()
        repeats.removeAll()
        switcherKeys.removeAll()
        switcherAltHeld = false
        trackModifiers(shift: false, control: false, option: false)
    }

    /// Physical modifier state, as the last flagsChanged event reported.
    func trackModifiers(shift: Bool, control: Bool, option: Bool) {
        if shiftDown, !shift { clearRepeats(.shift) }
        if controlDown, !control { clearRepeats(.control) }
        if optionDown, !option { clearRepeats(.option) }
        shiftDown = shift
        controlDown = control
        optionDown = option
    }

    private var currentModifiers: RepeatModifiers {
        var m: RepeatModifiers = []
        if shiftDown { m.insert(.shift) }
        if controlDown || !controlPending.isEmpty || !controlSent.isEmpty { m.insert(.control) }
        if optionDown || !optionKeys.isEmpty { m.insert(.option) }
        if !commandKeys.isEmpty { m.insert(.command) }
        return m
    }

    private func clearRepeats(_ modifier: RepeatModifiers) {
        repeats = repeats.filter { !$0.value.modifiers.contains(modifier) }
    }

    private func rememberRepeat(_ macCode: UInt16, chords: [KeyChord]) {
        repeats[macCode] = HeldRepeat(kind: .chords(chords), modifiers: currentModifiers)
    }

    private func rememberRepeat(_ macCode: UInt16, raw code: UInt16) {
        repeats[macCode] = HeldRepeat(kind: .raw(code), modifiers: currentModifiers)
    }

    /// Sends a key press and release while the physical modifiers stay held,
    /// so the guest does not add its own repeat and each macOS repeat can
    /// replay the shortcut.
    private func tapKey(_ code: UInt16) {
        key(code, down: true)
        key(code, down: false)
    }

    private func pointer(_ events: [Proto.Event]) { send(Proto.pointer(scanout), events + [Evdev.report]) }

    func key(_ e: NSEvent, down: Bool) {
        if e.isARepeat {
            keyByMac(e.keyCode, down: down, repeating: true)
            return
        }
        keyByMac(e.keyCode, down: down)
    }

    /// A key by its macOS code, with Mac-style Command shortcuts. A held
    /// shortcut replays on macOS auto-repeat events while its key and the
    /// modifiers it started with stay held; plain keys keep the guest's own
    /// repeat for text input.
    func keyByMac(_ macCode: UInt16, down: Bool, repeating: Bool = false) {
        if repeating {
            guard down, let held = repeats[macCode], held.modifiers == currentModifiers else { return }
            switch held.kind {
            case .chords(let chords): send(chords)
            case .raw(let code): tapKey(code)
            }
            return
        }
        if !down {
            repeats.removeValue(forKey: macCode)
            switcherKeys.remove(macCode)
            if swallowed.remove(macCode) != nil { return }
        } else {
            repeats.removeValue(forKey: macCode)
            swallowed.remove(macCode)
        }
        guard let code = Evdev.keys[macCode] else {
            if InputTranslator.log { NSLog("input: no Linux key for macOS key 0x%02x", macCode) }
            return
        }
        let state = shortcuts()
        if !commandKeys.isEmpty {
            if down,
               let action = CommandKeys.screenshotAction(
                    linux: code, shift: shiftDown, option: optionDown,
                    control: controlDown) {
                if controlDown { consumeControl() }
                swallowed.insert(macCode)
                Touch.shared.presence()
                screenshot(action.target, action.clipboard)
                return
            }
            if down, CommandKeys.switcherKey(code, option: optionDown, control: controlDown) {
                beginSwitcher()
                swallowed.insert(macCode)
                switcherKeys.insert(macCode)
                rememberRepeat(macCode, raw: code)
                tapKey(code)
                return
            }
            if down, switcherAltHeld, code == Evdev.esc {
                // Escape cancels Linux's switcher while Alt is still held.
                swallowed.insert(macCode)
                Touch.shared.presence()
                send([KeyChord(code: code)])
                for mac in switcherKeys { repeats.removeValue(forKey: mac) }
                switcherKeys.removeAll()
                return
            }
            if down, switcherAltHeld { endSwitcher() }
            if down,
               let chords = CommandKeys.commandChords(
                    linux: code, shift: shiftDown, option: optionDown,
                    control: controlDown, state: state) {
                if !optionKeys.isEmpty { optionUsed = true }
                swallowed.insert(macCode)
                Touch.shared.presence()
                if chords != [.metaTap] { rememberRepeat(macCode, chords: chords) }
                send(chords)
                return
            }
            if down {
                flushControl()
                flushOption()
                if !commandRightCtrlSent {
                    commandRightCtrlSent = true
                    keyboard([keyEvent(Evdev.rightCtrl, 1)])
                }
                swallowed.insert(macCode)
                rememberRepeat(macCode, raw: code)
                tapKey(code)
                return
            }
            key(code, down: false)
            return
        }
        if !optionKeys.isEmpty {
            if down {
                flushControl()
                if let chords = CommandKeys.optionChords(
                    linux: code, shift: shiftDown, control: controlDown,
                    terminal: state.terminal) {
                    optionUsed = true
                    swallowed.insert(macCode)
                    Touch.shared.presence()
                    rememberRepeat(macCode, chords: chords)
                    send(chords)
                    return
                }
                flushOption()
                swallowed.insert(macCode)
                rememberRepeat(macCode, raw: code)
                tapKey(code)
                return
            }
            key(code, down: false)
            return
        }
        if down {
            if controlDown, !optionDown,
               let chords = CommandKeys.controlChords(
                    linux: code, shift: shiftDown, terminal: state.terminal) {
                let wantsCtrl = chords.contains(where: \.ctrl)
                if wantsCtrl { useControlAsLeftControl() }
                flushControl()
                swallowed.insert(macCode)
                Touch.shared.presence()
                if wantsCtrl {
                    // Physical Control is already held as Left Control, so
                    // Tab taps cycle without releasing it.
                    rememberRepeat(macCode, raw: code)
                    tapKey(code)
                } else {
                    rememberRepeat(macCode, chords: chords)
                    send(chords)
                }
                return
            }
            flushControl()
            if currentModifiers != [] {
                swallowed.insert(macCode)
                rememberRepeat(macCode, raw: code)
                tapKey(code)
                return
            }
        }
        key(code, down: down)
    }

    private func keyEvent(_ code: UInt16, _ value: Int32) -> Proto.Event {
        .init(type: Evdev.key, code: code, value: value)
    }

    private func optionAltCode() -> UInt16? {
        guard let side = optionSide else { return nil }
        return Evdev.keys[side]
    }

    private func flushOption() {
        guard !optionKeys.isEmpty, !optionAltSent, let alt = optionAltCode() else { return }
        optionAltSent = true
        optionUsed = true
        keyboard([keyEvent(alt, 1)])
    }

    /// Sends pending physical Control keys as their guest modifier (Super
    /// outside terminals, Left Control inside) before a key needs them.
    private func flushControl() {
        guard !controlPending.isEmpty else { return }
        let pending = controlPending
        controlPending.removeAll()
        controlUsed = true
        for (key, target) in pending.sorted(by: { $0.key < $1.key }) {
            controlSent[key] = target
            keyboard([keyEvent(target, 1)])
        }
    }

    /// Keeps physical Control as Left Control for a Control chord such as
    /// Ctrl-Tab. If Control was already sent as Super, release Super and
    /// hold Left Control instead; later Tab taps reuse it until release.
    private func useControlAsLeftControl() {
        controlUsed = true
        for key in Array(controlPending.keys) { controlPending[key] = Evdev.leftCtrl }
        guard !controlSent.isEmpty else { return }
        let sent = Set(controlSent.values)
        if sent.count == 1, sent.contains(Evdev.leftCtrl) { return }
        let targets = sent.filter { $0 != Evdev.leftCtrl }.sorted()
        for target in targets { keyboard([keyEvent(target, 0)]) }
        for key in Array(controlSent.keys) { controlSent[key] = Evdev.leftCtrl }
        if !sent.contains(Evdev.leftCtrl), controlPending.isEmpty {
            keyboard([keyEvent(Evdev.leftCtrl, 1)])
        }
    }

    /// A screenshot chord uses physical Control as the Mac's clipboard
    /// modifier. Any Control already sent must not remain held for the
    /// screenshot key or turn its release into a Super tap.
    private func consumeControl() {
        guard !controlPending.isEmpty || !controlSent.isEmpty else { return }
        controlUsed = true
        if !controlSent.isEmpty {
            let targets = Set(controlSent.values).sorted()
            controlSent.removeAll()
            for target in targets { keyboard([keyEvent(target, 0)]) }
        }
    }

    private func beginSwitcher() {
        if commandRightCtrlSent {
            commandRightCtrlSent = false
            keyboard([keyEvent(Evdev.rightCtrl, 0)])
        }
        guard !switcherAltHeld else { return }
        switcherAltHeld = true
        keyboard([keyEvent(Evdev.leftAlt, 1)])
    }

    private func endSwitcher() {
        guard switcherAltHeld || !switcherKeys.isEmpty else { return }
        for mac in switcherKeys { repeats.removeValue(forKey: mac) }
        switcherKeys.removeAll()
        if switcherAltHeld {
            switcherAltHeld = false
            keyboard([keyEvent(Evdev.leftAlt, 0)])
        }
    }

    /// Sends one or more keys with exactly these modifiers, releasing and
    /// restoring any guest modifiers that are physically held right now.
    private func send(_ chords: [KeyChord]) {
        guard !chords.isEmpty else { return }
        let restoreRightCtrl = commandRightCtrlSent
        if restoreRightCtrl {
            commandRightCtrlSent = false
            keyboard([keyEvent(Evdev.rightCtrl, 0)])
        }
        let physicalAltHeld = optionAltSent
        let altCode = optionAltCode()
        let wantsAlt = chords.contains { $0.alt }
        if physicalAltHeld && !wantsAlt, let alt = altCode {
            optionAltSent = false
            keyboard([keyEvent(alt, 0)])
        }
        let physicalShiftHeld = shiftDown
        let wantsShift = chords.contains { $0.shift }
        if physicalShiftHeld && !wantsShift {
            keyboard([keyEvent(Evdev.leftShift, 0)])
        }
        let physicalMeta = controlDown
            ? controlSent.values.filter { $0 == Evdev.leftMeta || $0 == Evdev.rightMeta }
            : []
        let wantsMeta = chords.contains { $0.meta }
        if !physicalMeta.isEmpty && !wantsMeta {
            for code in physicalMeta { keyboard([keyEvent(code, 0)]) }
        }
        var events: [Proto.Event] = []
        for chord in chords {
            var mods: [UInt16] = []
            if chord.meta && physicalMeta.isEmpty { mods.append(Evdev.leftMeta) }
            if chord.ctrl { mods.append(Evdev.leftCtrl) }
            if chord.alt && !optionAltSent { mods.append(Evdev.leftAlt) }
            if chord.shift && !physicalShiftHeld { mods.append(Evdev.leftShift) }
            for mod in mods { events.append(keyEvent(mod, 1)) }
            if chord.code != 0 {
                events.append(keyEvent(chord.code, 1))
                events.append(keyEvent(chord.code, 0))
            }
            for mod in mods.reversed() { events.append(keyEvent(mod, 0)) }
        }
        keyboard(events)
        if physicalShiftHeld && !wantsShift {
            keyboard([keyEvent(Evdev.leftShift, 1)])
        }
        if physicalAltHeld && !wantsAlt, let alt = altCode {
            optionAltSent = true
            keyboard([keyEvent(alt, 1)])
        }
        if !physicalMeta.isEmpty && !wantsMeta {
            for code in physicalMeta { keyboard([keyEvent(code, 1)]) }
        }
        if restoreRightCtrl, !commandKeys.isEmpty {
            commandRightCtrlSent = true
            keyboard([keyEvent(Evdev.rightCtrl, 1)])
        }
    }

    /// A key by its Linux code; the guest repeats held keys itself.
    func key(_ code: UInt16, down: Bool) {
        // However the key came (the view, or the tap that has the system's
        // shortcuts), someone pressed it.
        if down { Touch.shared.presence() }
        keyboard([.init(type: Evdev.key, code: code, value: down ? 1 : 0)])
    }

    static let log = ProcessInfo.processInfo.environment["UNDERLAY_INPUT_LOG"] == "1"

    /// Told of every change of the modifiers, for the app's list of its
    /// keys (App.modifiers). Main thread.
    static var onModifiers: ((NSEvent.ModifierFlags) -> Void)?

    func flagsChanged(_ e: NSEvent) {
        InputTranslator.onModifiers?(e.modifierFlags)
        guard let code = Evdev.keys[e.keyCode], let flag = Evdev.modifierFlag[e.keyCode] else { return }
        let down: Bool
        if let side = Evdev.sideMask[e.keyCode] {
            down = e.modifierFlags.rawValue & side != 0
        } else {
            down = e.modifierFlags.contains(flag)
        }
        trackModifiers(shift: e.modifierFlags.contains(.shift),
                       control: e.modifierFlags.contains(.control),
                       option: e.modifierFlags.contains(.option))
        if e.keyCode == 0x39 {
            // Caps Lock reports its lock state; the guest wants a key press.
            keyboard([keyEvent(code, 1), Evdev.report, keyEvent(code, 0)])
            return
        }
        let state = shortcuts()
        switch flag {
        case .command:
            commandKey(e.keyCode, down: down)
            return
        case .option:
            optionKey(e.keyCode, down: down)
            return
        case .control:
            controlKey(e.keyCode, down: down, terminal: state.terminal)
            return
        case .shift:
            keyboard([keyEvent(code, down ? 1 : 0)])
            return
        default:
            break
        }
        keyboard([keyEvent(code, down ? 1 : 0)])
    }

    /// Command becomes Right Control unless a key has an explicit mapping.
    func commandKey(_ key: UInt16, down: Bool) {
        guard Evdev.keys[key] != nil else { return }
        if down {
            if commandKeys.isEmpty {
                commandSide = key
                commandRightCtrlSent = false
            }
            commandKeys.insert(key)
            return
        }
        guard commandKeys.remove(key) != nil else { return }
        guard commandSide == key else { return }
        if commandRightCtrlSent {
            commandRightCtrlSent = false
            keyboard([keyEvent(Evdev.rightCtrl, 0)])
        }
        if let next = commandKeys.first {
            commandSide = next
            commandRightCtrlSent = false
        } else {
            commandSide = nil
            commandRightCtrlSent = false
            endSwitcher()
            clearRepeats(.command)
        }
    }

    /// Option stays pending until a key decides between Alt and an explicit
    /// Option-arrow or Option-delete mapping.
    func optionKey(_ key: UInt16, down: Bool) {
        guard Evdev.keys[key] != nil else { return }
        if down {
            if optionKeys.isEmpty {
                optionSide = key
                optionAltSent = false
                optionUsed = false
            }
            optionKeys.insert(key)
            return
        }
        guard optionKeys.remove(key) != nil else { return }
        guard optionSide == key else { return }
        if optionAltSent, let alt = optionAltCode() {
            optionAltSent = false
            keyboard([keyEvent(alt, 0)])
        } else if !optionUsed, optionKeys.isEmpty, !switcherAltHeld, let alt = optionAltCode() {
            keyboard([keyEvent(alt, 1)])
            keyboard([keyEvent(alt, 0)])
        }
        if let next = optionKeys.first {
            optionSide = next
            optionAltSent = false
            optionUsed = true
        } else {
            optionSide = nil
            optionAltSent = false
            optionUsed = false
            clearRepeats(.option)
        }
    }

    /// Outside terminals physical Control plays Super's role; in terminals
    /// it stays Left Control so Control-C can still interrupt. It is held
    /// pending until a key needs it, so a screenshot chord can consume it as
    /// the Mac's clipboard modifier instead.
    func controlKey(_ key: UInt16, down: Bool, terminal: Bool) {
        if down {
            guard controlSent[key] == nil, controlPending[key] == nil else { return }
            let target: UInt16
            if terminal {
                target = Evdev.leftCtrl
            } else if key == 0x3E {
                target = Evdev.rightMeta
            } else {
                target = Evdev.leftMeta
            }
            if controlPending.isEmpty && controlSent.isEmpty { controlUsed = false }
            controlPending[key] = target
        } else if let target = controlSent.removeValue(forKey: key) {
            keyboard([keyEvent(target, 0)])
            if controlPending.isEmpty && controlSent.isEmpty {
                controlUsed = false
                clearRepeats(.control)
            }
        } else if let target = controlPending.removeValue(forKey: key) {
            if controlPending.isEmpty && controlSent.isEmpty {
                if !controlUsed {
                    keyboard([keyEvent(target, 1)])
                    keyboard([keyEvent(target, 0)])
                }
                controlUsed = false
                clearRepeats(.control)
            }
        }
    }

    /// A pointer interaction can use Command as Ctrl: Command-click opens a
    /// link in a new tab. Flush pending physical modifiers and send held
    /// Command as virtual Right Control before the pointer event reaches the
    /// guest, for every mouse button and trackpad touch.
    func pointerInteraction() {
        flushControl()
        flushOption()
        guard !commandKeys.isEmpty, !commandRightCtrlSent else { return }
        commandRightCtrlSent = true
        keyboard([keyEvent(Evdev.rightCtrl, 1)])
    }

    func handoff(at point: NSPoint, in rect: NSRect, layout: PointerLayout?, scanouts: some Collection<Int>) {
        // A single display always spans the desktop, even while the
        // compositor is still reporting a layout from before hotplug.
        guard scanouts.contains(scanout) else { return }
        if scanouts.count == 1 {
            move(to: point, in: rect, reassert: true)
        } else if let layout, layout.matches(scanouts) {
            move(to: point, in: rect, layout: layout, reassert: true)
        }
    }

    func move(to p: NSPoint, in rect: NSRect, layout: PointerLayout? = nil, reassert: Bool = false) {
        guard rect.width > 0, rect.height > 0 else { return }
        let fx = min(max((p.x - rect.minX) / rect.width, 0), 1)
        let fy = min(max(1 - (p.y - rect.minY) / rect.height, 0), 1)
        let point = layout?.fraction(scanout: scanout, x: fx, y: fy) ?? CGPoint(x: fx, y: fy)
        let x = Int32((point.x * CGFloat(Proto.absMax)).rounded())
        let y = Int32((point.y * CGFloat(Proto.absMax)).rounded())
        var events: [Proto.Event] = []
        // Linux drops unchanged ABS values even if relative input moved the
        // cursor. Force a change inside the same report so only (x, y) is applied.
        if reassert { events.append(.init(type: Evdev.abs, code: 0, value: x == 0 ? 1 : x - 1)) }
        events.append(.init(type: Evdev.abs, code: 0, value: x))
        events.append(.init(type: Evdev.abs, code: 1, value: y))
        pointer(events)
    }

    /// The absolute pointer has the three main buttons only (more would
    /// make the guest take it for a joystick).
    func button(_ e: NSEvent, down: Bool) {
        guard e.buttonNumber <= 2, let code = Evdev.button(e.buttonNumber) else { return }
        if down { pointerInteraction() }
        if down { pointerButtons.insert(code) } else if pointerButtons.remove(code) == nil { return }
        pointer([.init(type: Evdev.key, code: code, value: down ? 1 : 0)])
    }

    func scroll(_ e: NSEvent) {
        let events = wheel.events(e)
        if !events.isEmpty {
            pointerInteraction()
            pointer(events)
        }
    }
}
