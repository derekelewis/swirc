import Foundation

/// A key on the keyboard.
public enum Key: Hashable, Sendable {
    case character(Character)
    case enter, tab, backTab, backspace, delete, insert, escape
    case up, down, left, right, home, end, pageUp, pageDown
    case function(Int)
}

public struct Modifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = Modifiers(rawValue: 1)
    public static let alt = Modifiers(rawValue: 2)
    public static let control = Modifiers(rawValue: 4)
}

public struct KeyPress: Hashable, Sendable {
    public var key: Key
    public var modifiers: Modifiers

    public init(_ key: Key, _ modifiers: Modifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }

    public static func ctrl(_ c: Character) -> KeyPress { KeyPress(.character(c), .control) }
    public static func alt(_ c: Character) -> KeyPress { KeyPress(.character(c), .alt) }
}

public enum InputEvent: Equatable, Sendable {
    case key(KeyPress)
    case paste(String)
    case mouseWheel(up: Bool, row: Int, column: Int)
    case focus(Bool)
}

/// Decodes terminal input bytes into keys, pastes, mouse wheel and focus events.
///
/// Understands UTF-8 text, C0 control keys, Alt (ESC prefix), CSI and SS3 sequences with
/// xterm modifier parameters, bracketed paste, SGR mouse reports and focus reports.
public struct KeyDecoder: Sendable {
    private var pending: [UInt8] = []
    private var pasting = false
    private var pasteBytes: [UInt8] = []

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> [InputEvent] {
        pending.append(contentsOf: bytes)
        var events: [InputEvent] = []
        var i = 0

        while i < pending.count {
            if pasting {
                if let end = find([0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E], from: i) { // ESC [ 2 0 1 ~
                    pasteBytes.append(contentsOf: pending[i..<end])
                    events.append(.paste(Self.decodePaste(pasteBytes)))
                    pasteBytes.removeAll()
                    pasting = false
                    i = end + 6
                    continue
                }
                // Keep a possible partial end marker for the next chunk.
                let keep = min(5, pending.count - i)
                pasteBytes.append(contentsOf: pending[i..<(pending.count - keep)])
                i = pending.count - keep
                break
            }

            let b = pending[i]
            if b == 0x1B {
                guard i + 1 < pending.count else {
                    events.append(.key(KeyPress(.escape)))
                    i += 1
                    continue
                }
                let next = pending[i + 1]
                if next == UInt8(ascii: "[") {
                    guard let (event, length) = decodeCSI(at: i) else { break } // incomplete
                    if let event { events.append(event) }
                    i += length
                    continue
                }
                if next == UInt8(ascii: "O") {
                    guard i + 2 < pending.count else { break }
                    if let key = Self.ss3Key(pending[i + 2]) { events.append(.key(KeyPress(key))) }
                    i += 3
                    continue
                }
                if next == 0x1B {
                    events.append(.key(KeyPress(.escape)))
                    i += 1
                    continue
                }
                // Alt + key.
                guard let (event, length) = decodePlain(at: i + 1) else { break }
                if case .key(var press) = event {
                    press.modifiers.insert(.alt)
                    events.append(.key(press))
                } else {
                    events.append(event)
                }
                i += 1 + length
                continue
            }

            guard let (event, length) = decodePlain(at: i) else { break }
            events.append(event)
            i += length
        }

        pending.removeFirst(min(i, pending.count))
        return events
    }

    // MARK: Plain bytes

