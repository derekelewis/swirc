/// Tells pastes from typing in terminals that do not mark pastes with bracketed paste mode.
///
/// `InputReader` delivers bytes that arrive in one quick burst as one chunk. A paste arrives
/// that way; typing does not, except for a few keys that a slow connection bunches together.
/// Nobody types two lines, or a long run of text, inside one burst, so a burst of text keys that
/// holds two or more lines of text, or at least `longRun` characters, is taken as a paste.
public enum PasteDetector {
    /// A burst with at least this many characters is a paste even on one line.
    public static let longRun = 200

    /// The text that `events`, all decoded from one burst, would type: characters (control
    /// characters such as formatting codes included), Enter as a line break and Tab. Nil when
    /// there are fewer than two events or any of them is not a text key, such as an arrow,
    /// Backspace, an Alt combination, a mouse report or a bracketed paste.
    public static func text(of events: [InputEvent]) -> String? {
        guard events.count >= 2 else { return nil }
        var scalars = String.UnicodeScalarView()
        for event in events {
            guard case .key(let press) = event else { return nil }
            switch (press.key, press.modifiers) {
            case (.character(let c), []), (.character(let c), .shift):
                scalars.append(contentsOf: c.unicodeScalars)
            case (.character(let c), .control):
                guard let control = controlScalar(c) else { return nil }
                scalars.append(control)
            case (.enter, []):
                scalars.append("\n")
            case (.tab, []):
                scalars.append("\t")
            default:
                return nil
            }
        }
        return String(scalars)
    }

    /// Whether `text` from one burst (see `text(of:)`) was pasted rather than typed.
    public static func isPaste(_ text: String) -> Bool {
        var lines = 0
        for line in text.split(separator: "\n") where !line.isEmpty {
            lines += 1
            if lines >= 2 { return true }
        }
        return text.count >= longRun
    }

    /// The control character `KeyDecoder` reads as Ctrl plus `c`.
    static func controlScalar(_ c: Character) -> Unicode.Scalar? {
        guard let value = c.asciiValue else { return nil }
        switch value {
        case UInt8(ascii: " "): return Unicode.Scalar(UInt8(0))
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return Unicode.Scalar(value - 0x60)
        case UInt8(ascii: "\\")...UInt8(ascii: "_"): return Unicode.Scalar(value - 0x40)
        default: return nil
        }
    }
}
