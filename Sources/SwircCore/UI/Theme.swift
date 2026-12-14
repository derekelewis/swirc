import IRCProtocol
import TerminalUI

/// A character with its style and display width, ready to be placed in the grid.
struct StyledChar {
    var character: Character
    var style: Style
    var width: Int

    init(_ character: Character, _ style: Style) {
        self.character = character
        self.style = style
        self.width = CharWidth.of(character)
    }
}

extension Array where Element == StyledChar {
    mutating func append(_ text: String, _ style: Style) {
        for ch in text { append(StyledChar(ch, style)) }
    }

    var displayWidth: Int { reduce(0) { $0 + $1.width } }
}

/// Colors and styles. Uses the terminal's own default colors for text so it works on light
/// and dark backgrounds, with a blue status bar in the irssi tradition.
enum Theme {
    static let bar = Style(foreground: .ansi(15), background: .ansi(4))
    static let barDim = Style(foreground: .ansi(7), background: .palette(237))
    static let barBracket = Style(foreground: .ansi(14), background: .ansi(4))
    static let timestamp = Style(foreground: .ansi(8))
    static let dim = Style(foreground: .ansi(8))
    static let separator = Style(foreground: .ansi(8))
    static let ownNick = Style(attributes: [.bold])
    static let highlightNick = Style(foreground: .ansi(0), background: .ansi(11), attributes: [.bold])
    static let joinMarker = Style(foreground: .ansi(2), attributes: [.bold])
    static let partMarker = Style(foreground: .ansi(1), attributes: [.bold])
    static let infoMarker = Style(foreground: .ansi(6), attributes: [.bold])
    static let errorMarker = Style(foreground: .ansi(9), attributes: [.bold])
    static let notifyMarker = Style(foreground: .ansi(13), attributes: [.bold])
    static let noticeNick = Style(foreground: .ansi(5))
    static let activityEvents = Style(foreground: .ansi(7), background: .ansi(4))
    static let activityMessages = Style(foreground: .ansi(15), background: .ansi(4), attributes: [.bold])
    static let activityHighlight = Style(foreground: .ansi(13), background: .ansi(4), attributes: [.bold])
    static let listHeader = Style(attributes: [.reverse, .bold])
    static let listSelected = Style(attributes: [.reverse])
    static let prompt = Style(foreground: .ansi(6))
    static let awayNick = Style(foreground: .ansi(8))
    static let opPrefix = Style(foreground: .ansi(10), attributes: [.bold])
    static let voicePrefix = Style(foreground: .ansi(11))

    /// Readable 256-color hues for nicks.
    static let nickColors: [UInt8] = [
        33, 37, 39, 43, 64, 70, 72, 74, 98, 104, 106, 110, 128, 134, 136, 140,
        160, 166, 168, 172, 176, 178, 31, 61, 67, 97, 103, 133, 139, 163, 169, 173,
    ]

    static func nickStyle(_ nick: String, casemapping: Casemapping = .rfc1459) -> Style {
        var hash: UInt32 = 5381
        for b in casemapping.fold(nick).utf8 { hash = (hash &* 33) &+ UInt32(b) }
        return Style(foreground: .palette(nickColors[Int(hash % UInt32(nickColors.count))]))
    }

    static func prefixStyle(_ symbol: Character) -> Style {
        switch symbol {
        case "~", "&", "@": return opPrefix
        case "%": return Style(foreground: .ansi(3))
        case "+": return voicePrefix
        default: return .plain
        }
    }

    // MARK: mIRC colors

    static let ircBasic: [UInt8] = [15, 0, 4, 2, 9, 1, 5, 3, 11, 10, 6, 14, 12, 13, 8, 7]
    static let ircExtended: [UInt8] = [
        52, 94, 100, 58, 22, 29, 23, 24, 17, 54, 53, 89,
        88, 130, 142, 64, 28, 35, 30, 25, 18, 91, 90, 125,
        124, 166, 184, 106, 34, 49, 37, 33, 19, 129, 127, 161,
        196, 208, 226, 154, 46, 86, 51, 75, 21, 171, 201, 198,
        203, 215, 227, 191, 83, 122, 87, 111, 63, 177, 207, 205,
        217, 223, 229, 193, 157, 158, 159, 153, 147, 183, 219, 212,
        16, 233, 235, 237, 239, 241, 244, 247, 250, 254, 231,
    ]

    static func terminalColor(_ color: IRCColor) -> TerminalColor {
        switch color {
        case .palette(let n) where n < 16: return .ansi(ircBasic[n])
        case .palette(let n) where n < 99: return .palette(ircExtended[n - 16])
        case .palette: return .default
        case .rgb(let r, let g, let b): return .rgb(r, g, b)
        }
    }

    static func style(_ irc: IRCTextStyle, base: Style) -> Style {
        var style = base
        if irc.bold { style.attributes.insert(.bold) }
        if irc.italic { style.attributes.insert(.italic) }
        if irc.underline { style.attributes.insert(.underline) }
        if irc.strikethrough { style.attributes.insert(.strikethrough) }
        if irc.reverse { style.attributes.insert(.reverse) }
        if let fg = irc.foreground { style.foreground = terminalColor(fg) }
        if let bg = irc.background { style.background = terminalColor(bg) }
        return style
    }

