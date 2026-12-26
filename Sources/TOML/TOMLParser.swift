/// Parses TOML 1.0 documents.
///
/// Supports the whole value grammar (basic, literal and multi-line strings, all integer bases,
/// floats including `inf` and `nan`, booleans, date-times kept as text, arrays, inline tables),
/// dotted keys, `[table]` and `[[array of tables]]` headers, and the redefinition rules.
public enum TOML {
    public static func parse(_ text: String) throws(TOMLError) -> TOMLTable {
        var parser = Parser(bytes: Array(text.utf8))
        return try parser.parseDocument()
    }
}

// MARK: - Builder nodes

/// Mutable tree used while parsing; converted to `TOMLTable` at the end.
final class TableNode {
    enum Entry {
        case value(TOMLValue)
        case table(TableNode)
        case tableArray([TableNode])
    }

    var order: [String] = []
    var entries: [String: Entry] = [:]
    /// Defined by a `[header]`.
    var explicitlyDefined = false
    /// Created by a dotted key (`a.b = 1`).
    var definedByDottedKey = false
    /// Inline tables cannot be extended.
    var frozen = false

    func set(_ key: String, _ entry: Entry) {
        if entries.updateValue(entry, forKey: key) == nil { order.append(key) }
    }

    func toTable() -> TOMLTable {
        var table = TOMLTable()
        for key in order {
            switch entries[key]! {
            case .value(let value): table[key] = value
            case .table(let node): table[key] = .table(node.toTable())
            case .tableArray(let nodes): table[key] = .array(nodes.map { .table($0.toTable()) })
            }
        }
        return table
    }
}

// MARK: - Parser

