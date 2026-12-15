import Foundation

/// The source (prefix) of an IRC message: `nick!user@host` or a server name.
public struct IRCSource: Sendable, Equatable, Hashable, CustomStringConvertible {
    public var nick: String
    public var user: String?
    public var host: String?

    public init(nick: String, user: String? = nil, host: String? = nil) {
        self.nick = nick
        self.user = user
        self.host = host
    }

    public init(parsing raw: some StringProtocol) {
        let raw = String(raw)
        var nickPart = Substring(raw)
        var userPart: Substring?
        var hostPart: Substring?
        if let at = raw.firstIndex(of: "@") {
            hostPart = raw[raw.index(after: at)...]
            nickPart = raw[..<at]
        }
        if let bang = nickPart.firstIndex(of: "!") {
            userPart = nickPart[nickPart.index(after: bang)...]
            nickPart = nickPart[..<bang]
        }
        self.nick = String(nickPart)
        self.user = userPart.map(String.init)
        self.host = hostPart.map(String.init)
    }

    /// True for sources that look like a server name rather than a user.
    public var isServer: Bool { user == nil && host == nil && nick.contains(".") }

    /// `user@host` when both are known.
    public var userHost: String? {
        guard let user, let host else { return host ?? user }
        return "\(user)@\(host)"
    }

    public var description: String {
        var s = nick
        if let user { s += "!" + user }
        if let host { s += "@" + host }
        return s
    }
}

/// One IRC protocol line: IRCv3 tags, optional source, command and parameters.
public struct IRCMessage: Sendable, Equatable {
    public var tags: [String: String]
    public var source: IRCSource?
    /// Upper-cased command name or three-digit numeric.
    public var command: String
    public var params: [String]

    public init(tags: [String: String] = [:], source: IRCSource? = nil, command: String, params: [String] = []) {
        self.tags = tags
        self.source = source
        self.command = command.uppercased()
        self.params = params
    }

    public init(_ command: String, _ params: String...) {
        self.init(command: command, params: params)
    }

    /// The parameter at `index`, or nil.
    public func param(_ index: Int) -> String? {
        index < params.count ? params[index] : nil
    }

