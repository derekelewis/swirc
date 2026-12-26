/// A `[header]` or `key = value` line of a document. Offsets are bytes from the start.
struct Statement {
    /// The table a header opens, or the key's full path. `[[name]]` tables are numbered from 0:
    /// `host` under the second `[[servers]]` is `servers`, `1`, `host`.
    var path: [String]
    /// The key as written, or nil for a header.
    var key: [String]?
    var value: Range<Int>
    var lineStart: Int
    /// After the indentation.
    var start: Int
    /// After the newline.
    var end: Int
}

/// Why `TOML.edit` left a document alone.
public struct TOMLEditError: Error, CustomStringConvertible, Equatable, Sendable {
    /// The key that could not be changed, and the line to write by hand (nil to remove it).
    public let path: [String]
    public let line: String?

    public var description: String {
        let key = path.joined(separator: ".")
        guard let line else { return "can't remove \(key) from the file as it is written; remove it by hand" }
        return "can't change \(key) in the file as it is written; set \(line) there by hand"
    }
}

extension TOML {
    /// Sets values in a document, or removes them (nil), and leaves every other byte as it was,
    /// comments included. In a path, the tables of an array are numbered from 0.
    ///
    /// The result is parsed again and must hold exactly the old values with these changes. A
    /// document written in a way this can't edit, such as with inline tables, throws `TOMLEditError`.
    public static func edit(_ text: String, _ changes: [(path: [String], value: TOMLValue?)]) throws -> String {
        var text = text
        for (path, value) in changes {
            let failure = TOMLEditError(path: path, line: value.map { "\(quotedKey(path[path.count - 1])) = \($0.source)" })
            var expected = try parse(text)
            guard expected.set(value, at: path) else { throw failure }
            let edited = try editOne(text, path, value)
            guard let result = try? parse(edited), result == expected else { throw failure }
            text = edited
        }
        return text
    }

    private static func editOne(_ text: String, _ path: [String], _ value: TOMLValue?) throws -> String {
        var parser = Parser(bytes: Array(text.utf8))
        _ = try parser.parseDocument()
        var bytes = parser.bytes
        let newline = text.utf8.contains(UInt8(ascii: "\r")) ? "\r\n" : "\n"
        let existing = parser.statements.first { $0.key != nil && $0.path == path }

        guard let value else {
            if let existing { bytes.removeSubrange(existing.lineStart..<existing.end) }
            return String(decoding: bytes, as: UTF8.self)
        }
        if let existing {
            bytes.replaceSubrange(existing.value, with: value.source.utf8)
            return String(decoding: bytes, as: UTF8.self)
        }

        let table = Array(path.dropLast())
        var line = "\(quotedKey(path[path.count - 1])) = \(value.source)"
        var offset = bytes.count
        if let anchor = parser.statements.last(where: { $0.key != nil && $0.path.dropLast() == table[...] })
            ?? parser.statements.last(where: { $0.key == nil && $0.path == table }) {
            // After the table's last key, written the way that one is, or right after its header.
            let prefix = (anchor.key ?? []).dropLast().map { quotedKey($0) + "." }.joined()
            line = String(decoding: bytes[anchor.lineStart..<anchor.start], as: UTF8.self) + prefix + line + newline
            offset = anchor.end
        } else if table.isEmpty {
            // Keys outside a table go before the first header and the comment right above it.
            if let header = parser.statements.first(where: { $0.key == nil }) {
                offset = header.lineStart
                while offset > 0 {
                    let previous = (bytes[..<(offset - 1)].lastIndex(of: UInt8(ascii: "\n")) ?? -1) + 1
                    guard bytes[previous..<offset].first(where: { $0 != 0x20 && $0 != 0x09 }) == UInt8(ascii: "#") else { break }
                    offset = previous
                }
                line += newline + newline
            } else {
                line += newline
            }
        } else {
            line = (bytes.isEmpty ? "" : newline) + "[\(table.map(quotedKey).joined(separator: "."))]" + newline + line + newline
        }
        if offset == bytes.count, let last = bytes.last, last != UInt8(ascii: "\n") { line = newline + line }
        bytes.insert(contentsOf: line.utf8, at: offset)
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func quotedKey(_ key: String) -> String {
        let bare = !key.isEmpty && key.utf8.allSatisfy {
            (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || (0x30...0x39).contains($0)
                || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
        }
        return bare ? key : TOMLValue.string(key).source
    }
}

extension TOMLTable {
    public func value(at path: [String]) -> TOMLValue? {
        guard let first = path.first, let value = self[first] else { return nil }
        let rest = Array(path.dropFirst())
        if rest.isEmpty { return value }
        switch value {
        case .table(let table):
            return table.value(at: rest)
        case .array(let items):
            guard let index = Int(rest[0]), items.indices.contains(index) else { return nil }
            if rest.count == 1 { return items[index] }
            guard case .table(let table) = items[index] else { return nil }
            return table.value(at: Array(rest.dropFirst()))
        default:
            return nil
        }
    }

    /// Sets or removes (nil) a value, making tables on the way. Returns false when the path runs
    /// into something that is not a table, or an array entry that isn't there.
    public mutating func set(_ value: TOMLValue?, at path: [String]) -> Bool {
        guard let first = path.first else { return false }
        let rest = Array(path.dropFirst())
        if rest.isEmpty {
            self[first] = value
            return true
        }
        switch self[first] {
        case nil:
            guard value != nil else { return true }
            var table = TOMLTable()
            guard table.set(value, at: rest) else { return false }
            self[first] = .table(table)
        case .table(var table)?:
            guard table.set(value, at: rest) else { return false }
            self[first] = .table(table)
        case .array(var items)?:
            guard rest.count > 1, let index = Int(rest[0]), items.indices.contains(index),
                  case .table(var table) = items[index], table.set(value, at: Array(rest.dropFirst())) else { return false }
            items[index] = .table(table)
            self[first] = .array(items)
        default:
            return false
        }
        return true
    }
}

extension TOMLValue {
    /// The value as TOML source, on one line.
    public var source: String {
        switch self {
        case .string(let text):
            var out = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                case _ where scalar.value < 0x20 || scalar.value == 0x7F:
                    let hex = String(scalar.value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\""
        case .integer(let number): return String(number)
        case .float(let number): return number.isNaN ? "nan" : number.isInfinite ? (number < 0 ? "-inf" : "inf") : String(number)
        case .boolean(let value): return value ? "true" : "false"
        case .datetime(let text): return text
        case .array(let items): return "[" + items.map(\.source).joined(separator: ", ") + "]"
        case .table(let table):
            return "{ " + table.entries.map { "\(TOMLValue.string($0.key).source) = \($0.value.source)" }.joined(separator: ", ") + " }"
        }
    }
}
