import Foundation
import IRCProtocol
import Testing
import TerminalUI
@testable import SwircCore

@Suite struct LastlogParseTests {
    func parse(_ text: String) throws -> LastlogRequest { try LastlogRequest.parse(text) }

    @Test func plainTextAndCount() throws {
        #expect(try parse("hello").pattern == "hello")
        #expect(try parse("hello").limit == nil)
        // The rest of the line is the text, spacing kept.
        #expect(try parse("connection  refused").pattern == "connection  refused")
        // A last word that is a number is the count, once there is more than one word.
        let counted = try parse("error 10")
        #expect(counted.pattern == "error")
        #expect(counted.limit == 10)
        #expect(try parse("404").pattern == "404")
        #expect(try parse("404").limit == nil)
        #expect(try parse("timed out 0").pattern == "timed out 0")
        #expect(try parse("  spaced   ").pattern == "spaced")
    }

    @Test func quotedText() throws {
        let phrase = try parse("\"route 66\"")
        #expect(phrase.pattern == "route 66")
        #expect(phrase.limit == nil)
        let counted = try parse("\"route 66\" 5")
        #expect(counted.pattern == "route 66")
        #expect(counted.limit == 5)
        // Anything else after the closing quote makes the whole thing plain text.
        #expect(try parse("\"quoted\" words").pattern == "\"quoted\" words")
        #expect(try parse("\"unclosed").pattern == "\"unclosed")
    }

    @Test func options() throws {
        let request = try parse("-case -word -regexp -count -force -window 3 ^foo")
        #expect(request.caseSensitive && request.wholeWord && request.regex && request.countOnly && request.force)
        #expect(request.window == "3")
        #expect(request.pattern == "^foo")
        #expect(try parse("-REGEX x").regex)

        let context = try parse("-before 2 -after 3 x")
        #expect(context.before == 2 && context.after == 3)
        let around = try parse("-4 x")
        #expect(around.before == 4 && around.after == 4)
        // A number after -before or -after is optional.
        let bare = try parse("-before -after x")
        #expect(bare.before == 1 && bare.after == 1)

        // -- ends the options.
        #expect(try parse("-- -case").pattern == "-case")
        #expect(try parse("-case -- -1").pattern == "-1")
        // A lone - is text.
        #expect(try parse("-").pattern == "-")
    }

    @Test func errors() throws {
        #expect(throws: LastlogRequest.ParseError.self) { try parse("") }
        #expect(throws: LastlogRequest.ParseError.self) { try parse("-case") }
        #expect(throws: LastlogRequest.ParseError.self) { try parse("-bogus x") }
        #expect(throws: LastlogRequest.ParseError.self) { try parse("-window") }
        // -clear alone is fine.
        #expect(try parse("-clear").clear)
        #expect(try parse("-clear").pattern == "")
    }
}

@Suite struct TextMatcherTests {
    func ranges(_ matcher: TextMatcher, _ text: String) -> [String] {
        matcher.ranges(in: text).map { String(text[$0]) }
    }

    @Test func plainIgnoresCaseUnlessAsked() throws {
        let any = try TextMatcher(pattern: "swift")
        #expect(any.matches("I like Swift"))
        #expect(ranges(any, "swift SWIFT Swift") == ["swift", "SWIFT", "Swift"])
        let exact = try TextMatcher(pattern: "swift", caseSensitive: true)
        #expect(!exact.matches("I like Swift"))
        #expect(exact.matches("swiftly"))
        #expect(try TextMatcher(pattern: "über").matches("ÜBER alles"))
    }

    @Test func wholeWords() throws {
        let cat = try TextMatcher(pattern: "cat", wholeWord: true)
        #expect(!cat.matches("concatenate"))
        #expect(ranges(cat, "concat cat cats, cat.") == ["cat", "cat"])
        // Patterns that start or end with punctuation still work.
        let channel = try TextMatcher(pattern: "#swift", wholeWord: true)
        #expect(channel.matches("join #swift now"))
        #expect(!channel.matches("join #swiftlang"))
        let regex = try TextMatcher(pattern: "ca.", regex: true, wholeWord: true)
        #expect(ranges(regex, "cab scab car") == ["cab", "car"])
    }

    @Test func regularExpressions() throws {
        let message = try TextMatcher(pattern: "^<.?alice> ", regex: true)
        #expect(message.matches("<@Alice> hi"))
        #expect(!message.matches("<bob> alice: hi"))
        let exact = try TextMatcher(pattern: "Alice", regex: true, caseSensitive: true)
        #expect(!exact.matches("alice"))
        // A pattern that only matches empty text still matches every line, but marks nothing.
        let anchor = try TextMatcher(pattern: "^", regex: true)
        #expect(anchor.matches("anything"))
        #expect(anchor.ranges(in: "anything").isEmpty)
        #expect(throws: TextMatcher.InvalidPattern.self) { try TextMatcher(pattern: "(unclosed", regex: true) }
        #expect(throws: TextMatcher.InvalidPattern.self) { try TextMatcher(pattern: "") }
    }
}

