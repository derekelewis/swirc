/// A single-line editor with Emacs-style keys, a kill buffer, history and horizontal scrolling.
public struct LineEditor: Sendable {
    public private(set) var characters: [Character] = []
    /// Cursor position as an index into `characters`.
    public private(set) var cursor = 0
    private var killBuffer: [Character] = []
    private var history: [String] = []
    private var historyIndex: Int?
    private var draft: [Character] = []
    private var scroll = 0
    public var historyLimit = 1000

    public init() {}

    public enum Action: Equatable, Sendable {
        /// The key changed the line or the cursor.
        case edited
        /// Enter was pressed with this text; the line is cleared.
        case submit(String)
        /// The key is not an editing key.
        case unhandled
    }

    public var text: String { String(characters) }
    public var isEmpty: Bool { characters.isEmpty }

    public mutating func setText(_ text: String) {
        characters = Array(text)
        cursor = characters.count
    }

    public mutating func clear() {
        characters = []
        cursor = 0
        historyIndex = nil
    }

    public mutating func insert(_ text: String) {
        let new = Array(text)
        // Re-cluster around the insertion point so combining marks join the previous character.
        let before = String(characters[..<cursor]) + String(new)
        let after = String(characters[cursor...])
        let merged = Array(before)
        characters = merged + Array(after)
        cursor = merged.count
    }

    /// Replaces characters in `range` (used by tab completion).
    public mutating func replace(_ range: Range<Int>, with text: String) {
        let clamped = max(0, range.lowerBound)..<min(characters.count, range.upperBound)
        characters.replaceSubrange(clamped, with: Array(text))
        cursor = clamped.lowerBound + text.count
    }

    public mutating func moveCursor(to position: Int) {
        cursor = max(0, min(characters.count, position))
    }

    public mutating func addHistory(_ line: String) {
        guard !line.isEmpty else { return }
        if history.last != line { history.append(line) }
        if history.count > historyLimit { history.removeFirst(history.count - historyLimit) }
        historyIndex = nil
    }

    public mutating func handle(_ press: KeyPress) -> Action {
        let m = press.modifiers
        switch press.key {
        case .character(let c) where m.isEmpty || m == .shift:
            insert(String(c))
        case .character(let c) where m == .control:
            switch c {
            case "a": cursor = 0
            case "e": cursor = characters.count
            case "b": insert("\u{02}") // bold
            case "c": insert("\u{03}") // color
            case "o": insert("\u{0F}") // reset
            case "v": insert("\u{16}") // reverse
            case "_": insert("\u{1F}") // underline
            case "]": insert("\u{1D}") // italic
            case "f": if cursor < characters.count { cursor += 1 }
            case "d":
                if cursor < characters.count { characters.remove(at: cursor) }
            case "h": deleteBackward()
            case "k":
                killBuffer = Array(characters[cursor...])
                characters.removeSubrange(cursor...)
            case "u":
                killBuffer = Array(characters[..<cursor])
                characters.removeSubrange(..<cursor)
                cursor = 0
            case "w": deleteWordBackward()
            case "y": insert(String(killBuffer))
            case "t":
                if cursor > 0, characters.count >= 2 {
                    let i = cursor == characters.count ? cursor - 1 : cursor
                    characters.swapAt(i - 1, i)
                    cursor = min(characters.count, i + 1)
                }
            default: return .unhandled
            }
        case .character(let c) where m == .alt:
            switch c {
            case "b": cursor = wordStart(before: cursor)
            case "f": cursor = wordEnd(after: cursor)
            case "d":
                let end = wordEnd(after: cursor)
                killBuffer = Array(characters[cursor..<end])
                characters.removeSubrange(cursor..<end)
            default: return .unhandled
            }
        case .backspace:
            if m.contains(.alt) || m.contains(.control) { deleteWordBackward() } else { deleteBackward() }
        case .delete:
            if cursor < characters.count { characters.remove(at: cursor) }
        case .left:
            if m.contains(.control) || m.contains(.alt) { cursor = wordStart(before: cursor) } else if cursor > 0 { cursor -= 1 }
        case .right:
            if m.contains(.control) || m.contains(.alt) { cursor = wordEnd(after: cursor) } else if cursor < characters.count { cursor += 1 }
        case .home where m.isEmpty:
            cursor = 0
        case .end where m.isEmpty:
            cursor = characters.count
        case .up where m.isEmpty:
            historyUp()
        case .down where m.isEmpty:
            historyDown()
        case .enter where m.isEmpty:
            let line = text
            addHistory(line)
            clear()
            return .submit(line)
        default:
            return .unhandled
        }
        return .edited
    }

    // MARK: History

    mutating func historyUp() {
        guard !history.isEmpty else { return }
        if let index = historyIndex {
            guard index > 0 else { return }
            historyIndex = index - 1
        } else {
            draft = characters
            historyIndex = history.count - 1
        }
        characters = Array(history[historyIndex!])
        cursor = characters.count
    }

    mutating func historyDown() {
        guard let index = historyIndex else { return }
        if index + 1 < history.count {
            historyIndex = index + 1
            characters = Array(history[index + 1])
        } else {
            historyIndex = nil
            characters = draft
        }
        cursor = characters.count
    }

    // MARK: Words

    mutating func deleteBackward() {
        guard cursor > 0 else { return }
        characters.remove(at: cursor - 1)
        cursor -= 1
    }

    mutating func deleteWordBackward() {
        let start = wordStart(before: cursor)
        killBuffer = Array(characters[start..<cursor])
        characters.removeSubrange(start..<cursor)
        cursor = start
    }

    func wordStart(before position: Int) -> Int {
        var i = position
        while i > 0, characters[i - 1].isWhitespace { i -= 1 }
        while i > 0, !characters[i - 1].isWhitespace { i -= 1 }
        return i
    }

    func wordEnd(after position: Int) -> Int {
        var i = position
        while i < characters.count, characters[i].isWhitespace { i += 1 }
        while i < characters.count, !characters[i].isWhitespace { i += 1 }
        return i
    }

    /// The word containing or ending at the cursor, as a range of character indices.
    public var currentWordRange: Range<Int> {
        var start = cursor
        while start > 0, !characters[start - 1].isWhitespace { start -= 1 }
        return start..<cursor
    }

    // MARK: Display

    /// The visible part of the line for a field `width` cells wide, with the cursor column.
    /// The view scrolls by half a screen when the cursor leaves it.
    public mutating func layout(width: Int) -> (visible: [Character], cursorColumn: Int) {
        guard width > 1 else { return ([], 0) }
        var widths: [Int] = []
        widths.reserveCapacity(characters.count)
        var cursorX = 0
        for (i, ch) in characters.enumerated() {
            let w = CharWidth.of(ch)
            widths.append(w)
            if i < cursor { cursorX += w }
        }
        if cursorX < scroll || cursorX >= scroll + width - 1 {
            scroll = max(0, cursorX - width / 2)
        }
        if cursorX < width - 1 { scroll = 0 }

        var visible: [Character] = []
        var x = 0
        var used = 0
        for (i, ch) in characters.enumerated() {
            let w = widths[i]
            if x >= scroll {
                if used + w > width { break }
                visible.append(ch)
                used += w
            }
            x += w
        }
        return (visible, cursorX - scroll)
    }
}