    /// Decodes a control byte or a UTF-8 run starting at `i`. Nil when the UTF-8 is incomplete.
    private func decodePlain(at i: Int) -> (InputEvent, Int)? {
        let b = pending[i]
        switch b {
        case 0x0D, 0x0A: return (.key(KeyPress(.enter)), 1)
        case 0x09: return (.key(KeyPress(.tab)), 1)
        case 0x7F, 0x08: return (.key(KeyPress(.backspace)), 1)
        case 0x00: return (.key(.ctrl(" ")), 1)
        case 0x01...0x1A: return (.key(.ctrl(Character(Unicode.Scalar(b + 0x60)))), 1)
        case 0x1C...0x1F: return (.key(.ctrl(Character(Unicode.Scalar(b + 0x40)))), 1)
        default: break
        }
        // One UTF-8 encoded character (a grapheme may span several; the editor merges them).
        let length: Int
        switch b {
        case 0x00..<0x80: length = 1
        case 0xC0..<0xE0: length = 2
        case 0xE0..<0xF0: length = 3
        case 0xF0..<0xF8: length = 4
        default: return (.key(KeyPress(.character("\u{FFFD}"))), 1)
        }
        guard i + length <= pending.count else { return nil }
        // Gather the whole run of printable text so grapheme clusters stay together.
        var end = i + length
        while end < pending.count {
            let c = pending[end]
            if c < 0x20 || c == 0x7F || c == 0x1B { break }
            let l: Int
            switch c {
            case 0x00..<0x80: l = 1
            case 0xC0..<0xE0: l = 2
            case 0xE0..<0xF0: l = 3
            case 0xF0..<0xF8: l = 4
            default: l = 1
            }
            if end + l > pending.count { break }
            end += l
        }
        let text = String(decoding: pending[i..<end], as: UTF8.self)
        guard let first = text.first else { return nil }
        if text.count == 1 { return (.key(KeyPress(.character(first))), end - i) }
        // Return only the first character; the rest is decoded on the next iterations.
        let firstLength = String(first).utf8.count
        return (.key(KeyPress(.character(first))), firstLength)
    }

    // MARK: CSI

    /// Decodes `ESC [ ...`. Returns nil when the sequence is incomplete; the event is nil for
    /// sequences that are recognised but ignored.
    private mutating func decodeCSI(at i: Int) -> (InputEvent?, Int)? {
        var j = i + 2
        // Parameter bytes 0x30-0x3F, intermediate 0x20-0x2F, final 0x40-0x7E.
        while j < pending.count, pending[j] >= 0x20, pending[j] <= 0x3F { j += 1 }
        guard j < pending.count else { return nil }
        let final = pending[j]
        guard final >= 0x40, final <= 0x7E else {
            return (nil, j - i + 1)
        }
        let paramText = String(decoding: pending[(i + 2)..<j], as: UTF8.self)
        let length = j - i + 1

        if paramText.hasPrefix("<") {
            // SGR mouse: ESC [ < b ; x ; y M|m
            let parts = paramText.dropFirst().split(separator: ";").compactMap { Int($0) }
            guard parts.count == 3, final == UInt8(ascii: "M") else { return (nil, length) }
            let button = parts[0] & ~(4 | 8 | 16)
            if button == 64 { return (.mouseWheel(up: true, row: parts[2] - 1, column: parts[1] - 1), length) }
            if button == 65 { return (.mouseWheel(up: false, row: parts[2] - 1, column: parts[1] - 1), length) }
            return (nil, length)
        }

        let params = paramText.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        let modifiers = Self.modifiers(params.count > 1 ? params[1] : 1)

        switch final {
        case UInt8(ascii: "A"): return (.key(KeyPress(.up, modifiers)), length)
        case UInt8(ascii: "B"): return (.key(KeyPress(.down, modifiers)), length)
        case UInt8(ascii: "C"): return (.key(KeyPress(.right, modifiers)), length)
        case UInt8(ascii: "D"): return (.key(KeyPress(.left, modifiers)), length)
        case UInt8(ascii: "H"): return (.key(KeyPress(.home, modifiers)), length)
        case UInt8(ascii: "F"): return (.key(KeyPress(.end, modifiers)), length)
        case UInt8(ascii: "Z"): return (.key(KeyPress(.backTab)), length)
        case UInt8(ascii: "P"): return (.key(KeyPress(.function(1), modifiers)), length)
        case UInt8(ascii: "Q"): return (.key(KeyPress(.function(2), modifiers)), length)
        case UInt8(ascii: "R"): return (.key(KeyPress(.function(3), modifiers)), length)
        case UInt8(ascii: "S"): return (.key(KeyPress(.function(4), modifiers)), length)
        case UInt8(ascii: "I"): return (.focus(true), length)
        case UInt8(ascii: "O"): return (.focus(false), length)
        case UInt8(ascii: "~"):
            let code = params.first ?? 0
            if code == 200 {
                pasting = true
                pasteBytes.removeAll()
                return (nil, length)
            }
            if code == 201 { return (nil, length) }
            let key: Key?
            switch code {
            case 1, 7: key = .home
            case 2: key = .insert
            case 3: key = .delete
            case 4, 8: key = .end
            case 5: key = .pageUp
            case 6: key = .pageDown
            case 11...15: key = .function(code - 10)
            case 17...21: key = .function(code - 11)
            case 23...24: key = .function(code - 12)
            default: key = nil
            }
            return (key.map { .key(KeyPress($0, modifiers)) }, length)
        default:
            return (nil, length)
        }
    }

