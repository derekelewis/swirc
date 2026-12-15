/// How a server compares nicknames and channel names (ISUPPORT `CASEMAPPING`).
public enum Casemapping: String, Sendable, Equatable {
    case ascii
    case rfc1459
    case strictRFC1459 = "strict-rfc1459"
    /// Unicode-aware mappings such as `rfc7613` (PRECIS); approximated with full lowercasing.
    case unicode

    public init(token: String) {
        switch token.lowercased() {
        case "ascii": self = .ascii
        case "rfc1459": self = .rfc1459
        case "strict-rfc1459": self = .strictRFC1459
        case "rfc7613", "precis", "rfc8265", "utf8", "utf-8": self = .unicode
        default: self = .rfc1459
        }
    }

    /// Folds `name` to its canonical lowercase form for comparisons and dictionary keys.
    public func fold(_ name: String) -> String {
        if self == .unicode { return name.lowercased() }
        var needsWork = false
        for b in name.utf8 where (b >= 0x41 && b <= 0x5A) || (b >= 0x5B && b <= 0x5E) {
            needsWork = true
            break
        }
        guard needsWork else { return name }
        var out = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let v = scalar.value
            if v >= 0x41 && v <= 0x5A {
                out.append(Unicode.Scalar(v + 32)!)
                continue
            }
            switch self {
            case .rfc1459 where v >= 0x5B && v <= 0x5E:
                // [ \ ] ^  ->  { | } ~
                out.append(Unicode.Scalar(v + 32)!)
            case .strictRFC1459 where v >= 0x5B && v <= 0x5D:
                out.append(Unicode.Scalar(v + 32)!)
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    public func equal(_ a: String, _ b: String) -> Bool { fold(a) == fold(b) }
}

/// Server feature advertisement (RPL_ISUPPORT, numeric 005).
public struct ISupport: Sendable, Equatable {
    /// Raw tokens; a token without a value maps to the empty string.
    public private(set) var tokens: [String: String] = [:]

    public private(set) var casemapping: Casemapping = .rfc1459
    /// Channel membership modes in rank order, highest first, and their symbols.
    public private(set) var prefixModes: [Character] = ["o", "v"]
    public private(set) var prefixSymbols: [Character] = ["@", "+"]
    public private(set) var channelTypes: Set<Character> = ["#", "&"]
    public private(set) var listModes: Set<Character> = ["b", "e", "I"]
    public private(set) var paramModes: Set<Character> = ["k"]
    public private(set) var setParamModes: Set<Character> = ["l"]
    public private(set) var flagModes: Set<Character> = ["i", "m", "n", "p", "s", "t"]
    public private(set) var statusMessagePrefixes: Set<Character> = []
    public private(set) var listExtensions: Set<Character> = []

    public init() {}

    /// The network name (`NETWORK`), if advertised.
    public var network: String? { tokens["NETWORK"].flatMap { $0.isEmpty ? nil : $0 } }
    /// Maximum MONITOR targets; nil when MONITOR is unsupported, 0 when unlimited.
    public var monitorLimit: Int? {
        guard let value = tokens["MONITOR"] else { return nil }
        return max(0, Int(value) ?? 0)
    }
    /// Maximum nick length; nil when not advertised or not a positive number.
    public var nickLength: Int? { tokens["NICKLEN"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil } }
    public var supportsWHOX: Bool { tokens["WHOX"] != nil }

    /// Applies the middle parameters of one 005 line (`KEY=value`, `KEY`, `-KEY`).
    public mutating func apply(_ items: [String]) {
        for item in items {
            if item.hasPrefix("-") {
                let key = String(item.dropFirst()).uppercased()
                tokens.removeValue(forKey: key)
                resetDerived(key)
                continue
            }
            let key: String
            let value: String
            if let eq = item.firstIndex(of: "=") {
                key = String(item[..<eq]).uppercased()
                value = Self.unescape(String(item[item.index(after: eq)...]))
            } else {
                key = item.uppercased()
                value = ""
            }
            tokens[key] = value
            updateDerived(key, value)
        }
    }

    mutating func updateDerived(_ key: String, _ value: String) {
        switch key {
        case "CASEMAPPING":
            casemapping = Casemapping(token: value)
        case "PREFIX":
            // (qaohv)~&@%+
            guard value.hasPrefix("("), let close = value.firstIndex(of: ")") else {
                if value.isEmpty { prefixModes = []; prefixSymbols = [] }
                return
            }
            let modes = Array(value[value.index(after: value.startIndex)..<close])
            let symbols = Array(value[value.index(after: close)...])
            if modes.count == symbols.count {
                prefixModes = modes
                prefixSymbols = symbols
            }
        case "CHANTYPES":
            channelTypes = Set(value)
        case "CHANMODES":
            let groups = value.split(separator: ",", omittingEmptySubsequences: false).map { Set($0) }
            listModes = groups.count > 0 ? groups[0] : []
            paramModes = groups.count > 1 ? groups[1] : []
            setParamModes = groups.count > 2 ? groups[2] : []
            flagModes = groups.count > 3 ? groups[3] : []
        case "STATUSMSG":
            statusMessagePrefixes = Set(value)
        case "ELIST":
            listExtensions = Set(value.uppercased())
        default:
            break
        }
    }

    mutating func resetDerived(_ key: String) {
        let defaults = ISupport()
        switch key {
        case "CASEMAPPING": casemapping = defaults.casemapping
        case "PREFIX": prefixModes = defaults.prefixModes; prefixSymbols = defaults.prefixSymbols
        case "CHANTYPES": channelTypes = defaults.channelTypes
        case "CHANMODES":
            listModes = defaults.listModes; paramModes = defaults.paramModes
            setParamModes = defaults.setParamModes; flagModes = defaults.flagModes
        case "STATUSMSG": statusMessagePrefixes = []
        case "ELIST": listExtensions = []
        default: break
        }
    }

    /// Unescapes `\xHH` sequences used in ISUPPORT values.
    static func unescape(_ value: String) -> String {
        guard value.contains("\\x") else { return value }
        var bytes: [UInt8] = []
        let utf8 = Array(value.utf8)
        var i = 0
        while i < utf8.count {
            if utf8[i] == UInt8(ascii: "\\"), i + 3 < utf8.count, utf8[i + 1] == UInt8(ascii: "x"),
               let hi = hex(utf8[i + 2]), let lo = hex(utf8[i + 3]) {
                bytes.append(hi << 4 | lo)
                i += 4
            } else {
                bytes.append(utf8[i])
                i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func hex(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x37
        case 0x61...0x66: return c - 0x57
        default: return nil
        }
    }

    // MARK: Helpers

    public func isChannel(_ name: String) -> Bool {
        guard let first = name.first else { return false }
        return channelTypes.contains(first)
    }

    /// Strips STATUSMSG prefixes (`@#chan` -> `#chan`) and returns them.
    public func splitStatusTarget(_ target: String) -> (prefixes: String, target: String) {
        var prefixes = ""
        var rest = Substring(target)
        while let first = rest.first, statusMessagePrefixes.contains(first), rest.count > 1, !isChannel(String(rest)) {
            prefixes.append(first)
            rest = rest.dropFirst()
        }
        return (prefixes, String(rest))
    }

    /// Rank of a membership symbol: 0 is the highest (e.g. `~`), nil if unknown.
    public func rank(ofSymbol symbol: Character) -> Int? { prefixSymbols.firstIndex(of: symbol) }

    public func symbol(forMode mode: Character) -> Character? {
        guard let i = prefixModes.firstIndex(of: mode) else { return nil }
        return prefixSymbols[i]
    }

    public func isPrefixMode(_ mode: Character) -> Bool { prefixModes.contains(mode) }

    /// Whether a channel mode takes a parameter when set (`adding`) or unset.
    public func modeTakesParameter(_ mode: Character, adding: Bool) -> Bool {
        if prefixModes.contains(mode) || listModes.contains(mode) || paramModes.contains(mode) { return true }
        if setParamModes.contains(mode) { return adding }
        return false
    }

    /// Splits leading membership symbols from a NAMES entry (`@+nick!user@host`).
    public func splitPrefixes(_ entry: String) -> (symbols: String, rest: String) {
        var symbols = ""
        var rest = Substring(entry)
        while let first = rest.first, prefixSymbols.contains(first) {
            symbols.append(first)
            rest = rest.dropFirst()
        }
        return (symbols, String(rest))
    }

    /// Sorts membership symbols by rank, highest first.
    public func sortSymbols(_ symbols: String) -> String {
        String(symbols.sorted { (rank(ofSymbol: $0) ?? 99) < (rank(ofSymbol: $1) ?? 99) })
    }
}

/// Glob matching with `*` and `?`, used for ignore masks and window patterns.
public enum Glob {
    public static func match(_ pattern: String, _ text: String, caseInsensitive: Bool = true) -> Bool {
        let p = Array((caseInsensitive ? pattern.lowercased() : pattern).unicodeScalars)
        let t = Array((caseInsensitive ? text.lowercased() : text).unicodeScalars)
        var pi = 0, ti = 0
        var star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}
