/// A color from mIRC formatting codes.
public enum IRCColor: Sendable, Equatable, Hashable {
    /// mIRC palette index 0...98.
    case palette(Int)
    /// 24-bit color from the `\x04` hex color code.
    case rgb(UInt8, UInt8, UInt8)
}

/// The style in effect for a run of formatted IRC text.
public struct IRCTextStyle: Sendable, Equatable, Hashable {
    public var bold = false
    public var italic = false
    public var underline = false
    public var strikethrough = false
    public var monospace = false
    public var reverse = false
    public var foreground: IRCColor?
    public var background: IRCColor?

    public init() {}

    public var isPlain: Bool { self == IRCTextStyle() }
}

public struct IRCStyledRun: Sendable, Equatable {
    public var text: String
    public var style: IRCTextStyle

    public init(text: String, style: IRCTextStyle = IRCTextStyle()) {
        self.text = text
        self.style = style
    }
}

/// mIRC formatting codes: bold, italic, underline, strikethrough, monospace, reverse, colors, reset.
public enum IRCFormatting {
    public static let bold: Unicode.Scalar = "\u{02}"
    public static let color: Unicode.Scalar = "\u{03}"
    public static let hexColor: Unicode.Scalar = "\u{04}"
    public static let reset: Unicode.Scalar = "\u{0F}"
    public static let monospace: Unicode.Scalar = "\u{11}"
    public static let reverse: Unicode.Scalar = "\u{16}"
    public static let italic: Unicode.Scalar = "\u{1D}"
    public static let strikethrough: Unicode.Scalar = "\u{1E}"
    public static let underline: Unicode.Scalar = "\u{1F}"

    static let codes: Set<Unicode.Scalar> = [bold, color, hexColor, reset, monospace, reverse, italic, strikethrough, underline]

    /// Splits text into styled runs. Formatting codes are consumed; all other characters are kept.
    public static func parse(_ text: String) -> [IRCStyledRun] {
        guard text.unicodeScalars.contains(where: { codes.contains($0) }) else {
            return text.isEmpty ? [] : [IRCStyledRun(text: text)]
        }
        var runs: [IRCStyledRun] = []
        var style = IRCTextStyle()
        var current = String.UnicodeScalarView()
        let scalars = Array(text.unicodeScalars)
        var i = 0

        func flush() {
            if !current.isEmpty {
                runs.append(IRCStyledRun(text: String(current), style: style))
                current = String.UnicodeScalarView()
            }
        }
        func isDigit(_ k: Int) -> Bool { k < scalars.count && scalars[k].value >= 0x30 && scalars[k].value <= 0x39 }
        func isHex(_ k: Int) -> Bool { k < scalars.count && scalars[k].properties.isASCIIHexDigit }
        func readDigits(_ k: inout Int) -> Int? {
            guard isDigit(k) else { return nil }
            var n = Int(scalars[k].value - 0x30)
            k += 1
            if isDigit(k) { n = n * 10 + Int(scalars[k].value - 0x30); k += 1 }
            return n
        }
        func readHex(_ k: inout Int) -> IRCColor? {
            guard (0..<6).allSatisfy({ isHex(k + $0) }) else { return nil }
            var bytes: [UInt8] = []
            for pair in 0..<3 {
                let hi = hexValue(scalars[k + pair * 2]), lo = hexValue(scalars[k + pair * 2 + 1])
                bytes.append(hi << 4 | lo)
            }
            k += 6
            return .rgb(bytes[0], bytes[1], bytes[2])
        }
        func paletteColor(_ n: Int) -> IRCColor? { n == 99 ? nil : .palette(n) }

        while i < scalars.count {
            let s = scalars[i]
            switch s {
            case bold: flush(); style.bold.toggle(); i += 1
            case italic: flush(); style.italic.toggle(); i += 1
            case underline: flush(); style.underline.toggle(); i += 1
            case strikethrough: flush(); style.strikethrough.toggle(); i += 1
            case monospace: flush(); style.monospace.toggle(); i += 1
            case reverse: flush(); style.reverse.toggle(); i += 1
            case reset: flush(); style = IRCTextStyle(); i += 1
            case color:
                flush()
                var k = i + 1
                if let fg = readDigits(&k) {
                    style.foreground = paletteColor(fg)
                    if k < scalars.count, scalars[k] == ",", isDigit(k + 1) {
                        k += 1
                        if let bg = readDigits(&k) { style.background = paletteColor(bg) }
                    }
                } else {
                    style.foreground = nil
                    style.background = nil
                }
                i = k
            case hexColor:
                flush()
                var k = i + 1
                if let fg = readHex(&k) {
                    style.foreground = fg
                    if k < scalars.count, scalars[k] == ",", isHex(k + 1) {
                        var k2 = k + 1
                        if let bg = readHex(&k2) { style.background = bg; k = k2 }
                    }
                } else {
                    style.foreground = nil
                    style.background = nil
                }
                i = k
            default:
                current.append(s)
                i += 1
            }
        }
        flush()
        return runs
    }