@Suite(.serialized) @MainActor struct LastlogClientTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")

    /// A client with two channel windows and no connection. #a holds a few lines.
    func makeOfflineClient(configure: (inout Config) -> Void = { _ in }) -> Client {
        let (client, _) = makeClient(port: 1, configure: configure)
        client.start(autoconnect: false)
        client.addLine(a, kind: .message, nick: "alice", prefix: "@", text: "hello world", bufferName: "#a")
        client.addLine(a, kind: .message, nick: "bob", text: "nothing to see", bufferName: "#a")
        client.addLine(a, kind: .join, text: "carol (c@host) has joined #a", bufferName: "#a")
        client.addLine(a, kind: .message, nick: "carol", text: "\u{02}Hello\u{02} again", bufferName: "#a")
        client.addLine(a, kind: .action, nick: "bob", text: "waves at alice", bufferName: "#a")
        client.addLine(b, kind: .message, nick: "dave", text: "hello from b", bufferName: "#b")
        client.focus(window(client, showing: a))
        return client
    }

    func window(_ client: Client, showing id: BufferID) -> Window {
        client.windows(containing: id).first!
    }

    /// The lines /lastlog printed in a window, as plain text.
    func output(_ window: Window) -> [String] {
        window.lines.elements.filter(\.isLastlog).map { line in
            switch line.kind {
            case .message, .action, .notice: return "\(line.nick ?? "") \(IRCFormatting.strip(line.text))"
            default: return "info \(IRCFormatting.strip(line.text))"
            }
        }
    }

    @Test func showsMatchingLinesInTheWindowOnly() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        let before = client.lines(a).count
        client.runCommandLine("/lastlog hello")
        #expect(output(window) == [
            "info Lastlog: 2 lines match \"hello\"",
            "alice hello world",
            "carol Hello again",
            "info End of lastlog",
        ])
        // Nothing is added to the channel itself, so it isn't logged or shown elsewhere.
        #expect(client.lines(a).count == before)
        let copies = window.lines.elements.filter { $0.isLastlog && $0.kind == .message }
        #expect(copies.allSatisfy { $0.matcher != nil })
        #expect(copies.first?.time == client.lines(a).first?.time)

        // A second search skips the first one's output.
        client.runCommandLine("/lastlog hello")
        #expect(output(window).filter { $0.hasPrefix("info Lastlog") }.last == "info Lastlog: 2 lines match \"hello\"")
    }

    @Test func nicksAndShownTextMatch() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        // alice's message (by nick), the action that mentions her.
        client.runCommandLine("/lastlog alice")
        #expect(output(window) == [
            "info Lastlog: 2 lines match \"alice\"",
            "alice hello world",
            "bob waves at alice",
        ] + ["info End of lastlog"])
        client.runCommandLine("/lastlog -clear -regexp ^<.?alice>")
        #expect(output(window) == [
            "info Lastlog: 1 line matches \"^<.?alice>\"",
            "alice hello world",
            "info End of lastlog",
        ])
        client.runCommandLine("/lastlog -clear has joined")
        #expect(output(window).dropFirst().first == "info carol (c@host) has joined #a")
    }

    @Test func optionsChangeWhatMatches() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        client.runCommandLine("/lastlog -case Hello")
        #expect(output(window).contains("carol Hello again"))
        #expect(!output(window).contains("alice hello world"))
        client.runCommandLine("/lastlog -clear -word hell")
        #expect(output(window) == ["info Lastlog: no lines match \"hell\""])
        client.runCommandLine("/lastlog -clear -count hello")
        #expect(output(window) == ["info Lastlog: 2 lines match \"hello\""])
    }

    @Test func countShowsTheLastMatches() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        client.runCommandLine("/lastlog hello 1")
        #expect(output(window) == [
            "info Lastlog: the last 1 of 2 lines that match \"hello\"",
            "carol Hello again",
            "info End of lastlog",
        ])
    }

    @Test func contextLinesAndSeparators() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        client.runCommandLine("/lastlog -after 1 hello")
        #expect(output(window) == [
            "info Lastlog: 2 lines match \"hello\"",
            "alice hello world",
            "bob nothing to see",
            "info --",
            "carol Hello again",
            "bob waves at alice",
            "info End of lastlog",
        ])
        // Only the matches are marked.
        let copies = window.lines.elements.filter { $0.isLastlog && $0.nick != nil }
        #expect(copies.map { $0.matcher != nil } == [true, false, true, false])

        // Overlapping context is shown once and runs join up.
        client.runCommandLine("/lastlog -clear -2 hello")
        #expect(output(window) == [
            "info Lastlog: 2 lines match \"hello\"",
            "alice hello world",
            "bob nothing to see",
            "info carol (c@host) has joined #a",
            "carol Hello again",
            "bob waves at alice",
            "info End of lastlog",
        ])
    }

    @Test func clearRemovesOnlyLastlogOutput() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        let original = window.lines.elements.map(\.seq)
        client.runCommandLine("/lastlog hello")
        client.runCommandLine("/lastlog alice")
        #expect(!output(window).isEmpty)
        client.runCommandLine("/lastlog -clear")
        #expect(output(window).isEmpty)
        #expect(window.lines.elements.map(\.seq) == original)
    }

    @Test func searchesAnotherWindow() {
        let client = makeOfflineClient()
        let status = client.statusWindow
        client.focus(status)
        let number = client.windowNumber(window(client, showing: a))
        client.runCommandLine("/lastlog -window \(number) hello")
        #expect(output(status) == [
            "info Lastlog: 2 lines match \"hello\" in window \(number)",
            "alice hello world",
            "carol Hello again",
            "info End of lastlog",
        ])
        // Copied into a window that doesn't show #a, they say where they came from.
        let copies = status.lines.elements.filter { $0.isLastlog && $0.nick != nil }
        #expect(copies.allSatisfy { $0.labelOverride == true })
        #expect(client.screen().contains { $0.contains("<@alice:#a> hello world") })

        client.runCommandLine("/lastlog -window nowhere hello")
        #expect(client.lines(.status).last?.text == "No window nowhere")
    }

    @Test func badInputIsReported() {
        let client = makeOfflineClient()
        client.runCommandLine("/lastlog")
        #expect(client.lines(a).last?.text.hasPrefix("Usage: /lastlog") == true)
        client.runCommandLine("/lastlog -regexp (oops")
        #expect(client.lines(a).last?.text.hasPrefix("Invalid regular expression (oops") == true)
        client.runCommandLine("/lastlog -nope x")
        #expect(client.lines(a).last?.text == "Unknown option -nope; see /help lastlog")
    }

    @Test func largeResultsNeedACountOrForce() {
        let client = makeOfflineClient()
        let window = window(client, showing: a)
        for i in 0...Client.lastlogMaximumLines {
            client.addLine(a, kind: .message, nick: "spam", text: "line \(i)", bufferName: "#a")
        }
        client.runCommandLine("/lastlog line")
        #expect(output(window).count == 1)
        #expect(output(window).first?.contains("1001 lines to show") == true)
        client.runCommandLine("/lastlog -clear line 5")
        #expect(output(window).count == 7)
        client.runCommandLine("/lastlog -clear -force line")
        #expect(output(window).count == Client.lastlogMaximumLines + 3)
    }

    @Test func outputFitsTheScrollback() {
        let client = makeOfflineClient { $0.ui.scrollbackLines = 20 }
        let window = window(client, showing: a)
        for i in 0..<45 {
            client.addLine(a, kind: .message, nick: "spam", text: "line \(i)", bufferName: "#a")
        }
        // The window holds lines 25 to 44; the header and footer take two of its 20 rows.
        client.runCommandLine("/lastlog line")
        let shown = output(window)
        #expect(shown.count == 20)
        #expect(shown.first == "info Lastlog: the last 18 of 20 lines that match \"line\"")
        #expect(shown.dropFirst().first == "spam line 27")
        #expect(shown.last == "info End of lastlog")
    }

    @Test func matchesAreMarkedOnScreen() {
        // A timestamp that contains the text: it is never searched or marked.
        let client = makeOfflineClient { $0.ui.timestampFormat = "[alice]" }
        let window = window(client, showing: a)
        func marked(_ line: Line) -> String {
            let row = LineLayout.rows(for: line, width: 80, labeled: false, casemapping: .rfc1459)[0]
            return String(row.filter { $0.style.background == Theme.searchMatch.background }.map(\.character))
        }
        client.runCommandLine("/lastlog world")
        let copy = window.lines.elements.first { $0.isLastlog && $0.nick == "alice" }!
        #expect(marked(copy) == "world")

        client.runCommandLine("/lastlog -clear alice")
        let copies = window.lines.elements.filter { $0.isLastlog && $0.nick != nil }
        #expect(copies.map(\.nick) == ["alice", "bob"])
        // The nick when it is what matched, the text when that is.
        #expect(copies.map(marked) == ["alice", "alice"])
        #expect(client.screen().contains { $0.hasPrefix("[alice] <@alice> hello world") })
    }

    @Test func completesOptions() {
        let client = makeOfflineClient()
        client.editor.setText("/lastlog -cl")
        #expect(client.completionCandidates(for: "-cl", atStart: false) == ["-clear"])
        #expect(client.completionCandidates(for: "-c", atStart: false) == ["-case", "-clear", "-count"])
    }
}
