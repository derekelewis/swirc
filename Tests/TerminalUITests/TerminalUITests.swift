import Foundation
import Testing
@testable import TerminalUI

@Suite struct CharWidthTests {
    @Test func widths() {
        #expect(CharWidth.of("a") == 1)
        #expect(CharWidth.of("é") == 1)
        #expect(CharWidth.of("e\u{301}") == 1)       // combining acute
        #expect(CharWidth.of("中") == 2)
        #expect(CharWidth.of("한") == 2)
        #expect(CharWidth.of("ｱ") == 1)              // halfwidth katakana
        #expect(CharWidth.of("Ａ") == 2)              // fullwidth A
        #expect(CharWidth.of("😀") == 2)
        #expect(CharWidth.of("👍🏽") == 2)
        #expect(CharWidth.of("👨‍👩‍👧") == 2)
        #expect(CharWidth.of("🇺🇸") == 2)
        #expect(CharWidth.of("❤") == 1)
        #expect(CharWidth.of("❤️") == 2)
        #expect(CharWidth.of("\u{1B}") == 1)
        #expect(CharWidth.of("abc中文") == 7)
        #expect(CharWidth.truncate("ab中文", to: 4) == "ab中")
        #expect(CharWidth.truncate("ab中文", to: 3) == "ab")
        #expect(CharWidth.fit("ab", to: 4) == "ab  ")
    }
}

@Suite struct GridTests {
    @Test func writesAndClips() {
        var grid = Grid(width: 6, height: 2)
        let next = grid.write("ab中cd", row: 0, column: 0, style: .plain)
        #expect(next == 6)
        #expect(grid[0, 2].text == "中")
        #expect(grid[0, 3].isContinuation)
        #expect(grid[0, 5].text == "d")

        // A wide character that does not fit is replaced by a space.
        var g2 = Grid(width: 3, height: 1)
        g2.write("ab中", row: 0, column: 0, style: .plain)
        #expect(g2[0, 2].text == " ")
    }

    @Test func overwritingHalfAWideCharacterRepairsIt() {
        var grid = Grid(width: 4, height: 1)
        grid.write("中中", row: 0, column: 0, style: .plain)
        grid.put("x", row: 0, column: 1, style: .plain)
        #expect(grid[0, 0].text == " ")
        #expect(grid[0, 0].width == 1)
        #expect(grid[0, 1].text == "x")
        grid.put("y", row: 0, column: 2, style: .plain)
        #expect(grid[0, 3].text == " ")
        #expect(!grid[0, 3].isContinuation)
    }

    @Test func controlCharactersAreNeutralised() {
        var grid = Grid(width: 10, height: 1)
        grid.write("a\u{1B}[2Jb", row: 0, column: 0, style: .plain)
        #expect(grid[0, 1].text == "[")
        #expect(grid[0, 1].style.attributes.contains(.reverse))
        #expect(grid[0, 2].text == "[")
        #expect(!grid[0, 2].style.attributes.contains(.reverse))
        // No raw escape byte survives anywhere in the grid.
        #expect(!grid.cells.contains { $0.text.unicodeScalars.contains { $0.value == 0x1B } })
    }
}

@Suite struct RendererTests {
    @Test func firstFrameIsFullThenDiffs() {
        let renderer = Renderer()
        var grid = Grid(width: 5, height: 2)
        grid.write("hello", row: 0, column: 0, style: .plain)
        let first = renderer.render(grid, cursor: (1, 0))
        #expect(first.contains("\u{1B}[2J"))
        #expect(first.contains("hello"))
        #expect(first.hasPrefix("\u{1B}[?2026h"))
        #expect(first.hasSuffix("\u{1B}[?2026l"))

        // Unchanged frame: no cell output at all.
        let same = renderer.render(grid, cursor: (1, 0))
        #expect(!same.contains("hello"))
        #expect(!same.contains("\u{1B}[2J"))

        // One changed cell: one cursor move and one character.
        grid.put("J", row: 0, column: 0, style: Style(foreground: .ansi(1)))
        let diff = renderer.render(grid, cursor: nil)
        #expect(diff.contains("\u{1B}[1;1H"))
        #expect(diff.contains("\u{1B}[0;31mJ"))
        #expect(!diff.contains("ello"))
        #expect(!diff.contains("?25h"))
    }

