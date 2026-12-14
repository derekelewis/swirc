/// One screen cell.
public struct Cell: Equatable, Sendable {
    /// One grapheme cluster, or the empty string for the second half of a wide character.
    public var text: String
    public var style: Style
    /// 1 or 2 for a character, 0 for a continuation cell.
    public var width: UInt8

    public init(text: String = " ", style: Style = .plain, width: UInt8 = 1) {
        self.text = text
        self.style = style
        self.width = width
    }

    public static let blank = Cell()
    public var isContinuation: Bool { width == 0 }
}

/// A frame: a rectangle of cells the renderer turns into escape sequences.
public struct Grid: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public private(set) var cells: [Cell]

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
        self.cells = Array(repeating: .blank, count: self.width * self.height)
    }

    public subscript(row: Int, column: Int) -> Cell {
        cells[row * width + column]
    }

    public mutating func clear(style: Style = .plain) {
        let blank = Cell(text: " ", style: style, width: 1)
        for i in cells.indices { cells[i] = blank }
    }

    /// Fills columns `from..<to` of `row` with spaces in `style`.
    public mutating func fill(row: Int, from: Int = 0, to: Int? = nil, style: Style) {
        guard row >= 0, row < height else { return }
        let end = min(to ?? width, width)
        var col = max(0, from)
        while col < end {
            set(row: row, column: col, Cell(text: " ", style: style, width: 1))
            col += 1
        }
    }

    /// Writes `text` starting at `column`, clipping at `limit` (exclusive, defaults to the row end).
    /// Control characters are shown as a reversed letter (`ESC` as a reversed `[`).
    /// Returns the column after the last cell written.
    @discardableResult
    public mutating func write(_ text: some StringProtocol, row: Int, column: Int, style: Style, limit: Int? = nil) -> Int {
        guard row >= 0, row < height else { return column }
        let end = min(limit ?? width, width)
        var col = column
        for ch in text {
            if col >= end { break }
            col = put(ch, row: row, column: col, style: style, limit: end)
        }
        return col
    }

    /// Writes one character; returns the next column.
    @discardableResult
    public mutating func put(_ character: Character, row: Int, column: Int, style: Style, limit: Int? = nil) -> Int {
        let end = min(limit ?? width, width)
        guard row >= 0, row < height, column >= 0, column < end else { return column }
        if let first = character.unicodeScalars.first, CharWidth.isControl(first) {
            let shown = Self.controlPicture(first)
            set(row: row, column: column, Cell(text: shown, style: style.adding(.reverse), width: 1))
            return column + 1
        }
        let w = CharWidth.of(character)
        if w == 0 { return column } // stray combining mark: nothing to show on its own
        if w == 2 {
            guard column + 1 < end else {
                // No room for the second half: pad instead.
                set(row: row, column: column, Cell(text: " ", style: style, width: 1))
                return column + 1
            }
            set(row: row, column: column, Cell(text: String(character), style: style, width: 2))
            set(row: row, column: column + 1, Cell(text: "", style: style, width: 0))
            return column + 2
        }
        set(row: row, column: column, Cell(text: String(character), style: style, width: 1))
        return column + 1
    }

    /// Sets a cell and repairs any wide character it cuts in half.
    mutating func set(row: Int, column: Int, _ cell: Cell) {
        let i = row * width + column
        let old = cells[i]
        if old.width == 2, column + 1 < width, cell.width != 2 {
            cells[i + 1] = Cell(text: " ", style: cells[i + 1].style, width: 1)
        }
        if old.isContinuation, column > 0, cells[i - 1].width == 2 {
            cells[i - 1] = Cell(text: " ", style: cells[i - 1].style, width: 1)
        }
        cells[i] = cell
        if cell.width == 2, column + 1 < width {
            let next = cells[i + 1]
            if next.width == 2, column + 2 < width {
                cells[i + 2] = Cell(text: " ", style: cells[i + 2].style, width: 1)
            }
        }
    }

    /// `^X`-style picture for a control character, without the caret.
    static func controlPicture(_ scalar: Unicode.Scalar) -> String {
        let v = scalar.value
        if v < 0x20 { return String(Character(Unicode.Scalar(v + 0x40)!)) }
        if v == 0x7F { return "?" }
        return "?"
    }
}
