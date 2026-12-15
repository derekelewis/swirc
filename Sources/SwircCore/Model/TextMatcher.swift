import Foundation

/// Finds a search pattern in lines of scrollback: plain text or a regular expression, with or
/// without regard to case, optionally only as a whole word. Used by /lastlog.
struct TextMatcher {
    private enum Kind {
        case plain(String)
        case regex(Regex<AnyRegexOutput>)
    }

    private let kind: Kind
    let pattern: String
    let caseSensitive: Bool
    let wholeWord: Bool

    struct InvalidPattern: Error, CustomStringConvertible {
        let description: String
    }

    /// Throws `InvalidPattern` for an empty pattern or a regular expression that does not parse.
    init(pattern: String, regex: Bool = false, caseSensitive: Bool = false, wholeWord: Bool = false) throws {
        guard !pattern.isEmpty else { throw InvalidPattern(description: "The pattern is empty") }
        self.pattern = pattern
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        if regex {
            do {
                let compiled = try Regex(pattern)
                kind = .regex(caseSensitive ? compiled : compiled.ignoresCase())
            } catch {
                throw InvalidPattern(description: "Invalid regular expression \(pattern): \(error)")
            }
        } else {
            kind = .plain(pattern)
        }
    }

    /// Whether `text` contains the pattern.
    func matches(_ text: String) -> Bool {
        if case .regex(let regex) = kind, !wholeWord {
            // A pattern that can match nothing at all (such as ^) still matches the line.
            return (try? regex.firstMatch(in: text)) != nil
        }
        return !ranges(in: text).isEmpty
    }

    /// Where the pattern occurs in `text`, without overlaps. Empty matches are left out.
    func ranges(in text: String) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        switch kind {
        case .regex(let regex):
            found = text.ranges(of: regex).filter { !$0.isEmpty }
            if wholeWord { found = found.filter { Self.isWholeWord($0, in: text) } }
        case .plain(let needle):
            let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            var start = text.startIndex
            while start < text.endIndex,
                  let range = text.range(of: needle, options: options, range: start..<text.endIndex) {
                if !wholeWord || Self.isWholeWord(range, in: text) {
                    found.append(range)
                    start = range.upperBound
                } else {
                    // "cat" in "concat cat": look again from the next character.
                    start = text.index(after: range.lowerBound)
                }
            }
        }
        return found
    }

    /// True when the characters on both sides of `range` are not letters, digits or `_`.
    /// Unlike a regular expression's `\b`, this also accepts a pattern such as `#swift`.
    static func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex, isWordCharacter(text[text.index(before: range.lowerBound)]) {
            return false
        }
        if range.upperBound < text.endIndex, isWordCharacter(text[range.upperBound]) {
            return false
        }
        return true
    }

    static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }
}