    /// Removes all formatting codes and color parameters.
    public static func strip(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { codes.contains($0) }) else { return text }
        return parse(text).map(\.text).joined()
    }

    static func hexValue(_ s: Unicode.Scalar) -> UInt8 {
        let v = UInt8(s.value)
        switch v {
        case 0x30...0x39: return v - 0x30
        case 0x41...0x46: return v - 0x37
        default: return v - 0x57
        }
    }
}

/// CTCP payloads carried inside PRIVMSG and NOTICE (`\x01VERSION\x01`).
public struct CTCPMessage: Sendable, Equatable {
    public var command: String
    public var argument: String?

    public init(command: String, argument: String? = nil) {
        self.command = command.uppercased()
        self.argument = argument
    }

    /// Parses `text` when it starts with `\x01`; the closing `\x01` is optional.
    public init?(parsing text: String) {
        guard text.hasPrefix("\u{01}") else { return nil }
        var body = text.dropFirst()
        if body.hasSuffix("\u{01}") { body = body.dropLast() }
        guard !body.isEmpty else { return nil }
        if let space = body.firstIndex(of: " ") {
            self.init(command: String(body[..<space]), argument: String(body[body.index(after: space)...]))
        } else {
            self.init(command: String(body))
        }
    }

    public var encoded: String {
        if let argument { return "\u{01}\(command) \(argument)\u{01}" }
        return "\u{01}\(command)\u{01}"
    }
}

/// Splits outgoing text so each protocol line stays under the server's byte limit.
public enum MessageSplitter {
    /// Splits `text` into chunks of at most `maxBytes` UTF-8 bytes, preferring to break at spaces
    /// and never splitting a grapheme cluster.
    public static func split(_ text: String, maxBytes: Int) -> [String] {
        let limit = max(maxBytes, 4)
        guard text.utf8.count > limit else { return [text] }
        var chunks: [String] = []
        var current = ""
        var currentBytes = 0
        var lastSpace: String.Index?

        for ch in text {
            let size = ch.utf8.count
            if currentBytes + size > limit, !current.isEmpty {
                if let space = lastSpace, space > current.startIndex {
                    let head = String(current[..<space])
                    var tail = String(current[current.index(after: space)...])
                    chunks.append(head)
                    tail.append(ch)
                    current = tail
                } else {
                    chunks.append(current)
                    current = String(ch)
                }
                currentBytes = current.utf8.count
                lastSpace = current.lastIndex(of: " ")
                // A tail that is still too long (no spaces) is handled on the next iterations.
                while currentBytes > limit {
                    var head = ""
                    var bytes = 0
                    var rest = Substring(current)
                    while let c = rest.first, bytes + c.utf8.count <= limit || head.isEmpty {
                        head.append(c); bytes += c.utf8.count; rest = rest.dropFirst()
                    }
                    chunks.append(head)
                    current = String(rest)
                    currentBytes = current.utf8.count
                    lastSpace = current.lastIndex(of: " ")
                }
                continue
            }
            current.append(ch)
            currentBytes += size
            if ch == " " { lastSpace = current.index(before: current.endIndex) }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