    @Test func resizeRedrawsEverything() {
        let renderer = Renderer()
        _ = renderer.render(Grid(width: 3, height: 1), cursor: nil)
        let out = renderer.render(Grid(width: 4, height: 1), cursor: nil)
        #expect(out.contains("\u{1B}[2J"))
    }

    @Test func styles() {
        #expect(Style(foreground: .palette(196), attributes: [.bold]).sgr == "\u{1B}[0;1;38;5;196m")
        #expect(Style(background: .rgb(1, 2, 3)).sgr == "\u{1B}[0;48;2;1;2;3m")
        #expect(Style(foreground: .ansi(12)).sgr == "\u{1B}[0;94m")
    }
}

@Suite struct KeyDecoderTests {
    func keys(_ s: String) -> [InputEvent] {
        var d = KeyDecoder()
        return d.feed(Array(s.utf8))
    }

    @Test func plainAndControl() {
        #expect(keys("a") == [.key(KeyPress(.character("a")))])
        #expect(keys("\r") == [.key(KeyPress(.enter))])
        #expect(keys("\u{7F}") == [.key(KeyPress(.backspace))])
        #expect(keys("\u{01}") == [.key(.ctrl("a"))])
        #expect(keys("\u{18}") == [.key(.ctrl("x"))])
        #expect(keys("\u{1F}") == [.key(.ctrl("_"))])
        #expect(keys("é中") == [.key(KeyPress(.character("é"))), .key(KeyPress(.character("中")))])
        #expect(keys("👍🏽") == [.key(KeyPress(.character("👍🏽")))])
    }

    @Test func escapeSequences() {
        #expect(keys("\u{1B}") == [.key(KeyPress(.escape))])
        #expect(keys("\u{1B}[A") == [.key(KeyPress(.up))])
        #expect(keys("\u{1B}OB") == [.key(KeyPress(.down))])
        #expect(keys("\u{1B}[1;5C") == [.key(KeyPress(.right, .control))])
        #expect(keys("\u{1B}[1;3D") == [.key(KeyPress(.left, .alt))])
        #expect(keys("\u{1B}[5~") == [.key(KeyPress(.pageUp))])
        #expect(keys("\u{1B}[6;2~") == [.key(KeyPress(.pageDown, .shift))])
        #expect(keys("\u{1B}[3~") == [.key(KeyPress(.delete))])
        #expect(keys("\u{1B}[15~") == [.key(KeyPress(.function(5)))])
        #expect(keys("\u{1B}[Z") == [.key(KeyPress(.backTab))])
        #expect(keys("\u{1B}1") == [.key(.alt("1"))])
        #expect(keys("\u{1B}a") == [.key(.alt("a"))])
        #expect(keys("\u{1B}\u{7F}") == [.key(KeyPress(.backspace, .alt))])
        #expect(keys("\u{1B}[I\u{1B}[O") == [.focus(true), .focus(false)])
        #expect(keys("\u{1B}[<64;10;5M\u{1B}[<65;1;1M") == [
            .mouseWheel(up: true, row: 4, column: 9), .mouseWheel(up: false, row: 0, column: 0),
        ])
    }

    @Test func splitSequencesAcrossChunks() {
        var d = KeyDecoder()
        #expect(d.feed(Array("\u{1B}[".utf8)).isEmpty)
        #expect(d.feed(Array("1;5".utf8)).isEmpty)
        #expect(d.feed(Array("A".utf8)) == [.key(KeyPress(.up, .control))])
        let bytes = Array("é".utf8)
        #expect(d.feed([bytes[0]]).isEmpty)
        #expect(d.feed([bytes[1]]) == [.key(KeyPress(.character("é")))])
    }

    @Test func describesKeysAndBytes() {
        #expect(keys("\u{1B}[5;2~").map(\.description) == ["Shift-PgUp"])
        #expect(keys("\u{1B}[1;7A").map(\.description) == ["Ctrl-Alt-Up"])
        #expect(keys(" \u{03}").map(\.description) == ["Space", "Ctrl-c"])
        #expect(keys("\u{1B}[<65;3;2M").map(\.description) == ["wheel down at row 2, column 3"])
        #expect(KeyDecoder.describeBytes(Array("\u{1B}[5~a\\\u{7F}".utf8)) == "\\e[5~a\\\\\\x7F")
    }

    @Test func bracketedPaste() {
        var d = KeyDecoder()
        let start = d.feed(Array("x\u{1B}[200~line one\r\nline".utf8))
        #expect(start == [.key(KeyPress(.character("x")))])
        let end = d.feed(Array(" two\u{1B}[201~y".utf8))
        #expect(end == [.paste("line one\nline two"), .key(KeyPress(.character("y")))])
    }
}

