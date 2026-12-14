/// A terminal color.
public enum TerminalColor: Hashable, Sendable {
    case `default`
    /// One of the 16 basic colors (0-7 normal, 8-15 bright).
    case ansi(UInt8)
    /// An index into the 256-color palette.
    case palette(UInt8)
    case rgb(UInt8, UInt8, UInt8)

    func sgr(background: Bool) -> String {
        switch self {
        case .default:
            return background ? "49" : "39"
        case .ansi(let n):
            let n = Int(n)
            if n < 8 { return String((background ? 40 : 30) + n) }
            return String((background ? 100 : 90) + (n - 8))
        case .palette(let n):
            return background ? "48;5;\(n)" : "38;5;\(n)"
        case .rgb(let r, let g, let b):
            return background ? "48;2;\(r);\(g);\(b)" : "38;2;\(r);\(g);\(b)"
        }
    }
}

/// Text attributes.
public struct TextAttributes: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let bold = TextAttributes(rawValue: 1 << 0)
    public static let dim = TextAttributes(rawValue: 1 << 1)
    public static let italic = TextAttributes(rawValue: 1 << 2)
    public static let underline = TextAttributes(rawValue: 1 << 3)
    public static let reverse = TextAttributes(rawValue: 1 << 4)
    public static let strikethrough = TextAttributes(rawValue: 1 << 5)
}

/// Colors and attributes for a cell.
public struct Style: Hashable, Sendable {
    public var foreground: TerminalColor
    public var background: TerminalColor
    public var attributes: TextAttributes

    public init(foreground: TerminalColor = .default, background: TerminalColor = .default, attributes: TextAttributes = []) {
        self.foreground = foreground
        self.background = background
        self.attributes = attributes
    }

    public static let plain = Style()

    public func with(foreground: TerminalColor) -> Style {
        var s = self; s.foreground = foreground; return s
    }

    public func with(background: TerminalColor) -> Style {
        var s = self; s.background = background; return s
    }

    public func adding(_ attributes: TextAttributes) -> Style {
        var s = self; s.attributes.formUnion(attributes); return s
    }

    /// The SGR escape sequence that sets exactly this style from any previous state.
    public var sgr: String {
        var codes = ["0"]
        if attributes.contains(.bold) { codes.append("1") }
        if attributes.contains(.dim) { codes.append("2") }
        if attributes.contains(.italic) { codes.append("3") }
        if attributes.contains(.underline) { codes.append("4") }
        if attributes.contains(.reverse) { codes.append("7") }
        if attributes.contains(.strikethrough) { codes.append("9") }
        if foreground != .default { codes.append(foreground.sgr(background: false)) }
        if background != .default { codes.append(background.sgr(background: true)) }
        return "\u{1B}[" + codes.joined(separator: ";") + "m"
    }
}
