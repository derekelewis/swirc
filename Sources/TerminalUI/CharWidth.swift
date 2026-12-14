/// Display width of text in terminal cells.
///
/// Works on grapheme clusters (`Character`): combining marks and format characters take no
/// space, East Asian Wide/Fullwidth characters and emoji presentation sequences take two cells.
/// Control characters count as one cell because the grid shows them as a single reversed letter.
public enum CharWidth {
    public static func of(_ character: Character) -> Int {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return 0 }
        if isControl(first) { return 1 }

        // Emoji: explicit emoji presentation, VS16, or keycap sequences are two cells.
        var hasVS16 = false
        for scalar in scalars {
            if scalar.value == 0xFE0F { hasVS16 = true }
            if scalar.properties.isEmojiPresentation { return 2 }
        }
        if hasVS16, first.properties.isEmoji { return 2 }

        return scalarWidth(first)
    }

    public static func of(_ text: some StringProtocol) -> Int {
        var total = 0
        for ch in text { total += of(ch) }
        return total
    }

    /// C0 controls, DEL and C1 controls.
    public static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v < 0x20 || v == 0x7F || (v >= 0x80 && v < 0xA0)
    }

    static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v < 0x300 { return 1 } // fast path for Latin
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            break
        }
        if v >= 0x1160 && v <= 0x11FF { return 0 } // Hangul medial vowels and final consonants
        if v == 0x200B { return 0 }
        return isWide(v) ? 2 : 1
    }

    /// East Asian Wide and Fullwidth ranges not already covered by emoji presentation.
    static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x2329...0x232A, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF,
        0x4E00...0x9FFF, 0xA000...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF,
        0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x16FE0...0x16FE4,
        0x17000...0x18CFF, 0x1B000...0x1B2FF, 0x1F200...0x1F2FF, 0x20000...0x2FFFD, 0x30000...0x3FFFD,
    ]

    static func isWide(_ v: UInt32) -> Bool {
        guard v >= 0x1100 else { return false }
        var low = 0
        var high = wideRanges.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let range = wideRanges[mid]
            if v < range.lowerBound {
                high = mid - 1
            } else if v > range.upperBound {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }

    /// Truncates `text` to at most `width` cells.
    public static func truncate(_ text: String, to width: Int) -> String {
        var used = 0
        var out = ""
        for ch in text {
            let w = of(ch)
            if used + w > width { break }
            out.append(ch)
            used += w
        }
        return out
    }

    /// Pads or truncates `text` to exactly `width` cells.
    public static func fit(_ text: String, to width: Int) -> String {
        let truncated = truncate(text, to: width)
        let w = of(truncated)
        return w < width ? truncated + String(repeating: " ", count: width - w) : truncated
    }
}
