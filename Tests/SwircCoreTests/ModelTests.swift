import Foundation
import IRCProtocol
import Testing
@testable import SwircCore

@Suite struct ModelTests {
    @Test func bufferPatternsMatchChannelsQueriesAndServers() throws {
        let channels = try #require(BufferPattern(parsing: "channel:libera/#swift*"))
        #expect(channels.matches(.channel(server: "libera", name: "#swift"), displayName: "#swift"))
        #expect(channels.matches(.channel(server: "libera", name: "#swift-lang"), displayName: "#Swift-Lang"))
        #expect(!channels.matches(.channel(server: "oftc", name: "#swift"), displayName: "#swift"))
        #expect(!channels.matches(.query(server: "libera", nick: "#swift"), displayName: "#swift"))

        let queries = try #require(BufferPattern(parsing: "query:*/*"))
        #expect(queries.matches(.query(server: "oftc", nick: "bob"), displayName: "bob"))
        #expect(!queries.matches(.channel(server: "oftc", name: "#a"), displayName: "#a"))

        let server = try #require(BufferPattern(parsing: "server:libera"))
        #expect(server.matches(.server("libera"), displayName: "libera"))
        #expect(BufferPattern(parsing: "status")?.matches(.status, displayName: "status") == true)
        #expect(BufferPattern(parsing: "nonsense") == nil)
        #expect(BufferPattern(parsing: "channel:/#a") == nil)
    }

    @Test func mergedWindowsContainMatchingBuffers() {
        let window = Window(id: 2, name: "chat", buffers: [], patterns: [BufferPattern(parsing: "channel:*/#a")!, BufferPattern(parsing: "query:x/*")!],
                            isStatus: false, capacity: 10)
        #expect(window.isMerged)
        #expect(window.contains(.channel(server: "x", name: "#a"), displayName: "#a"))
        #expect(window.contains(.channel(server: "y", name: "#a"), displayName: "#a"))
        #expect(window.contains(.query(server: "x", nick: "bob"), displayName: "bob"))
        #expect(!window.contains(.query(server: "y", nick: "bob"), displayName: "bob"))
        #expect(!window.contains(.status, displayName: "status"))

        let status = Window(id: 1, name: "status", buffers: [.status], patterns: [], isStatus: true, capacity: 10)
        #expect(status.contains(.server("x"), displayName: "x"))
        #expect(!status.contains(.channel(server: "x", name: "#a"), displayName: "#a"))
    }

    @Test func ringKeepsTheNewestElements() {
        var ring = Ring<Int>(capacity: 3)
        for i in 1...5 { ring.append(i) }
        #expect(ring.elements == [3, 4, 5])
        #expect(ring.last == 5)
        ring.removeAll()
        #expect(ring.isEmpty)
        ring.append(9)
        #expect(ring.elements == [9])

        // Partly filled, after a wrap, after removals and after resizing.
        var big = Ring<Int>(capacity: 1_000_000)
        for i in 1...4 { big.append(i) }
        #expect(big.elements == [1, 2, 3, 4] && big[0] == 1 && big.last == 4)
        var small = Ring<Int>(capacity: 4)
        for i in 1...10 { small.append(i) }
        #expect(small.elements == [7, 8, 9, 10])
        small.removeAll { $0 % 2 == 0 }
        #expect(small.elements == [7, 9])
        small.append(11)
        #expect(small.elements == [7, 9, 11])
        small.resize(to: 2)
        #expect(small.elements == [9, 11] && small.capacity == 2)
        small.append(12)
        #expect(small.elements == [11, 12])
        small.resize(to: 5)
        small.append(13)
        #expect(small.elements == [11, 12, 13])
    }

    @Test func channelListSortsAndFilters() {
        let list = ChannelListState()
        list.add(name: "#swift", users: 300, topic: "Swift \u{02}language\u{02}")
        list.add(name: "#rust", users: 900, topic: "Rust")
        list.add(name: "#Haskell", users: 50, topic: "Functional programming")
        list.add(name: "#tiny", users: 2, topic: "")
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#rust", "#swift", "#Haskell", "#tiny"])

        list.sort = .name
        list.markDirty()
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#Haskell", "#rust", "#swift", "#tiny"])

        list.filter = "LANGUAGE"
        list.markDirty()
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#swift"])

        list.filter = ""
        list.minUsers = 10
        list.maxUsers = 500
        list.markDirty()
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#Haskell", "#swift"])
    }

    @Test func highlightMatchesWholeWords() {
        #expect(Client.containsWord("hey bob: you there", "bob"))
        #expect(Client.containsWord("bob!", "bob"))
        #expect(Client.containsWord("ping @bob", "bob"))
        #expect(!Client.containsWord("bobby tables", "bob"))
        #expect(!Client.containsWord("thebob", "bob"))
    }

    @Test func joinMessagesPutKeyedChannelsFirstAndStayShort() {
        let messages = Client.joinMessages([("#a", nil), ("#b", "key"), ("#c", nil)])
        #expect(messages.count == 1)
        #expect(messages[0].params == ["#b,#a,#c", "key"])

        let many = (0..<100).map { ("#channel-number-\($0)", String?.none) }
        let batched = Client.joinMessages(many)
        #expect(batched.count > 1)
        #expect(batched.allSatisfy { $0.serialized.utf8.count <= 510 })
        #expect(batched.flatMap { $0.params[0].split(separator: ",") }.count == 100)
    }