@Suite struct LineEditorTests {
    @Test func editing() {
        var e = LineEditor()
        for c in "hello world" { _ = e.handle(KeyPress(.character(c))) }
        #expect(e.text == "hello world")
        _ = e.handle(.ctrl("w"))
        #expect(e.text == "hello ")
        _ = e.handle(.ctrl("a"))
        _ = e.handle(KeyPress(.character(">")))
        #expect(e.text == ">hello ")
        _ = e.handle(.ctrl("k"))
        #expect(e.text == ">")
        _ = e.handle(.ctrl("y"))
        #expect(e.text == ">hello ")
        _ = e.handle(KeyPress(.left, .control))
        #expect(e.cursor == 0)
        _ = e.handle(KeyPress(.right))
        _ = e.handle(.ctrl("b"))
        #expect(e.text == ">\u{02}hello ")
        #expect(e.handle(KeyPress(.enter)) == .submit(">\u{02}hello "))
        #expect(e.text.isEmpty)
    }

    @Test func combiningMarksJoinPreviousCharacter() {
        var e = LineEditor()
        e.insert("e")
        e.insert("\u{301}")
        #expect(e.characters.count == 1)
        _ = e.handle(KeyPress(.backspace))
        #expect(e.text.isEmpty)
    }

    @Test func history() {
        var e = LineEditor()
        e.addHistory("one")
        e.addHistory("two")
        e.setText("draft")
        _ = e.handle(KeyPress(.up))
        #expect(e.text == "two")
        _ = e.handle(KeyPress(.up))
        #expect(e.text == "one")
        _ = e.handle(KeyPress(.down))
        _ = e.handle(KeyPress(.down))
        #expect(e.text == "draft")
    }

    @Test func horizontalScroll() {
        var e = LineEditor()
        e.setText(String(repeating: "a", count: 30))
        let (visible, cursor) = e.layout(width: 10)
        #expect(visible.count <= 10)
        #expect(cursor >= 0 && cursor < 10)
        _ = e.handle(KeyPress(.home))
        let (_, home) = e.layout(width: 10)
        #expect(home == 0)
    }
}

@Suite struct PasteDetectorTests {
    func events(_ text: String) -> [InputEvent] {
        var decoder = KeyDecoder()
        return decoder.feed(Array(text.utf8))
    }

    @Test func burstsOfSeveralLinesArePastes() throws {
        let text = try #require(PasteDetector.text(of: events("one\rtwo\r")))
        #expect(text == "one\ntwo\n")
        #expect(PasteDetector.isPaste(text))
        #expect(PasteDetector.isPaste(try #require(PasteDetector.text(of: events("one\r\nt")))))
        #expect(PasteDetector.isPaste(String(repeating: "x", count: PasteDetector.longRun)))
    }

    @Test func typingThatArrivesTogetherIsNotAPaste() throws {
        // A slow connection can bunch a word and Enter together; that line is still sent.
        #expect(!PasteDetector.isPaste(try #require(PasteDetector.text(of: events("ok\r")))))
        #expect(!PasteDetector.isPaste(try #require(PasteDetector.text(of: events("ok\r\r")))))
        #expect(!PasteDetector.isPaste(try #require(PasteDetector.text(of: events("\rok")))))
        // One key, editing keys and escape sequences are never text.
        #expect(PasteDetector.text(of: events("a")) == nil)
        #expect(PasteDetector.text(of: events("ab\u{7F}\rc\r")) == nil)
        #expect(PasteDetector.text(of: events("a\r\u{1B}[A")) == nil)
        #expect(PasteDetector.text(of: events("a\u{1B}b\rc")) == nil)
        #expect(PasteDetector.text(of: [.paste("a\nb"), .key(KeyPress(.enter))]) == nil)
    }

