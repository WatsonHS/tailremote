import UIKit

/// TailRemote modifier bitmask matching macos/Sources/TailRemote/Platform/PlatformInput.swift.
struct ModifierMask: OptionSet, Hashable {
    let rawValue: UInt8

    static let shift    = ModifierMask(rawValue: 1 << 0) // 1
    static let control  = ModifierMask(rawValue: 1 << 1) // 2
    static let alt      = ModifierMask(rawValue: 1 << 2) // 4 (Option)
    static let meta     = ModifierMask(rawValue: 1 << 3) // 8 (Command / Win)
    static let capsLock = ModifierMask(rawValue: 1 << 4) // 16

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    init(uiFlags: UIKeyModifierFlags) {
        var bits: UInt8 = 0
        if uiFlags.contains(.shift) { bits |= ModifierMask.shift.rawValue }
        if uiFlags.contains(.control) { bits |= ModifierMask.control.rawValue }
        if uiFlags.contains(.alternate) { bits |= ModifierMask.alt.rawValue }
        if uiFlags.contains(.command) { bits |= ModifierMask.meta.rawValue }
        if uiFlags.contains(.alphaShift) { bits |= ModifierMask.capsLock.rawValue }
        self.rawValue = bits
    }
}

/// Maps iOS hardware UIKeyboardHIDUsage and ASCII characters to W3C KeyboardEvent.code
/// strings expected by TailRemote hosts (macOS / Windows / Linux).
enum KeyCodeMapper {
    static func w3cCode(for usage: UIKeyboardHIDUsage) -> String? {
        switch usage {
        case .keyboardA: return "KeyA"
        case .keyboardB: return "KeyB"
        case .keyboardC: return "KeyC"
        case .keyboardD: return "KeyD"
        case .keyboardE: return "KeyE"
        case .keyboardF: return "KeyF"
        case .keyboardG: return "KeyG"
        case .keyboardH: return "KeyH"
        case .keyboardI: return "KeyI"
        case .keyboardJ: return "KeyJ"
        case .keyboardK: return "KeyK"
        case .keyboardL: return "KeyL"
        case .keyboardM: return "KeyM"
        case .keyboardN: return "KeyN"
        case .keyboardO: return "KeyO"
        case .keyboardP: return "KeyP"
        case .keyboardQ: return "KeyQ"
        case .keyboardR: return "KeyR"
        case .keyboardS: return "KeyS"
        case .keyboardT: return "KeyT"
        case .keyboardU: return "KeyU"
        case .keyboardV: return "KeyV"
        case .keyboardW: return "KeyW"
        case .keyboardX: return "KeyX"
        case .keyboardY: return "KeyY"
        case .keyboardZ: return "KeyZ"

        case .keyboard1: return "Digit1"
        case .keyboard2: return "Digit2"
        case .keyboard3: return "Digit3"
        case .keyboard4: return "Digit4"
        case .keyboard5: return "Digit5"
        case .keyboard6: return "Digit6"
        case .keyboard7: return "Digit7"
        case .keyboard8: return "Digit8"
        case .keyboard9: return "Digit9"
        case .keyboard0: return "Digit0"

        case .keyboardReturnOrEnter: return "Enter"
        case .keyboardEscape: return "Escape"
        case .keyboardDeleteOrBackspace: return "Backspace"
        case .keyboardTab: return "Tab"
        case .keyboardSpacebar: return "Space"
        case .keyboardHyphen: return "Minus"
        case .keyboardEqualSign: return "Equal"
        case .keyboardOpenBracket: return "BracketLeft"
        case .keyboardCloseBracket: return "BracketRight"
        case .keyboardBackslash: return "Backslash"
        case .keyboardSemicolon: return "Semicolon"
        case .keyboardQuote: return "Quote"
        case .keyboardGraveAccentAndTilde: return "Backquote"
        case .keyboardComma: return "Comma"
        case .keyboardPeriod: return "Period"
        case .keyboardSlash: return "Slash"
        case .keyboardCapsLock: return "CapsLock"

        case .keyboardF1: return "F1"
        case .keyboardF2: return "F2"
        case .keyboardF3: return "F3"
        case .keyboardF4: return "F4"
        case .keyboardF5: return "F5"
        case .keyboardF6: return "F6"
        case .keyboardF7: return "F7"
        case .keyboardF8: return "F8"
        case .keyboardF9: return "F9"
        case .keyboardF10: return "F10"
        case .keyboardF11: return "F11"
        case .keyboardF12: return "F12"

        case .keyboardInsert: return "Insert"
        case .keyboardHome: return "Home"
        case .keyboardPageUp: return "PageUp"
        case .keyboardDeleteForward: return "Delete"
        case .keyboardEnd: return "End"
        case .keyboardPageDown: return "PageDown"
        case .keyboardRightArrow: return "ArrowRight"
        case .keyboardLeftArrow: return "ArrowLeft"
        case .keyboardDownArrow: return "ArrowDown"
        case .keyboardUpArrow: return "ArrowUp"

        case .keyboardLeftControl: return "ControlLeft"
        case .keyboardLeftShift: return "ShiftLeft"
        case .keyboardLeftAlt: return "AltLeft"
        case .keyboardLeftGUI: return "MetaLeft"
        case .keyboardRightControl: return "ControlRight"
        case .keyboardRightShift: return "ShiftRight"
        case .keyboardRightAlt: return "AltRight"
        case .keyboardRightGUI: return "MetaRight"
        default: return nil
        }
    }

    /// Maps a single printable ASCII character (used when combining soft keyboard input with
    /// latched modifiers like ⌘+C / ⌘+V / Ctrl+C) to (W3C code, needsShift).
    static func w3cCode(forASCIICharacter ch: Character) -> (code: String, needsShift: Bool)? {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return nil
        }
        let v = scalar.value
        if v >= 97 && v <= 122 { // a-z
            let upper = Character(UnicodeScalar(v - 32)!)
            return ("Key\(upper)", false)
        }
        if v >= 65 && v <= 90 { // A-Z
            return ("Key\(ch)", true)
        }
        if v >= 48 && v <= 57 { // 0-9
            return ("Digit\(ch)", false)
        }
        switch ch {
        case " ": return ("Space", false)
        case "\n", "\r": return ("Enter", false)
        case "\t": return ("Tab", false)
        case "-": return ("Minus", false)
        case "_": return ("Minus", true)
        case "=": return ("Equal", false)
        case "+": return ("Equal", true)
        case "[": return ("BracketLeft", false)
        case "{": return ("BracketLeft", true)
        case "]": return ("BracketRight", false)
        case "}": return ("BracketRight", true)
        case "\\": return ("Backslash", false)
        case "|": return ("Backslash", true)
        case ";": return ("Semicolon", false)
        case ":": return ("Semicolon", true)
        case "'": return ("Quote", false)
        case "\"": return ("Quote", true)
        case "`": return ("Backquote", false)
        case "~": return ("Backquote", true)
        case ",": return ("Comma", false)
        case "<": return ("Comma", true)
        case ".": return ("Period", false)
        case ">": return ("Period", true)
        case "/": return ("Slash", false)
        case "?": return ("Slash", true)
        case "!": return ("Digit1", true)
        case "@": return ("Digit2", true)
        case "#": return ("Digit3", true)
        case "$": return ("Digit4", true)
        case "%": return ("Digit5", true)
        case "^": return ("Digit6", true)
        case "&": return ("Digit7", true)
        case "*": return ("Digit8", true)
        case "(": return ("Digit9", true)
        case ")": return ("Digit0", true)
        default: return nil
        }
    }
}