struct Parser {
    let bytes: [UInt8]
    /// The `[header]` and `key = value` lines, in order, for `TOML.edit`.
    var statements: [Statement] = []
    var index = 0
    var line = 1
    var lineStart = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
        // Skip a UTF-8 byte order mark.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3; lineStart = 3 }
    }

    // MARK: Errors

    func error(_ message: String) -> TOMLError {
        TOMLError(line: line, column: index - lineStart + 1, message: message)
    }

    // MARK: Byte helpers

    var atEnd: Bool { index >= bytes.count }
    var current: UInt8? { index < bytes.count ? bytes[index] : nil }
    func peek(_ offset: Int = 0) -> UInt8? {
        let i = index + offset
        return i < bytes.count ? bytes[i] : nil
    }

    mutating func advance() {
        if bytes[index] == UInt8(ascii: "\n") {
            line += 1
            lineStart = index + 1
        }
        index += 1
    }

    func matches(_ literal: String) -> Bool {
        let lit = Array(literal.utf8)
        guard index + lit.count <= bytes.count else { return false }
        return Array(bytes[index..<index + lit.count]) == lit
    }

    mutating func skipWhitespace() {
        while let c = current, c == 0x20 || c == 0x09 { advance() }
    }

    mutating func skipComment() throws(TOMLError) {
        guard current == UInt8(ascii: "#") else { return }
        while let c = current, c != UInt8(ascii: "\n") {
            if c == UInt8(ascii: "\r"), peek(1) == UInt8(ascii: "\n") { break }
            if isDisallowedControl(c) { throw error("control character in comment") }
            advance()
        }
    }

    /// Skips whitespace, comments and newlines.
    mutating func skipTrivia() throws(TOMLError) {
        while true {
            skipWhitespace()
            try skipComment()
            if current == UInt8(ascii: "\n") {
                advance()
            } else if current == UInt8(ascii: "\r"), peek(1) == UInt8(ascii: "\n") {
                advance(); advance()
            } else {
                return
            }
        }
    }

    /// After a key/value pair or header: optional whitespace and comment, then newline or EOF.
    mutating func expectLineEnd() throws(TOMLError) {
        skipWhitespace()
        try skipComment()
        if atEnd { return }
        if current == UInt8(ascii: "\n") { advance(); return }
        if current == UInt8(ascii: "\r"), peek(1) == UInt8(ascii: "\n") { advance(); advance(); return }
        throw error("expected a newline after the value")
    }

    func isDisallowedControl(_ c: UInt8) -> Bool {
        (c < 0x20 && c != 0x09) || c == 0x7F
    }

    // MARK: Document

    mutating func parseDocument() throws(TOMLError) -> TOMLTable {
        let root = TableNode()
        root.explicitlyDefined = true
        var currentTable = root
        var currentPath: [String] = []
        var arrayCounts: [[String]: Int] = [:]

        while true {
            try skipTrivia()
            guard let c = current else { break }
            let lineStart = self.lineStart, start = index
            if c == UInt8(ascii: "[") {
                if peek(1) == UInt8(ascii: "[") {
                    advance(); advance()
                    skipWhitespace()
                    let key = try parseKey()
                    skipWhitespace()
                    guard matches("]]") else { throw error("expected ]] to close the array-of-tables header") }
                    advance(); advance()
                    currentTable = try openArrayTable(root: root, key: key)
                    currentPath = key + [String(arrayCounts[key, default: 0])]
                    arrayCounts[key, default: 0] += 1
                } else {
                    advance()
                    skipWhitespace()
                    let key = try parseKey()
                    skipWhitespace()
                    guard current == UInt8(ascii: "]") else { throw error("expected ] to close the table header") }
                    advance()
                    currentTable = try openTable(root: root, key: key)
                    currentPath = key
                }
                try expectLineEnd()
                statements.append(Statement(path: currentPath, key: nil, value: index..<index, lineStart: lineStart,
                                            start: start, end: index))
            } else {
                let (key, value) = try parseKeyValue(into: currentTable)
                try expectLineEnd()
                statements.append(Statement(path: currentPath + key, key: key, value: value, lineStart: lineStart,
                                            start: start, end: index))
            }
        }
        return root.toTable()
    }

    mutating func openTable(root: TableNode, key: [String]) throws(TOMLError) -> TableNode {
        var node = root
        for (i, part) in key.enumerated() {
            let isLast = i == key.count - 1
            switch node.entries[part] {
            case nil:
                let child = TableNode()
                node.set(part, .table(child))
                if isLast { child.explicitlyDefined = true }
                node = child
            case .table(let child):
                if child.frozen { throw error("cannot extend inline table '\(key.prefix(i + 1).joined(separator: "."))'") }
                if isLast {
                    if child.explicitlyDefined || child.definedByDottedKey {
                        throw error("table '\(key.joined(separator: "."))' is defined more than once")
                    }
                    child.explicitlyDefined = true
                }
                node = child
            case .tableArray(let array):
                if isLast { throw error("'\(key.joined(separator: "."))' is already an array of tables") }
                node = array[array.count - 1]
            case .value:
                throw error("'\(key.prefix(i + 1).joined(separator: "."))' is already a value, not a table")
            }
        }
        return node
    }

    mutating func openArrayTable(root: TableNode, key: [String]) throws(TOMLError) -> TableNode {
        var node = root
        for (i, part) in key.enumerated() {
            let isLast = i == key.count - 1
            if isLast {
                let child = TableNode()
                child.explicitlyDefined = true
                switch node.entries[part] {
                case nil:
                    node.set(part, .tableArray([child]))
                case .tableArray(var array):
                    array.append(child)
                    node.entries[part] = .tableArray(array)
                default:
                    throw error("'\(key.joined(separator: "."))' is already defined and is not an array of tables")
                }
                return child
            }
            switch node.entries[part] {
            case nil:
                let child = TableNode()
                node.set(part, .table(child))
                node = child
            case .table(let child):
                if child.frozen { throw error("cannot extend inline table '\(key.prefix(i + 1).joined(separator: "."))'") }
                node = child
            case .tableArray(let array):
                node = array[array.count - 1]
            case .value:
                throw error("'\(key.prefix(i + 1).joined(separator: "."))' is already a value, not a table")
            }
        }
        return node
    }

    // MARK: Keys

    mutating func parseKey() throws(TOMLError) -> [String] {
        var parts: [String] = []
        while true {
            skipWhitespace()
            parts.append(try parseSimpleKey())
            skipWhitespace()
            if current == UInt8(ascii: ".") {
                advance()
                continue
            }
            return parts
        }
    }

    mutating func parseSimpleKey() throws(TOMLError) -> String {
        guard let c = current else { throw error("expected a key") }
        if c == UInt8(ascii: "\"") {
            if matches("\"\"\"") { throw error("multi-line strings cannot be keys") }
            return try parseBasicString()
        }
        if c == UInt8(ascii: "'") {
            if matches("'''") { throw error("multi-line strings cannot be keys") }
            return try parseLiteralString()
        }
        let start = index
        while let c = current, isBareKeyChar(c) { advance() }
        if start == index { throw error("expected a key") }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    func isBareKeyChar(_ c: UInt8) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39)
            || c == UInt8(ascii: "_") || c == UInt8(ascii: "-")
    }

    // MARK: Key/value

    /// Returns the key as written and where its value is.
    @discardableResult
    mutating func parseKeyValue(into table: TableNode) throws(TOMLError) -> (key: [String], value: Range<Int>) {
        let key = try parseKey()
        skipWhitespace()
        guard current == UInt8(ascii: "=") else { throw error("expected = after the key '\(key.joined(separator: "."))'") }
        advance()
        skipWhitespace()
        let start = index
        let value = try parseValue()
        let end = index
        try assign(value, to: key, in: table)
        return (key, start..<end)
    }

    mutating func assign(_ value: TOMLValue, to key: [String], in table: TableNode) throws(TOMLError) {
        var node = table
        for (i, part) in key.dropLast().enumerated() {
            switch node.entries[part] {
            case nil:
                let child = TableNode()
                child.definedByDottedKey = true
                node.set(part, .table(child))
                node = child
            case .table(let child):
                if child.frozen { throw error("cannot extend inline table '\(key.prefix(i + 1).joined(separator: "."))'") }
                if child.explicitlyDefined && !child.definedByDottedKey {
                    throw error("cannot add to table '\(key.prefix(i + 1).joined(separator: "."))' with a dotted key after its header")
                }
                node = child
            case .tableArray:
                throw error("cannot add to array of tables '\(key.prefix(i + 1).joined(separator: "."))' with a dotted key")
            case .value:
                throw error("'\(key.prefix(i + 1).joined(separator: "."))' is already a value, not a table")
            }
        }
        let last = key[key.count - 1]
        if node.entries[last] != nil {
            throw error("key '\(key.joined(separator: "."))' is defined more than once")
        }
        if case .table(let inline) = value {
            // Inline tables are complete and frozen.
            let child = TableNode()
            child.frozen = true
            child.explicitlyDefined = true
            for (k, v) in inline.entries { child.set(k, .value(v)) }
            node.set(last, .table(child))
        } else {
            node.set(last, .value(value))
        }
    }

    // MARK: Values

    mutating func parseValue() throws(TOMLError) -> TOMLValue {
        guard let c = current else { throw error("expected a value") }
        switch c {
        case UInt8(ascii: "\""):
            if matches("\"\"\"") { return .string(try parseMultilineBasicString()) }
            return .string(try parseBasicString())
        case UInt8(ascii: "'"):
            if matches("'''") { return .string(try parseMultilineLiteralString()) }
            return .string(try parseLiteralString())
        case UInt8(ascii: "["):
            return try parseArray()
        case UInt8(ascii: "{"):
            return try parseInlineTable()
        case UInt8(ascii: "t"):
            if matches("true") { index += 4; return .boolean(true) }
            throw error("invalid value")
        case UInt8(ascii: "f"):
            if matches("false") { index += 5; return .boolean(false) }
            throw error("invalid value")
        default:
            return try parseNumberOrDate()
        }
    }

    mutating func parseArray() throws(TOMLError) -> TOMLValue {
        advance() // [
        var items: [TOMLValue] = []
        while true {
            try skipTrivia()
            if current == UInt8(ascii: "]") { advance(); return .array(items) }
            items.append(try parseValue())
            try skipTrivia()
            if current == UInt8(ascii: ",") { advance(); continue }
            if current == UInt8(ascii: "]") { advance(); return .array(items) }
            throw error("expected , or ] in array")
        }
    }

    mutating func parseInlineTable() throws(TOMLError) -> TOMLValue {
        advance() // {
        let node = TableNode()
        skipWhitespace()
        if current == UInt8(ascii: "}") { advance(); return .table(TOMLTable()) }
        while true {
            skipWhitespace()
            try parseKeyValue(into: node)
            skipWhitespace()
            if current == UInt8(ascii: ",") {
                advance()
                skipWhitespace()
                if current == UInt8(ascii: "}") { throw error("trailing comma is not allowed in an inline table") }
                continue
            }
            if current == UInt8(ascii: "}") { advance(); break }
            throw error("expected , or } in inline table")
        }
        return .table(node.toTable())
    }

    // MARK: Strings

    mutating func parseBasicString() throws(TOMLError) -> String {
        advance() // "
        var out: [UInt8] = []
        while true {
            guard let c = current else { throw error("unterminated string") }
            if c == UInt8(ascii: "\"") { advance(); break }
            if c == UInt8(ascii: "\n") { throw error("newline in a single-line string") }
            if c == UInt8(ascii: "\\") {
                try parseEscape(into: &out)
                continue
            }
            if isDisallowedControl(c) { throw error("control character in string") }
            out.append(c)
            advance()
        }
        return try decodeUTF8(out)
    }

    mutating func parseMultilineBasicString() throws(TOMLError) -> String {
        index += 3
        // A newline immediately after the opening delimiter is trimmed.
        if current == UInt8(ascii: "\n") { advance() } else if matches("\r\n") { advance(); advance() }
        var out: [UInt8] = []
        while true {
            guard let c = current else { throw error("unterminated multi-line string") }
            if matches("\"\"\"") {
                // Up to two extra quotes may sit right before the closing delimiter.
                var quotes = 3
                while peek(quotes) == UInt8(ascii: "\""), quotes < 5 { quotes += 1 }
                for _ in 0..<(quotes - 3) { out.append(UInt8(ascii: "\"")) }
                index += quotes
                break
            }
            if c == UInt8(ascii: "\\") {
                // Line-ending backslash: trim whitespace and newlines up to the next content.
                var j = index + 1
                while j < bytes.count, bytes[j] == 0x20 || bytes[j] == 0x09 { j += 1 }
                if j < bytes.count, bytes[j] == UInt8(ascii: "\n") || (bytes[j] == UInt8(ascii: "\r") && j + 1 < bytes.count && bytes[j + 1] == UInt8(ascii: "\n")) {
                    while index < j { advance() }
                    while let d = current, d == 0x20 || d == 0x09 || d == UInt8(ascii: "\n") || d == UInt8(ascii: "\r") { advance() }
                    continue
                }
                try parseEscape(into: &out)
                continue
            }
            if c == UInt8(ascii: "\r"), peek(1) == UInt8(ascii: "\n") {
                out.append(UInt8(ascii: "\n")); advance(); advance(); continue
            }
            if c != UInt8(ascii: "\n"), isDisallowedControl(c) { throw error("control character in string") }
            out.append(c)
            advance()
        }
        return try decodeUTF8(out)
    }

    mutating func parseLiteralString() throws(TOMLError) -> String {
        advance() // '
        let start = index
        while true {
            guard let c = current else { throw error("unterminated string") }
            if c == UInt8(ascii: "'") { break }
            if c == UInt8(ascii: "\n") { throw error("newline in a single-line string") }
            if isDisallowedControl(c) { throw error("control character in string") }
            advance()
        }
        let text = try decodeUTF8(Array(bytes[start..<index]))
        advance()
        return text
    }

    mutating func parseMultilineLiteralString() throws(TOMLError) -> String {
        index += 3
        if current == UInt8(ascii: "\n") { advance() } else if matches("\r\n") { advance(); advance() }
        var out: [UInt8] = []
        while true {
            guard let c = current else { throw error("unterminated multi-line string") }
            if matches("'''") {
                var quotes = 3
                while peek(quotes) == UInt8(ascii: "'"), quotes < 5 { quotes += 1 }
                for _ in 0..<(quotes - 3) { out.append(UInt8(ascii: "'")) }
                index += quotes
                break
            }
            if c == UInt8(ascii: "\r"), peek(1) == UInt8(ascii: "\n") {
                out.append(UInt8(ascii: "\n")); advance(); advance(); continue
            }
            if c != UInt8(ascii: "\n"), isDisallowedControl(c) { throw error("control character in string") }
            out.append(c)
            advance()
        }
        return try decodeUTF8(out)
    }

    mutating func parseEscape(into out: inout [UInt8]) throws(TOMLError) {
        advance() // backslash
        guard let c = current else { throw error("unterminated escape") }
        advance()
        switch c {
        case UInt8(ascii: "b"): out.append(0x08)
        case UInt8(ascii: "t"): out.append(0x09)
        case UInt8(ascii: "n"): out.append(0x0A)
        case UInt8(ascii: "f"): out.append(0x0C)
        case UInt8(ascii: "r"): out.append(0x0D)
        case UInt8(ascii: "e"): out.append(0x1B)
        case UInt8(ascii: "\""): out.append(0x22)
        case UInt8(ascii: "\\"): out.append(0x5C)
        case UInt8(ascii: "u"): try appendUnicodeEscape(digits: 4, into: &out)
        case UInt8(ascii: "U"): try appendUnicodeEscape(digits: 8, into: &out)
        default: throw error("invalid escape sequence \\\(Character(Unicode.Scalar(c)))")
        }
    }

    mutating func appendUnicodeEscape(digits: Int, into out: inout [UInt8]) throws(TOMLError) {
        var value: UInt32 = 0
        for _ in 0..<digits {
            guard let c = current, let d = hexValue(c) else { throw error("invalid unicode escape") }
            value = value * 16 + UInt32(d)
            advance()
        }
        guard let scalar = Unicode.Scalar(value) else { throw error("unicode escape is not a scalar value") }
        out.append(contentsOf: Array(String(Character(scalar)).utf8))
    }

    func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case 0x30...0x39: return c - 0x30
        case 0x41...0x46: return c - 0x41 + 10
        case 0x61...0x66: return c - 0x61 + 10
        default: return nil
        }
    }

    func decodeUTF8(_ bytes: [UInt8]) throws(TOMLError) -> String {
        guard let s = String(validating: bytes, as: UTF8.self) else { throw error("invalid UTF-8 in string") }
        return s
    }

    // MARK: Numbers and dates

    mutating func parseNumberOrDate() throws(TOMLError) -> TOMLValue {
        // Date-times start with four digits and '-' or two digits and ':'.
        if looksLikeDate() { return try parseDateTime() }

        let start = index
        while let c = current, isNumberChar(c) { advance() }
        let token = String(decoding: bytes[start..<index], as: UTF8.self)
        if token.isEmpty { throw error("invalid value") }

        switch token {
        case "inf", "+inf": return .float(.infinity)
        case "-inf": return .float(-.infinity)
        case "nan", "+nan", "-nan": return .float(.nan)
        default: break
        }

        if token.hasPrefix("0x") { return .integer(try parseRadix(String(token.dropFirst(2)), radix: 16, token: token)) }
        if token.hasPrefix("0o") { return .integer(try parseRadix(String(token.dropFirst(2)), radix: 8, token: token)) }
        if token.hasPrefix("0b") { return .integer(try parseRadix(String(token.dropFirst(2)), radix: 2, token: token)) }

        let isFloat = token.contains(".") || ((token.contains("e") || token.contains("E")))
        if isFloat {
            try validateUnderscores(token)
            try validateFloat(token)
            guard let d = Double(token.filter { $0 != "_" }) else { throw error("invalid float '\(token)'") }
            return .float(d)
        }

        try validateUnderscores(token)
        var digits = token
        if digits.hasPrefix("+") || digits.hasPrefix("-") { digits.removeFirst() }
        if digits.count > 1, digits.hasPrefix("0") { throw error("leading zeros are not allowed in '\(token)'") }
        guard let n = Int64(token.filter { $0 != "_" }) else { throw error("invalid integer '\(token)'") }
        return .integer(n)
    }

    func isNumberChar(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
            || c == UInt8(ascii: "_") || c == UInt8(ascii: "+") || c == UInt8(ascii: "-") || c == UInt8(ascii: ".")
    }

    func parseRadix(_ digits: String, radix: Int, token: String) throws(TOMLError) -> Int64 {
        try validateUnderscores(digits)
        if digits.isEmpty { throw error("invalid integer '\(token)'") }
        guard let n = Int64(digits.filter { $0 != "_" }, radix: radix) else {
            throw error("invalid integer '\(token)'")
        }
        return n
    }

    func validateUnderscores(_ token: String) throws(TOMLError) {
        let chars = Array(token)
        for (i, ch) in chars.enumerated() where ch == "_" {
            let before = i > 0 ? chars[i - 1] : nil
            let after = i + 1 < chars.count ? chars[i + 1] : nil
            guard let b = before, let a = after, b.isHexDigit, a.isHexDigit else {
                throw error("underscores must sit between digits in '\(token)'")
            }
        }
    }

    func validateFloat(_ token: String) throws(TOMLError) {
        var body = Substring(token)
        if body.first == "+" || body.first == "-" { body = body.dropFirst() }
        let parts = body.split(separator: "e", maxSplits: 1, omittingEmptySubsequences: false)
            .flatMap { $0.split(separator: "E", maxSplits: 1, omittingEmptySubsequences: false) }
        let mantissa = parts.first ?? ""
        if mantissa.hasPrefix(".") || mantissa.hasSuffix(".") { throw error("invalid float '\(token)'") }
        let intPart = mantissa.split(separator: ".", omittingEmptySubsequences: false).first ?? ""
        if intPart.count > 1, intPart.hasPrefix("0") { throw error("leading zeros are not allowed in '\(token)'") }
    }

    func looksLikeDate() -> Bool {
        func digit(_ o: Int) -> Bool { if let c = peek(o) { return c >= 0x30 && c <= 0x39 } else { return false } }
        if digit(0), digit(1), digit(2), digit(3), peek(4) == UInt8(ascii: "-") { return true }
        if digit(0), digit(1), peek(2) == UInt8(ascii: ":") { return true }
        return false
    }

    mutating func parseDateTime() throws(TOMLError) -> TOMLValue {
        let start = index
        while let c = current {
            let ok = (c >= 0x30 && c <= 0x39) || c == UInt8(ascii: "-") || c == UInt8(ascii: ":")
                || c == UInt8(ascii: ".") || c == UInt8(ascii: "T") || c == UInt8(ascii: "t")
                || c == UInt8(ascii: "Z") || c == UInt8(ascii: "z") || c == UInt8(ascii: "+")
            if ok {
                advance()
            } else if c == 0x20, let n = peek(1), n >= 0x30 && n <= 0x39, index - start == 10 {
                // "1979-05-27 07:32:00": a space may separate date and time.
                advance()
            } else {
                break
            }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        guard Self.isValidDateTime(text) else { throw error("invalid date-time '\(text)'") }
        return .datetime(text)
    }

    static func isValidDateTime(_ text: String) -> Bool {
        let chars = Array(text)
        func digits(_ range: Range<Int>) -> Bool {
            range.upperBound <= chars.count && range.allSatisfy { chars[$0].isASCII && chars[$0].isNumber }
        }
        func validTime(at i: Int) -> Int? {
            guard digits(i..<i + 2), chars.count > i + 2, chars[i + 2] == ":", digits(i + 3..<i + 5),
                  chars.count > i + 5, chars[i + 5] == ":", digits(i + 6..<i + 8) else { return nil }
            var j = i + 8
            if j < chars.count, chars[j] == "." {
                j += 1
                let fracStart = j
                while j < chars.count, chars[j].isNumber { j += 1 }
                if j == fracStart { return nil }
            }
            return j
        }
        if chars.count >= 3, chars[2] == ":" {
            return validTime(at: 0) == chars.count
        }
        guard digits(0..<4), chars.count >= 10, chars[4] == "-", digits(5..<7), chars[7] == "-", digits(8..<10) else { return false }
        if chars.count == 10 { return true }
        guard chars[10] == "T" || chars[10] == "t" || chars[10] == " ", var j = validTime(at: 11) else { return false }
        if j == chars.count { return true }
        if chars[j] == "Z" || chars[j] == "z" { return j + 1 == chars.count }
        if chars[j] == "+" || chars[j] == "-" {
            j += 1
            return digits(j..<j + 2) && chars.count == j + 5 && chars[j + 2] == ":" && digits(j + 3..<j + 5)
        }
        return false
    }
}