    /// Formatted IRC text as styled characters.
    static func styled(_ text: String, base: Style = .plain) -> [StyledChar] {
        var out: [StyledChar] = []
        for run in IRCFormatting.parse(text) {
            out.append(run.text, style(run.style, base: base))
        }
        return out
    }
}

/// Builds and wraps scrollback rows.
enum LineLayout {
    static func header(for line: Line, labeled: Bool, casemapping: Casemapping) -> [StyledChar] {
        var out: [StyledChar] = []
        if !line.timestamp.isEmpty {
            out.append(line.timestamp, Theme.timestamp)
            out.append(" ", .plain)
        }
        let nick = line.nick ?? ""
        let nickStyle: Style = line.highlight ? Theme.highlightNick : (line.own ? Theme.ownNick : Theme.nickStyle(nick, casemapping: casemapping))
        switch line.kind {
        case .message:
            out.append("<", Theme.dim)
            if let symbol = line.prefix.first { out.append(String(symbol), Theme.prefixStyle(symbol)) }
            out.append(nick, nickStyle)
            if labeled { out.append(":" + line.label, Theme.dim) }
            out.append("> ", Theme.dim)
        case .action:
            out.append(" * ", Theme.dim)
            out.append(nick, nickStyle)
            if labeled { out.append(":" + line.label, Theme.dim) }
            out.append(" ", .plain)
        case .notice:
            out.append("-", Theme.noticeNick)
            out.append(nick, line.highlight ? Theme.highlightNick : Theme.noticeNick.adding(.bold))
            if labeled { out.append(":" + line.label, Theme.dim) }
            out.append("- ", Theme.noticeNick)
        default:
            let marker: Style
            switch line.kind {
            case .join: marker = Theme.joinMarker
            case .part, .quit, .kick: marker = Theme.partMarker
            case .error: marker = Theme.errorMarker
            case .notify, .highlightCopy: marker = Theme.notifyMarker
            default: marker = Theme.infoMarker
            }
            out.append("-!- ", marker)
            if labeled { out.append(line.label + " ", Theme.dim) }
        }
        return out
    }

    static func rows(for line: Line, width: Int, labeled: Bool, casemapping: Casemapping) -> [[StyledChar]] {
        if line.cachedWidth == width, line.cachedLabeled == labeled { return line.cachedRows }
        let prefix = header(for: line, labeled: labeled, casemapping: casemapping)
        var base = Style.plain
        if line.kind == .error { base = Style(foreground: .ansi(9)) }
        let body = Theme.styled(line.text, base: base)
        let rows = wrap(prefix: prefix, body: body, width: width)
        line.cachedWidth = width
        line.cachedLabeled = labeled
        line.cachedRows = rows
        return rows
    }

    /// Word-wraps `prefix + body` to `width`, indenting continuation rows under the body.
    static func wrap(prefix: [StyledChar], body: [StyledChar], width: Int) -> [[StyledChar]] {
        guard width > 1 else { return [] }
        let prefixWidth = prefix.displayWidth
        let indent = prefixWidth <= width / 2 ? prefixWidth : min(2, width / 4)
        let indentCells = Array(repeating: StyledChar(" ", .plain), count: indent)

        var rows: [[StyledChar]] = []
        var current: [StyledChar] = []
        var currentWidth = 0
        var contentStart = 0
        var breakAt: Int?

        func startNewRow(carrying tail: [StyledChar]) {
            current = indentCells + tail
            currentWidth = current.displayWidth
            contentStart = indentCells.count
            breakAt = nil
            if let lastSpace = current.lastIndex(where: { $0.character == " " }), lastSpace > contentStart {
                breakAt = lastSpace
            }
        }

        // The prefix is placed first and never broken at spaces.
        for c in prefix {
            if currentWidth + c.width > width {
                rows.append(current)
                startNewRow(carrying: [])
            }
            current.append(c)
            currentWidth += c.width
        }
        contentStart = current.count

        for c in body {
            if c.character == "\n" { // multi-line text (rare): start a new row
                rows.append(current)
                startNewRow(carrying: [])
                continue
            }
            if currentWidth + c.width > width {
                if c.character == " " {
                    // Break exactly here; the space is not carried to the next row.
                    rows.append(current)
                    startNewRow(carrying: [])
                    continue
                }
                if let b = breakAt, b > contentStart {
                    let tail = Array(current[(b + 1)...])
                    rows.append(Array(current[..<b]))
                    startNewRow(carrying: tail)
                } else {
                    rows.append(current)
                    startNewRow(carrying: [])
                }
                if currentWidth + c.width > width {
                    // The carried tail fills the row: hard break.
                    rows.append(current)
                    startNewRow(carrying: [])
                }
            }
            if c.character == " " { breakAt = current.count }
            current.append(c)
            currentWidth += c.width
        }
        rows.append(current)
        return rows
    }
}