    /// True if the command is a three-digit numeric reply.
    public var isNumeric: Bool {
        command.utf8.count == 3 && command.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    // MARK: Parsing

    /// Parses one line (without or with the trailing CR LF). Returns nil for empty or malformed lines.
    public init?(parsing line: String) {
        let utf8 = line.utf8
        var i = utf8.startIndex
        var end = utf8.endIndex
        // Trim trailing CR/LF.
        while end > i {
            let before = utf8.index(before: end)
            let b = utf8[before]
            if b == 0x0A || b == 0x0D { end = before } else { break }
        }

        func skipSpaces() {
            while i < end, utf8[i] == 0x20 { i = utf8.index(after: i) }
        }
        func token() -> Substring {
            let start = i
            while i < end, utf8[i] != 0x20 { i = utf8.index(after: i) }
            return line[start..<i]
        }

        var tags: [String: String] = [:]
        skipSpaces()
        if i < end, utf8[i] == UInt8(ascii: "@") {
            i = utf8.index(after: i)
            let rawTags = token()
            for item in rawTags.split(separator: ";", omittingEmptySubsequences: true) {
                if let eq = item.firstIndex(of: "=") {
                    let key = String(item[..<eq])
                    let value = IRCMessage.unescapeTagValue(item[item.index(after: eq)...])
                    if !key.isEmpty { tags[key] = value }
                } else {
                    tags[String(item)] = ""
                }
            }
            skipSpaces()
        }

        var source: IRCSource?
        if i < end, utf8[i] == UInt8(ascii: ":") {
            i = utf8.index(after: i)
            let raw = token()
            if !raw.isEmpty { source = IRCSource(parsing: raw) }
            skipSpaces()
        }

        let command = token()
        guard !command.isEmpty else { return nil }

        var params: [String] = []
        while true {
            skipSpaces()
            guard i < end else { break }
            if utf8[i] == UInt8(ascii: ":") {
                params.append(String(line[utf8.index(after: i)..<end]))
                break
            }
            params.append(String(token()))
        }

        self.init(tags: tags, source: source, command: String(command), params: params)
    }

    // MARK: Serializing

    /// The wire form without the trailing CR LF. CR, LF and NUL are removed so text can never
    /// smuggle a second command onto the line.
    public var serialized: String {
        var out = ""
        let tagText = tags.keys.sorted().compactMap { rawKey -> String? in
            // A key can't hold the characters that end a tag, the tag section or the line.
            let key = String(String.UnicodeScalarView(rawKey.unicodeScalars.filter { !" ;=\r\n\0".unicodeScalars.contains($0) }))
            guard !key.isEmpty else { return nil }
            let value = tags[rawKey]!
            return value.isEmpty ? key : "\(key)=\(IRCMessage.escapeTagValue(value))"
        }.joined(separator: ";")
        if !tagText.isEmpty { out += "@" + tagText + " " }
        if let source { out += ":" + Self.clean(source.description) + " " }
        out += Self.clean(command)
        for (index, rawParam) in params.enumerated() {
            let param = Self.clean(rawParam)
            let isLast = index == params.count - 1
            if isLast && (param.isEmpty || param.contains(" ") || param.hasPrefix(":")) {
                out += " :" + param
            } else {
                out += " " + param
            }
        }
        return out
    }

    static func clean(_ s: String) -> String {
        guard s.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x00 }) else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 != "\n" && $0 != "\r" && $0 != "\0" }))
    }

    // MARK: Tag escaping

    public static func escapeTagValue(_ value: String) -> String {
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case ";": out += "\\:"
            case " ": out += "\\s"
            case "\\": out += "\\\\"
            case "\r": out += "\\r"
            case "\n": out += "\\n"
            case "\0": continue // no escape exists for NUL, and it may not appear on the wire
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    public static func unescapeTagValue(_ raw: some StringProtocol) -> String {
        var out = String.UnicodeScalarView()
        var iterator = raw.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            guard scalar == "\\" else { out.append(scalar); continue }
            guard let next = iterator.next() else { break } // a trailing lone backslash is dropped
            switch next {
            case ":": out.append(";")
            case "s": out.append(" ")
            case "\\": out.append("\\")
            case "r": out.append("\r")
            case "n": out.append("\n")
            default: out.append(next)
            }
        }
        return String(out)
    }

    // MARK: server-time

    /// The `time` tag (IRCv3 server-time) as a Date.
    public var serverTime: Date? {
        guard let value = tags["time"] else { return nil }
        return ServerTime.parse(value)
    }
}

/// Parses IRCv3 `server-time` values such as `2026-12-14T05:00:46.123Z`.
public enum ServerTime {
    public static func parse(_ value: String) -> Date? {
        let chars = Array(value.utf8)
        guard chars.count >= 20 else { return nil }
        func num(_ from: Int, _ len: Int) -> Int? {
            var n = 0
            for k in from..<(from + len) {
                let c = chars[k]
                guard c >= 0x30, c <= 0x39 else { return nil }
                n = n * 10 + Int(c - 0x30)
            }
            return n
        }
        guard let year = num(0, 4), chars[4] == UInt8(ascii: "-"),
              let month = num(5, 2), chars[7] == UInt8(ascii: "-"),
              let day = num(8, 2), chars[10] == UInt8(ascii: "T"),
              let hour = num(11, 2), chars[13] == UInt8(ascii: ":"),
              let minute = num(14, 2), chars[16] == UInt8(ascii: ":"),
              let second = num(17, 2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61
        else { return nil }

        var fraction = 0.0
        var i = 19
        if i < chars.count, chars[i] == UInt8(ascii: ".") {
            i += 1
            var scale = 0.1
            while i < chars.count, chars[i] >= 0x30, chars[i] <= 0x39 {
                fraction += Double(chars[i] - 0x30) * scale
                scale /= 10
                i += 1
            }
        }
        guard i < chars.count, chars[i] == UInt8(ascii: "Z") else { return nil }

        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = Double(days) * 86_400 + Double(hour * 3600 + minute * 60 + second) + fraction
        return Date(timeIntervalSince1970: seconds)
    }

    /// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
