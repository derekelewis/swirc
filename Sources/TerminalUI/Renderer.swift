/// Turns frames into the smallest practical stream of escape sequences.
///
/// Each frame is compared with the previous one; only changed cells are written, the cursor is
/// moved only when the next changed cell is not adjacent, and SGR codes are emitted only when
/// the style changes. Output is wrapped in synchronized-update markers (mode 2026) so terminals
/// that support it never show a half-drawn frame.
public final class Renderer {
    private var previous: Grid?

    public init() {}

    /// Forces the next frame to be drawn in full (after a resize, Ctrl-L or resuming from suspend).
    public func invalidate() {
        previous = nil
    }

    public func render(_ grid: Grid, cursor: (row: Int, column: Int)?) -> String {
        var out = "\u{1B}[?2026h\u{1B}[?25l"
        let full: Bool
        if let previous, previous.width == grid.width, previous.height == grid.height {
            full = false
        } else {
            full = true
            out += "\u{1B}[0m\u{1B}[2J"
        }

        var currentStyle: Style?
        var cursorRow = -1
        var cursorColumn = -1

        for row in 0..<grid.height {
            var column = 0
            while column < grid.width {
                let cell = grid[row, column]
                if cell.isContinuation {
                    column += 1
                    continue
                }
                let span = max(1, Int(cell.width))
                if !full, let previous, !changed(grid, previous, row: row, column: column, span: span) {
                    column += span
                    continue
                }
                if cursorRow != row || cursorColumn != column {
                    out += "\u{1B}[\(row + 1);\(column + 1)H"
                }
                if currentStyle != cell.style {
                    out += cell.style.sgr
                    currentStyle = cell.style
                }
                out += cell.text.isEmpty ? " " : cell.text
                cursorRow = row
                cursorColumn = column + span
                column += span
            }
        }

        out += "\u{1B}[0m"
        if let cursor {
            out += "\u{1B}[\(cursor.row + 1);\(cursor.column + 1)H\u{1B}[?25h"
        }
        out += "\u{1B}[?2026l"
        previous = grid
        return out
    }

    private func changed(_ grid: Grid, _ previous: Grid, row: Int, column: Int, span: Int) -> Bool {
        for c in column..<min(column + span, grid.width) where grid[row, c] != previous[row, c] {
            return true
        }
        // A wide character that used to start here may have left a continuation cell behind.
        if span == 1, previous[row, column].width == 2 { return true }
        return false
    }
}