    @Test @MainActor func logPathsAreSanitizedPerServerAndBuffer() throws {
        let writer = LogWriter(directory: "/logs", stripFormatting: true)
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let channel = try #require(writer.path(for: .channel(server: "libera", name: "#swift"), name: "#Swift", date: day))
        #expect(channel.hasPrefix("/logs/libera/#swift/"))
        #expect(channel.hasSuffix(".log"))
        #expect(writer.path(for: .server("libera"), name: "libera", date: day)?.hasPrefix("/logs/libera/@server/") == true)
        #expect(writer.path(for: .status, name: "status", date: day)?.hasPrefix("/logs/@status/") == true)
        #expect(writer.path(for: .channelList(server: "libera"), name: "list", date: day) == nil)
        let sneaky = try #require(writer.path(for: .query(server: "libera", nick: "../../etc"), name: "../../etc", date: day))
        #expect(!sneaky.contains("/../"))
        let controls = try #require(writer.path(for: .query(server: "libera", nick: "a\u{1B}b\u{9B}c"), name: "a\u{1B}b\u{9B}c", date: day))
        #expect(controls.hasPrefix("/logs/libera/a_b_c/"))
    }

    @Test @MainActor func logWriterKeepsFewFilesOpen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-lru-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let writer = LogWriter(directory: dir, stripFormatting: true, maxOpenFiles: 3)
        let day = Date()
        func write(_ n: Int, _ text: String) {
            let id = BufferID.query(server: "s", nick: "n\(n)")
            let line = Line(seq: n, time: day, timestamp: "", kind: .message, nick: "n\(n)", prefix: "", text: text,
                            highlight: false, own: false, source: id, label: "")
            writer.write(line, buffer: id, name: "n\(n)")
        }
        for n in 0..<10 {
            write(n, "first")
            #expect(writer.openFileCount <= 3)
        }
        write(0, "second") // reopened after it was closed
        #expect(writer.openFileCount <= 3)
        #expect(writer.nextError() == nil)
        writer.closeAll()
        for n in 0..<10 {
            let path = try #require(writer.path(for: .query(server: "s", nick: "n\(n)"), name: "n\(n)", date: day))
            let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
            let expected = n == 0 ? ["<n0> first", "<n0> second"] : ["<n\(n)> first"]
            #expect(lines.map { String($0.drop { $0 != "<" }) } == expected)
        }
    }

    @Test func logLinesCannotCarryTerminalEscapes() {
        let hostile = "hi\u{1B}]52;c;aGk=\u{07}\u{9B}2J\tx\u{7F}"
        let safe = LogWriter.terminalSafe(hostile, keepFormatting: false)
        #expect(safe == "hi\u{241B}]52;c;aGk=\u{2407}\u{FFFD}2J x\u{2421}")
        #expect(!safe.unicodeScalars.contains { $0.value < 0x20 || (0x7F..<0xA0).contains($0.value) })
        // mIRC formatting codes stay only when the log keeps formatting; SO is never one of them.
        #expect(LogWriter.terminalSafe("\u{02}bold\u{0F}\u{0E}", keepFormatting: true) == "\u{02}bold\u{0F}\u{240E}")
        #expect(LogWriter.terminalSafe("\u{02}bold\u{0F}", keepFormatting: false) == "\u{2402}bold\u{240F}")
        #expect(LogWriter.terminalSafe("plain text ünïcode", keepFormatting: false) == "plain text ünïcode")
    }

    @Test func pastedControlCharactersAreCleaned() {
        #expect(Client.cleanPastedLine("a\tb\u{1B}[31mc\u{02}d") == "a    b[31mc\u{02}d")
    }

    @Test func shortServerNames() {
        #expect(Client.shortName(for: "irc.libera.chat") == "libera")
        #expect(Client.shortName(for: "localhost") == "localhost")
        #expect(Client.shortName(for: "127.0.0.1") == "127.0.0.1")
    }
}

@Suite struct LayoutTests {
    func text(_ rows: [[StyledChar]]) -> [String] {
        rows.map { String($0.map(\.character)) }
    }

    @Test func wrapsAtSpacesAndIndentsUnderTheText() {
        let prefix = Array<StyledChar>(prefixText: "12:00 <bob> ")
        let body = Array<StyledChar>(prefixText: "one two three four five")
        #expect(text(LineLayout.wrap(prefix: prefix, body: body, width: 24)) == [
            "12:00 <bob> one two",
            "            three four",
            "            five",
        ])
    }

    @Test func keepsSpacesWhenARowEndsExactlyAtAWord() {
        // The row fills up exactly before a space: the next row must keep its own spaces.
        let prefix = Array<StyledChar>(prefixText: "-!- ")
        let body = Array<StyledChar>(prefixText: "alice [mask] has joined")
        #expect(text(LineLayout.wrap(prefix: prefix, body: body, width: 16)) == [
            "-!- alice [mask]",
            "    has joined",
        ])
        #expect(text(LineLayout.wrap(prefix: prefix, body: body, width: 15)) == [
            "-!- alice",
            "    [mask] has",
            "    joined",
        ])
    }

    @Test func hardBreaksLongWords() {
        let rows = LineLayout.wrap(prefix: [], body: Array<StyledChar>(prefixText: "abcdefghij"), width: 4)
        #expect(text(rows) == ["abcd", "efgh", "ij"])
    }
}

extension Array where Element == StyledChar {
    init(prefixText: String) {
        self.init()
        append(prefixText, .plain)
    }
}
