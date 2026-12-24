// Mac-style Command shortcuts for Linux apps. Command is a virtual Right
// Control key, while physical Control is Super outside terminals and stays
// Control in terminals. The guest reports the focused app class so terminal
// chords and the terminal copy fix can be chosen per window.
import Foundation

/// What the input translator needs to know about the focused Linux app.
struct KeyShortcuts {
    var terminal: Bool
    var sigintProne: Bool
    var konsole: Bool
    var ghostty: Bool
    var rex: Bool
    var kwi: Bool
    var desktop: CommandKeys.Desktop

    init() {
        let current = CommandKeys.current()
        terminal = current.terminal
        sigintProne = current.sigintProne
        konsole = current.konsole
        ghostty = current.ghostty
        rex = current.rex
        kwi = current.kwi
        desktop = current.desktop
    }

    init(terminal: Bool, sigintProne: Bool = false, appClass: String = "",
         desktop: CommandKeys.Desktop = .unknown) {
        self.terminal = terminal
        self.sigintProne = sigintProne
        let s = CommandKeys.normalized(appClass)
        konsole = terminal && CommandKeys.classifyKonsole(s)
        ghostty = terminal && CommandKeys.classifyGhostty(s)
        rex = terminal && CommandKeys.classifyRex(s)
        kwi = terminal && CommandKeys.classifyKwi(s)
        self.desktop = desktop
    }
}

/// A Mac screenshot chord's capture mode.
enum ScreenshotTarget: String {
    case full, area, ui
}

/// A Command-Shift-3/4/5 chord: either native desktop keys or a request for
/// the guest's desktop screenshot tool (Plasma's Spectacle).
enum ScreenshotAction: Equatable {
    case keys([KeyChord])
    case guest(ScreenshotTarget, clipboard: Bool)
}

/// A key with the modifiers it should be emitted with.
struct KeyChord: Equatable {
    var code: UInt16
    var ctrl = false
    var alt = false
    var shift = false
    var meta = false

    /// Super alone, for Spotlight-style launchers. Code 0 emits no key.
    static let metaTap = KeyChord(code: 0, meta: true)
}

enum CommandKeys {
    enum Desktop: Equatable {
        case unknown, gnome, plasma
    }

    struct State {
        var desktop: Desktop = .unknown
        var terminal = false
        var sigintProne = false
        var konsole = false
        var ghostty = false
        var rex = false
        var kwi = false
    }

    private static let stateLock = NSLock()
    private static var state = State()