    @Test func keepsTabsAndFormattingCodes() {
        #expect(PasteDetector.text(of: events("\u{02}b\u{02}\tc\u{03}4\u{1F}")) == "\u{02}b\u{02}\tc\u{03}4\u{1F}")
        #expect(PasteDetector.text(of: events("a\u{00}")) == "a\u{00}")
    }

    @Test func readerWaitsForMoreOnlyWhenAChunkCouldBeAPaste() {
        #expect(!InputReader.mayStartPaste(Array("a".utf8), filledBuffer: false))
        #expect(!InputReader.mayStartPaste(Array("\r".utf8), filledBuffer: false))
        #expect(!InputReader.mayStartPaste(Array("\u{1B}[A".utf8), filledBuffer: false))
        #expect(!InputReader.mayStartPaste(Array("\u{1B}[<65;10;20M\u{1B}[<65;10;20M".utf8), filledBuffer: false))
        #expect(InputReader.mayStartPaste(Array("a\r".utf8), filledBuffer: false))
        #expect(InputReader.mayStartPaste(Array("a long line with no break".utf8), filledBuffer: false))
        #expect(InputReader.mayStartPaste(Array("abc".utf8), filledBuffer: true))
    }
}

/// A pipe standing in for the terminal.
final class TestPipe: Sendable {
    let readEnd: Int32
    let writeEnd: Int32

    init() {
        var fds: [Int32] = [0, 0]
        _ = unsafe pipe(&fds)
        readEnd = fds[0]
        writeEnd = fds[1]
    }

    func send(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { unsafe write(writeEnd, $0.baseAddress, $0.count) }
    }

    func finish() {
        _ = close(writeEnd)
    }
}

@Suite struct InputReaderTests {
    func readAll(_ reader: InputReader) async -> [String] {
        var chunks: [String] = []
        for await chunk in reader.chunks { chunks.append(String(decoding: chunk, as: UTF8.self)) }
        return chunks
    }

    @Test func aPasteThatArrivesInPiecesIsOneChunk() async throws {
        let pipe = TestPipe()
        let reader = InputReader(fileDescriptor: pipe.readEnd, burstMilliseconds: 300)
        let all = Task { await readAll(reader) }
        pipe.send("line one\rline ")
        try await Task.sleep(for: .milliseconds(30))
        pipe.send("two\rline three")
        try await Task.sleep(for: .milliseconds(30))
        pipe.send("\r")
        try await Task.sleep(for: .milliseconds(900))
        pipe.send("x")
        try await Task.sleep(for: .milliseconds(100))
        pipe.finish()
        #expect(await all.value == ["line one\rline two\rline three\r", "x"])
    }

    @Test func keysAreNotHeldBack() async throws {
        let pipe = TestPipe()
        let reader = InputReader(fileDescriptor: pipe.readEnd, burstMilliseconds: 300)
        let all = Task { await readAll(reader) }
        // Single keys and escape sequences go out at once, even close together.
        pipe.send("a")
        try await Task.sleep(for: .milliseconds(30))
        pipe.send("\u{1B}[A")
        try await Task.sleep(for: .milliseconds(30))
        pipe.send("\r")
        try await Task.sleep(for: .milliseconds(30))
        pipe.finish()
        #expect(await all.value == ["a", "\u{1B}[A", "\r"])
    }

    @Test func noWindowNoWaiting() async throws {
        let pipe = TestPipe()
        let reader = InputReader(fileDescriptor: pipe.readEnd)
        #expect(reader.burstMilliseconds == 0)
        let all = Task { await readAll(reader) }
        pipe.send("one\rtwo")
        try await Task.sleep(for: .milliseconds(50))
        pipe.send("\rthree\r")
        try await Task.sleep(for: .milliseconds(50))
        pipe.finish()
        #expect(await all.value == ["one\rtwo", "\rthree\r"])
    }
}