    static func modifiers(_ value: Int) -> Modifiers {
        let bits = max(0, value - 1)
        var m: Modifiers = []
        if bits & 1 != 0 { m.insert(.shift) }
        if bits & 2 != 0 { m.insert(.alt) }
        if bits & 4 != 0 { m.insert(.control) }
        return m
    }

    static func ss3Key(_ byte: UInt8) -> Key? {
        switch byte {
        case UInt8(ascii: "A"): return .up
        case UInt8(ascii: "B"): return .down
        case UInt8(ascii: "C"): return .right
        case UInt8(ascii: "D"): return .left
        case UInt8(ascii: "H"): return .home
        case UInt8(ascii: "F"): return .end
        case UInt8(ascii: "P"): return .function(1)
        case UInt8(ascii: "Q"): return .function(2)
        case UInt8(ascii: "R"): return .function(3)
        case UInt8(ascii: "S"): return .function(4)
        case UInt8(ascii: "M"): return .enter
        default: return nil
        }
    }

    private func find(_ needle: [UInt8], from start: Int) -> Int? {
        guard pending.count >= needle.count else { return nil }
        var i = start
        while i + needle.count <= pending.count {
            if pending[i] == needle[0], Array(pending[i..<(i + needle.count)]) == needle { return i }
            i += 1
        }
        return nil
    }

    static func decodePaste(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }
}

// MARK: - Descriptions

extension Key: CustomStringConvertible {
    public var description: String {
        switch self {
        case .character(" "): return "Space"
        case .character(let c): return String(c)
        case .enter: return "Enter"
        case .tab: return "Tab"
        case .backTab: return "Shift-Tab"
        case .backspace: return "Backspace"
        case .delete: return "Delete"
        case .insert: return "Insert"
        case .escape: return "Esc"
        case .up: return "Up"
        case .down: return "Down"
        case .left: return "Left"
        case .right: return "Right"
        case .home: return "Home"
        case .end: return "End"
        case .pageUp: return "PgUp"
        case .pageDown: return "PgDn"
        case .function(let n): return "F\(n)"
        }
    }
}

extension KeyPress: CustomStringConvertible {
    /// Such as `Ctrl-Shift-PgUp`.
    public var description: String {
        var text = ""
        if modifiers.contains(.control) { text += "Ctrl-" }
        if modifiers.contains(.alt) { text += "Alt-" }
        if modifiers.contains(.shift) { text += "Shift-" }
        return text + key.description
    }
}

extension InputEvent: CustomStringConvertible {
    public var description: String {
        switch self {
        case .key(let press): return press.description
        case .paste(let text): return "paste of \(text.count) characters"
        case .mouseWheel(let up, let row, let column): return "wheel \(up ? "up" : "down") at row \(row + 1), column \(column + 1)"
        case .focus(let focused): return focused ? "focus in" : "focus out"
        }
    }
}

extension KeyDecoder {
    /// Raw input bytes as readable text: `\e` for ESC, `\xNN` for other control bytes.
    public static func describeBytes(_ bytes: [UInt8]) -> String {
        var text = ""
        for byte in bytes {
            switch byte {
            case 0x1B: text += "\\e"
            case UInt8(ascii: "\\"): text += "\\\\"
            case 0x20..<0x7F: text.append(Character(Unicode.Scalar(byte)))
            default: text += "\\x" + (byte < 0x10 ? "0" : "") + String(byte, radix: 16, uppercase: true)
            }
        }
        return text
    }
}