    /// Snapshot used on the main key path. The control socket updates focus
    /// state from its own thread without waiting for the main queue.
    static func current() -> State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return state
    }

    static func reset() {
        stateLock.lock()
        state = State()
        stateLock.unlock()
    }

    /// An app class from the guest's `active-app` bridge topic.
    static func active(_ raw: String) {
        let s = normalized(raw)
        let terminal = classifyTerminal(s)
        let sigint = terminal && classifySigint(s)
        let konsole = terminal && classifyKonsole(s)
        let ghostty = terminal && classifyGhostty(s)
        let rex = terminal && classifyRex(s)
        let kwi = terminal && classifyKwi(s)
        stateLock.lock()
        state = State(
            desktop: state.desktop,
            terminal: terminal,
            sigintProne: sigint,
            konsole: konsole,
            ghostty: ghostty,
            rex: rex,
            kwi: kwi)
        stateLock.unlock()
    }

    /// The desktop the guest session runs, from its `desktop` bridge topic.
    static func setDesktop(_ raw: String) {
        let desktop: Desktop
        switch normalized(raw) {
        case "gnome": desktop = .gnome
        case "plasma": desktop = .plasma
        default: desktop = .unknown
        }
        stateLock.lock()
        state.desktop = desktop
        stateLock.unlock()
    }

    static func normalized(_ appClass: String) -> String {
        let bytes = appClass.utf8
        if bytes.count <= 128,
           !bytes.isEmpty,
           bytes.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 45 || $0 == 95 }) {
            return appClass
        }
        return String(appClass.prefix(128))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    static let exactTerminals: Set<String> = [
        "org.kde.konsole", "konsole", "org.kde.kwi", "kwi",
        "org.gnome.console", "kgx",
        "org.gnome.ptyxis", "ptyxis",
        "org.gnome.terminal", "gnome-terminal", "gnome-terminal-server",
        "com.mitchellh.ghostty", "ghostty",
        "com.superlogical.rex", "rex", "rex-linux",
    ]

    private static let ghosttyBytes: [UInt8] = Array("ghostty".utf8)
    private static let konsoleBytes: [UInt8] = Array("konsole".utf8)
    private static let ptyxisBytes: [UInt8] = Array("ptyxis".utf8)

    private static func containsBytes(_ s: String, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        var at = 0
        for b in s.utf8 {
            if b == needle[at] {
                at += 1
                if at == needle.count { return true }
            } else {
                at = b == needle[0] ? 1 : 0
            }
        }
        return false
    }

    /// Terminals Underlay sets up, plus the Kwi, Ghostty and Rex terminals
    /// used on it, by their Wayland app IDs and X11 classes.
    static func classifyTerminal(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        if exactTerminals.contains(s) { return true }
        return s.hasPrefix("org.gnome.ptyxis.")
            || containsBytes(s, ghosttyBytes)
            || s.hasPrefix("rex-linux.")
    }

    static func isTerminal(_ appClass: String) -> Bool {
        classifyTerminal(normalized(appClass))
    }

    static func classifyGhostty(_ s: String) -> Bool {
        containsBytes(s, ghosttyBytes)
    }

    static func isGhostty(_ appClass: String) -> Bool {
        classifyGhostty(normalized(appClass))
    }

    static func classifyRex(_ s: String) -> Bool {
        s == "rex" || s == "rex-linux" || s == "com.superlogical.rex" || s.hasPrefix("rex-linux.")
    }

    static func isRex(_ appClass: String) -> Bool {
        classifyRex(normalized(appClass))
    }

    static func classifyKwi(_ s: String) -> Bool {
        s == "org.kde.kwi" || s == "kwi" || s.hasPrefix("org.kde.kwi.")
    }

    static func isKwi(_ appClass: String) -> Bool {
        classifyKwi(normalized(appClass))
    }

    static func classifySigint(_ s: String) -> Bool {
        containsBytes(s, konsoleBytes) || containsBytes(s, ptyxisBytes)
    }

    static func isSigintProne(_ appClass: String) -> Bool {
        classifySigint(normalized(appClass))
    }

    static func classifyKonsole(_ s: String) -> Bool {
        containsBytes(s, konsoleBytes)
    }

    /// Explicit Command chords. Everything not listed is emitted as Right
    /// Control plus the key, which is what Linux apps expect as Ctrl.
    static func commandChords(linux code: UInt16, shift: Bool, option: Bool,
                              control: Bool, state: KeyShortcuts) -> [KeyChord]? {
        guard !control else { return nil }
        if !option {
            if code == Evdev.space {
                return [.metaTap]
            }
            if !shift, (code == Evdev.keyH || code == Evdev.keyM) {
                // Linux has no hide-application action; both Mac hide and
                // minimize become the desktop's minimize-window shortcut.
                switch state.desktop {
                case .plasma: return [KeyChord(code: Evdev.pageDown, meta: true)]
                case .gnome, .unknown: return [KeyChord(code: Evdev.keyH, meta: true)]
                }
            }
            // Rex and Ghostty have their own Linux split, pane and session keys.
            if state.rex {
                switch code {
                case Evdev.keyD:
                    return [KeyChord(code: shift ? Evdev.keyE : Evdev.keyD, ctrl: true, shift: true)]
                case Evdev.leftBrace where shift:
                    return [KeyChord(code: Evdev.leftBrace, ctrl: true, shift: true)]
                case Evdev.rightBrace where shift:
                    return [KeyChord(code: Evdev.rightBrace, ctrl: true, shift: true)]
                case Evdev.enter where shift:
                    return [KeyChord(code: Evdev.keyZ, ctrl: true, shift: true)]
                case Evdev.keyK where !shift:
                    return [KeyChord(code: Evdev.keyK, ctrl: true, shift: true)]
                case Evdev.keyP where !shift:
                    return [KeyChord(code: Evdev.keyP, ctrl: true, shift: true)]
                case Evdev.keyEqual:
                    return [KeyChord(code: Evdev.keyEqual, ctrl: true)]
                default:
                    break
                }
            }
            if state.ghostty {
                switch code {
                case Evdev.keyD:
                    return [KeyChord(code: shift ? Evdev.keyE : Evdev.keyO, ctrl: true, shift: true)]
                case Evdev.keyK where !shift:
                    return [KeyChord(code: Evdev.keyL, ctrl: true)]
                case Evdev.keyEqual:
                    return [KeyChord(code: Evdev.keyEqual, ctrl: true)]
                default:
                    break
                }
            }
            if state.kwi, code == Evdev.keyK, !shift {
                return [KeyChord(code: Evdev.keyL, ctrl: true)]
            }
            if state.konsole, code == Evdev.keyK, !shift {
                return [KeyChord(code: Evdev.keyK, ctrl: true, shift: true)]
            }
            if shift {
                switch code {
                case Evdev.leftBrace: return [KeyChord(code: Evdev.pageUp, ctrl: true)]
                case Evdev.rightBrace: return [KeyChord(code: Evdev.pageDown, ctrl: true)]
                default: break
                }
            }
            switch code {
            case Evdev.leftArrow: return [KeyChord(code: Evdev.home, shift: shift)]
            case Evdev.rightArrow: return [KeyChord(code: Evdev.end, shift: shift)]
            case Evdev.upArrow: return [KeyChord(code: Evdev.home, ctrl: true, shift: shift)]
            case Evdev.downArrow: return [KeyChord(code: Evdev.end, ctrl: true, shift: shift)]
            case Evdev.backspace:
                return state.terminal
                    ? [KeyChord(code: Evdev.keyU, ctrl: true)]
                    : [KeyChord(code: Evdev.backspace, ctrl: true, shift: true)]
            case Evdev.deleteForward where state.terminal:
                return [KeyChord(code: Evdev.keyK, ctrl: true)]
            case Evdev.keyDot:
                return state.terminal
                    ? [KeyChord(code: Evdev.keyC, ctrl: true)]
                    : [KeyChord(code: Evdev.esc)]
            default: break
            }
            if state.terminal {
                switch code {
                case Evdev.keyC:
                    return state.sigintProne
                        ? [KeyChord(code: Evdev.insert, ctrl: true)]
                        : [KeyChord(code: code, ctrl: true, shift: true)]
                case Evdev.keyV, Evdev.keyF, Evdev.keyN, Evdev.keyQ, Evdev.keyT,
                     Evdev.keyW, Evdev.keyA, Evdev.keyS, Evdev.keyD, Evdev.keyL:
                    return [KeyChord(code: code, ctrl: true, shift: true)]
                case Evdev.leftBrace, Evdev.rightBrace:
                    return [KeyChord(code: code, ctrl: true, shift: true)]
                case Evdev.keyMinus:
                    return [KeyChord(code: code, ctrl: true)]
                case Evdev.keyEqual:
                    return [KeyChord(code: code, ctrl: true, shift: true)]
                case Evdev.keyK where !shift:
                    return [KeyChord(code: Evdev.keyL, ctrl: true)]
                default: break
                }
            }
        } else {
            if state.ghostty, code == Evdev.keyI {
                return [KeyChord(code: Evdev.keyI, ctrl: true, shift: true)]
            }
            if state.rex, [Evdev.leftArrow, Evdev.rightArrow, Evdev.upArrow, Evdev.downArrow].contains(code) {
                return [KeyChord(code: code, ctrl: true, shift: true)]
            }
        }
        return nil
    }

    /// Mac screenshot chords: Shift-Command-3/4/5 capture the screen, an
    /// area or open the screenshot UI; Control redirects the capture to the
    /// clipboard. GNOME's Print/Shift-Print keys already put every capture on
    /// the clipboard. Plasma needs Spectacle's command line for clipboard-only
    /// captures and for its UI without an immediate shot.
    static func screenshotAction(linux code: UInt16, shift: Bool, option: Bool,
                                 control: Bool, state: KeyShortcuts) -> ScreenshotAction? {
        guard shift, !option else { return nil }
        let target: ScreenshotTarget
        switch code {
        case Evdev.key3: target = .full
        case Evdev.key4: target = .area
        case Evdev.key5: target = .ui
        default: return nil
        }
        switch state.desktop {
        case .plasma:
            return .guest(target, clipboard: control)
        case .gnome, .unknown:
            switch target {
            case .full: return .keys([KeyChord(code: Evdev.printScreen, shift: true)])
            case .area, .ui: return .keys([KeyChord(code: Evdev.printScreen)])
            }
        }
    }

    /// Command-Tab and Command-` hold Alt on the guest until Command is
    /// released, so Linux's app switcher stays open while Tab cycles.
    static func switcherKey(_ code: UInt16, option: Bool, control: Bool) -> Bool {
        !option && !control && (code == Evdev.tab || code == Evdev.grave)
    }

    /// Option chords that replace Alt with the Linux editing action.
    static func optionChords(linux code: UInt16, shift: Bool, control: Bool,
                             terminal: Bool) -> [KeyChord]? {
        guard !control else { return nil }
        switch code {
        case Evdev.leftArrow:
            return [KeyChord(code: Evdev.leftArrow, ctrl: true, shift: shift)]
        case Evdev.rightArrow:
            return [KeyChord(code: Evdev.rightArrow, ctrl: true, shift: shift)]
        case Evdev.backspace:
            return terminal
                ? [KeyChord(code: Evdev.keyW, ctrl: true)]
                : [KeyChord(code: Evdev.backspace, ctrl: true)]
        case Evdev.deleteForward:
            return terminal
                ? [KeyChord(code: Evdev.esc), KeyChord(code: Evdev.keyD)]
                : [KeyChord(code: Evdev.deleteForward, ctrl: true)]
        default:
            return nil
        }
    }

    /// macOS Control-key editing shortcuts in GUI apps. In terminals the
    /// physical Control key stays real Control and the shell handles these.
    static func controlChords(linux code: UInt16, terminal: Bool) -> [KeyChord]? {
        guard !terminal else { return nil }
        switch code {
        case Evdev.keyA: return [KeyChord(code: Evdev.home)]
        case Evdev.keyE: return [KeyChord(code: Evdev.end)]
        case Evdev.keyB: return [KeyChord(code: Evdev.leftArrow)]
        case Evdev.keyF: return [KeyChord(code: Evdev.rightArrow)]
        case Evdev.keyN: return [KeyChord(code: Evdev.downArrow)]
        case Evdev.keyP: return [KeyChord(code: Evdev.upArrow)]
        case Evdev.keyK: return [KeyChord(code: Evdev.end, shift: true), KeyChord(code: Evdev.backspace)]
        case Evdev.keyD: return [KeyChord(code: Evdev.deleteForward)]
        default: return nil
        }
    }
}
