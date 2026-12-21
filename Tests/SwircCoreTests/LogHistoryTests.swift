import Foundation
import IRCProtocol
import IRCTestServer
import NIOCore
import RelayProtocol
@testable import RelayServer
import TerminalUI
import Testing
@testable import SwircCore

/// History past memory: log lines read back exactly as written, replayed into new buffers,
/// and history pages that go on into the log files.
@Suite(.serialized) @MainActor struct LogHistoryTests {
    let a = BufferID.channel(server: "test", name: "#a")

    func temporaryDirectory() -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-history-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes day files for a buffer: `days` maps a day to its lines, without newlines.
    func seed(_ folder: String, _ days: [String: [String]]) throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (day, lines) in days {
            try Data(lines.map { $0 + "\n" }.joined().utf8).write(to: URL(fileURLWithPath: "\(folder)/\(day).log"))
        }
    }

    func text(_ entry: LogReader.Entry) -> String { String(decoding: entry.bytes, as: UTF8.self) }

    /// `n` with leading zeros to `width` digits.
    func padded(_ n: Int, _ width: Int = 2) -> String {
        let digits = String(n)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    // MARK: Reading logs back

    /// Every line kind goes through LogWriter.format and back through the parser, with
    /// control characters that try to reach the terminal, with and without formatting.
    @Test func everyKindRoundTrips() {
        let time = Date(timeIntervalSince1970: 1_790_000_000.75)
        let day = LogWriter.day(time)
        let hostile = "a\u{1B}]52;c;SGVsbG8=\u{07}b \u{02}bold\u{02} \u{03}4red\u{0F} c\u{9B}31md\te\r\nf\u{7F} <x> -!- * -y- "
        for strip in [true, false] {
            let writer = LogWriter(directory: "/logs", stripFormatting: strip)
            let expectedText = LogWriter.terminalSafe(strip ? IRCFormatting.strip(hostile) : hostile, keepFormatting: !strip)
            for kind: LineKind in [.message, .action, .notice, .join, .part, .quit, .nick, .kick, .mode, .topic, .info, .error, .notify, .highlightCopy] {
                for nick in ["alice", "bob-", nil] {
                    let prefix = kind == .message && nick != nil ? "@" : ""
                    let line = Line(seq: 1, time: time, timestamp: "", kind: kind, nick: nick, prefix: prefix, text: hostile,
                                    highlight: false, own: false, source: .status, label: "")
                    let written = writer.format(line)
                    #expect(!written.contains("\n") && !written.contains("\r"))
                    let parsed = LogReader.parse(Array(written.utf8), day: day)
                    #expect(parsed.time == Date(timeIntervalSince1970: 1_790_000_000), "\(kind)")
                    #expect(parsed.text == expectedText, "\(kind) \(nick ?? "-")")
                    #expect(!parsed.text.unicodeScalars.contains { scalar in
                        let v = scalar.value
                        let control = v < 0x20 || (0x7F..<0xA0).contains(v)
                        return control && (strip || !LogWriter.formattingCodes.contains(v))
                    })
                    switch kind {
                    case .message, .action, .notice:
                        #expect(parsed.kind == kind)
                        #expect(parsed.nick == nick, "\(kind)")
                        #expect(parsed.prefix == prefix)
                    default:
                        #expect(parsed.kind == .info, "\(kind)")
                        #expect(parsed.nick == nil)
                    }
                }
            }
        }
        // Anything else reads as an info line at the start of the day.
        let odd = LogReader.parse(Array("not a log line".utf8), day: day)
        #expect(odd.kind == .info && odd.text == "not a log line")
        #expect(LogWriter.day(odd.time) == day && Client.formatTime(odd.time, format: "%H:%M:%S") == "00:00:00")
        // A server's own prefix symbols are known.
        let owner = LogReader.parse(Array("12:00:00 <~boss> hi".utf8), day: day, prefixes: Set("~@".utf8))
        #expect(owner.prefix == "~" && owner.nick == "boss")
    }

    /// Damaged or hostile log lines never trap: random bytes, cut lines, invalid UTF-8.
    @Test func parserSurvivesGarbage() {
        var rng = SplitMix64(seed: 5)
        let pieces: [[UInt8]] = [Array("12:00:00 ".utf8), Array("<".utf8), Array("> ".utf8), Array("* ".utf8), Array("-".utf8),
                                 Array("- ".utf8), Array("-!- ".utf8), Array("@+~".utf8), [0xFF, 0xFE, 0xC3], [0x1B, 0x9B, 0x00],
                                 Array("99:99:99 ".utf8), Array("bob".utf8), Array(" ".utf8)]
        for _ in 0..<5000 {
            var bytes: [UInt8] = []
            for _ in 0..<Int(rng.next() % 6) { bytes += pieces.pick(&rng) }
            if rng.next() % 3 == 0 { bytes += (0..<Int(rng.next() % 12)).map { _ in UInt8(truncatingIfNeeded: rng.next()) } }
            let parsed = LogReader.parse(bytes, day: rng.next() % 2 == 0 ? "2020-02-30" : "garbage")
            #expect(parsed.nick?.isEmpty != true)
        }
    }

    @Test func readsBackwardsAcrossDaysAndChunks() throws {
        let folder = temporaryDirectory() + "/test/#a"
        defer { try? FileManager.default.removeItem(atPath: (folder as NSString).deletingLastPathComponent) }
        // Long enough that reading it takes several chunks.
        let big = (1...3000).map { "10:\(padded($0 / 60 % 60)):\(padded($0 % 60)) <bob> line \(padded($0, 4)) of a fairly long day" }
        try seed(folder, ["2020-01-01": ["09:00:00 -!- first ever"], "2020-01-02": big, "2020-01-03": ["11:00:00 <bob> newest"]])
        try Data("not a log".utf8).write(to: URL(fileURLWithPath: folder + "/notes.txt"))
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: folder + "/2020-01-04.log.bak"))
        #expect(LogReader.days(in: folder) == ["2020-01-01", "2020-01-02", "2020-01-03"])

        var page = LogReader.read(folder: folder, before: nil, limit: 2500)
        #expect(page.more)
        #expect(page.entries.map(text) == Array(big.suffix(2499)) + ["11:00:00 <bob> newest"])
        #expect(page.entries.last?.position == LogPosition(folder: folder, day: "2020-01-03", offset: 0))
        let firstOffset = big.prefix(501).reduce(0) { $0 + $1.utf8.count + 1 }
        #expect(page.entries.first?.position == LogPosition(folder: folder, day: "2020-01-02", offset: firstOffset))

        // A cursor reads on from there, across into the day before.
        let cursor = try #require(page.entries.first?.position.cursor)
        #expect(cursor == "log:2020-01-02:\(firstOffset)")
        let position = try #require(LogPosition(cursor: cursor, folder: folder))
        page = LogReader.read(folder: folder, before: position, limit: 1000)
        #expect(!page.more)
        #expect(page.entries.map(text) == ["09:00:00 -!- first ever"] + Array(big.prefix(501)))

        for bad in ["log:2020-01-02", "log:../../etc:1", "log:2020-01-02:-1", "log:2020-01-02:x", "file:2020-01-02:1",
                    "log:2020-1-02:1", "log:2020-01-02:1234567890123456789", "log:2020-01-02:1:2", ""] {
            #expect(LogPosition(cursor: bad, folder: folder) == nil, "\(bad)")
        }
        #expect(LogReader.read(folder: folder + "/missing", before: nil, limit: 5).entries.isEmpty)
    }

    // MARK: Replay

    func makeLoggingClient(port: Int, logs: String, configure: (inout Config) -> Void = { _ in }) -> (Client, TerminalCapture) {
        makeClient(port: port, channels: ["#a"]) { config in
            config.logging.enabled = true
            config.logging.directory = logs
            configure(&config)
        }
    }

    @Test func newBuffersStartWithTheirNewestLoggedLines() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        try seed(logs + "/test/#a", [
            "2020-01-01": ["23:59:59 <bob> too old to replay"],
            "2020-01-02": ["10:00:00 <@bob> me: are you there?", "10:00:01 * me waves", "10:00:02 -!- carol has joined #a"],
        ])
        let (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 3 }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })

        let lines = client.lines(a)
        let replayed = lines.filter(\.replayed)
        #expect(replayed.map(\.text) == ["me: are you there?", "waves", "carol has joined #a"])
        #expect(lines.prefix(3).allSatisfy { $0.replayed })
        let ask = replayed[0], wave = replayed[1], join = replayed[2]
        #expect(ask.kind == .message && ask.nick == "bob" && ask.prefix == "@")
        #expect(ask.highlight && !ask.own && ask.level == .highlight)
        #expect(wave.kind == .action && wave.own && !wave.highlight && wave.level == .none)
        #expect(join.kind == .info && join.level == .events)
        #expect(Client.formatTime(ask.time, format: "%Y-%m-%d %H:%M:%S") == "2020-01-02 10:00:00")
        #expect(ask.logPosition == LogPosition(folder: logs + "/test/#a", day: "2020-01-02", offset: 0))

        // They are read; only what arrived live counts as unread.
        let buffer = try #require(client.buffers[a])
        #expect(buffer.readSeq >= join.seq)
        #expect(buffer.readTime != nil)
        // The window shows them, dimmed.
        let window = try #require(client.windows(containing: a).first)
        #expect(window.lines.elements.filter(\.replayed).count == 3)
        let rows = LineLayout.rows(for: ask, width: 80, labeled: false, casemapping: .rfc1459)
        #expect(rows.joined().allSatisfy { $0.style.foreground == Theme.dim.foreground && !$0.style.attributes.contains(.bold) })
        let live = try #require(lines.last { !$0.replayed })
        #expect(LineLayout.rows(for: live, width: 80, labeled: false, casemapping: .rfc1459).joined()
            .contains { $0.style.foreground != Theme.dim.foreground })
        // Live lines are logged with their place in the file, and are not replayed again.
        #expect(live.logPosition?.day == LogWriter.day(live.time))
        #expect(!buffer.lines.elements.contains { $0.text == "too old to replay" })
    }

    @Test func noReplayWithoutLogs() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        try seed(logs + "/test/#a", ["2020-01-02": ["10:00:00 <bob> hello"]])

        // Off for this server.
        var (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.servers[0].log = false }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        #expect(!client.lines(a).contains { $0.replayed })
        await client.shutdown()

        // Turned off with backfill_lines = 0.
        (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 0 }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        #expect(!client.lines(a).contains { $0.replayed })
        await client.shutdown()
    }

    // MARK: History pages

    @Test func historyPagesGoOnIntoTheLogs() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        let older = (1...30).map { "08:00:\(padded($0)) <bob> day one \(padded($0))" }
        let newer = (1...30).map { "09:00:\(padded($0)) <bob> day two \(padded($0))" }
        try seed(logs + "/test/#a", ["2020-01-01": older, "2020-01-02": newer])
        let (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 5 }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        let buffer = try #require(client.buffers[a])
        let inMemory = buffer.lines.elements.map(\.text)
        #expect(inMemory.prefix(5) == ["day two 26", "day two 27", "day two 28", "day two 29", "day two 30"])
        let fromLogs = older.map { String($0.dropFirst(15)) } + newer.prefix(25).map { String($0.dropFirst(15)) }

        // Everything in one page: the logs' older lines, then memory's.
        var page = try client.relayHistory(bid: buffer.bid, before: nil, limit: 500).get()
        #expect(page.lines.map(\.text) == fromLogs + inMemory)
        #expect(!page.more && page.cursor == nil)
        #expect(page.lines.prefix(55).allSatisfy { $0.id == nil && !$0.replayed })
        #expect(page.lines[55].id == buffer.lines[0].seq && page.lines[55].replayed)

        // A page at a time, going on with each page's cursor.
        var collected: [String] = []
        var before: RelayHistoryStart?
        repeat {
            page = try client.relayHistory(bid: buffer.bid, before: before, limit: 20).get()
            collected = page.lines.map(\.text) + collected
            if let cursor = page.cursor {
                before = .cursor(cursor)
            } else if page.more, let id = page.lines.first?.id {
                before = .line(id)
            }
            #expect(page.lines.count <= 20)
        } while page.more
        #expect(collected == fromLogs + inMemory)

        // A page memory fills exactly still says the logs have more; the next one starts there.
        page = try client.relayHistory(bid: buffer.bid, before: nil, limit: inMemory.count).get()
        #expect(page.lines.map(\.text) == inMemory && page.more && page.cursor == nil)
        page = try client.relayHistory(bid: buffer.bid, before: .line(buffer.lines[0].seq), limit: 2).get()
        #expect(page.lines.map(\.text) == ["day two 24", "day two 25"] && page.cursor != nil)

        // A line older than everything in memory, whose place in the logs is gone: no more.
        buffer.droppedThroughSeq = buffer.lines[0].seq - 1
        page = try client.relayHistory(bid: buffer.bid, before: .line(buffer.droppedThroughSeq), limit: 10).get()
        #expect(page.lines.isEmpty && !page.more)

        #expect(throws: RelayRequestError.self) {
            try client.relayHistory(bid: buffer.bid, before: .cursor("log:../../x:0"), limit: 10).get()
        }
    }

    /// The same over the relay: log lines carry "source":"log" and no id, and the cursor is a
    /// string front-ends pass back.
    @Test func historyOverTheRelay() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        try seed(logs + "/test/#a", ["2020-01-02": (1...6).map { "09:00:0\($0) <bob> old \($0)" }])
        let (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 2 }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        let bid = try #require(client.buffers[a]?.bid)
        let path = "/tmp/sh-" + UUID().uuidString.prefix(8).lowercased() + "/r.sock"
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let token = "test-token-0123456789abcdef"
        let relay = RelayServer(settings: RelaySettings(name: "test", socketPath: path, tokens: [.init(name: "web", value: token)]),
                                host: client)
        try await relay.start()
        client.relayServers.append(relay)
        defer { await relay.stop(reason: "done") }

        let web = try await RelayTestClient.connect(path: path)
        defer { await web.close() }
        _ = await web.message()
        web.send(#"{"id":1,"type":"auth","token":"\#(token)","client":{"name":"t","version":"1"}}"#)
        _ = await web.response(to: 1)
        web.send(#"{"id":2,"type":"sync","lines":0}"#)
        _ = await web.messages(through: 2)

        let ringCount = try #require(client.buffers[a]?.lines.count)
        web.send(#"{"id":3,"type":"history","bid":\#(bid),"limit":\#(ringCount + 2)}"#)
        let first = try #require(await web.response(to: 3))
        guard case .array(let lines)? = first["lines"], case .string(let cursor)? = first["cursor"] else {
            Issue.record("no lines or cursor in \(first)")
            return
        }
        #expect(first["more"] == .bool(true))
        #expect(lines[0]["source"] == .string("log") && lines[0]["id"] == nil && lines[0]["text"] == .string("old 3"))
        #expect(lines[2]["replayed"] == .bool(true) && lines[2]["source"] == nil && lines[2]["text"] == .string("old 5"))
        #expect(lines.last?["replayed"] == nil)

        web.send(#"{"id":4,"type":"history","bid":\#(bid),"before":"\#(cursor)","limit":10}"#)
        let second = try #require(await web.response(to: 4))
        guard case .array(let got)? = second["lines"], got.count == 2 else {
            Issue.record("expected two lines in \(second)")
            return
        }
        var expected: [JSONValue] = []
        for n in 1...2 {
            let fields: [String: JSONValue] = [
                "source": .string("log"), "bid": .int(bid), "time": got[n - 1]["time"] ?? .null,
                "kind": .string("message"), "nick": .string("bob"), "text": .string("old \(n)"),
                "highlight": .bool(false), "own": .bool(false), "level": .string("messages"),
            ]
            expected.append(.object(fields))
        }
        #expect(second["lines"] == .array(expected))
        #expect(second["more"] == .bool(false) && second["cursor"] == nil)

        web.send(#"{"id":5,"type":"history","bid":\#(bid),"before":"log:/etc/passwd:0"}"#)
        #expect(await web.response(to: 5)?["error"]?["code"] == .string("bad_request"))
        web.send(#"{"id":6,"type":"history","bid":\#(bid),"before":true}"#)
        #expect(await web.response(to: 6)?["error"]?["code"] == .string("bad_request"))
    }

    /// Lines dated another day than the one they arrived on (a bouncer's backlog, a clock off
    /// around midnight, a time tag far in the future) go in the file of the day they arrived,
    /// with their date, so the files stay in arrival order and history neither repeats lines
    /// still in memory nor skips any.
    @Test func linesFromAnotherDayKeepHistoryInOrder() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        let folder = logs + "/test/#a"
        let arrival = Date()
        let today = LogWriter.day(arrival)
        let yesterday = LogWriter.day(arrival.addingTimeInterval(-86_400))
        try seed(folder, [yesterday: ["22:00:00 <bob> y1", "22:00:01 <bob> y2"], today: ["00:00:00 <bob> t1"]])
        let (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 1 }
        defer { await client.shutdown() }
        client.environment.now = { arrival }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        #expect(client.lines(a).first?.text == "t1")

        // Backlog from last night, then a time tag from far in the future, then a live line.
        let lastNight = try #require(Calendar.current.date(from: DateComponents(
            year: Int(yesterday.prefix(4)), month: Int(yesterday.dropFirst(5).prefix(2)),
            day: Int(yesterday.suffix(2)), hour: 23, minute: 59, second: 58)))
        let farFuture = try #require(Calendar.current.date(from: DateComponents(year: 9999, month: 12, day: 31, hour: 12)))
        client.addLine(a, kind: .message, nick: "bob", text: "late", time: lastNight)
        client.addLine(a, kind: .message, nick: "bob", text: "from the future", time: farFuture)
        client.addLine(a, kind: .message, nick: "bob", text: "live", time: arrival)

        #expect(LogReader.days(in: folder) == [yesterday, today])
        let written = try String(contentsOfFile: "\(folder)/\(today).log", encoding: .utf8)
        #expect(written.contains("\n\(yesterday) 23:59:58 <bob> late\n"))
        #expect(written.contains("\n9999-12-31 12:00:00 <bob> from the future\n"))
        let late = try #require(LogReader.read(folder: folder, before: nil, limit: 3).entries.first)
        #expect(LogReader.parse(late.bytes, day: late.position.day).time == lastNight)

        // Memory holds t1 (replayed), the join lines, then the three new lines; the logs before
        // it are yesterday's, each once.
        let buffer = try #require(client.buffers[a])
        let expected = ["y1", "y2"] + buffer.lines.elements.map(\.text)
        #expect(expected.filter { $0 == "late" }.count == 1)
        var page = try client.relayHistory(bid: buffer.bid, before: nil, limit: 500).get()
        #expect(page.lines.map(\.text) == expected && !page.more)
        var collected: [String] = []
        var before: RelayHistoryStart?
        repeat {
            page = try client.relayHistory(bid: buffer.bid, before: before, limit: 2).get()
            collected = page.lines.map(\.text) + collected
            if let cursor = page.cursor {
                before = .cursor(cursor)
            } else if page.more, let id = page.lines.first?.id {
                before = .line(id)
            }
        } while page.more
        #expect(collected == expected)

        // After a restart, replay brings them back in the order they arrived, with their dates.
        await client.shutdown()
        let (again, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 50 }
        defer { await again.shutdown() }
        again.environment.now = { arrival }
        again.start()
        #expect(await eventually { again.servers["test"]?.channel("#a")?.joined == true })
        let replayed = again.lines(a).filter(\.replayed)
        #expect(replayed.map(\.text).filter { ["y2", "t1", "late", "from the future", "live"].contains($0) }
            == ["y2", "t1", "late", "from the future", "live"])
        #expect(replayed.first { $0.text == "late" }?.time == lastNight)
    }

    /// A query renamed by a nick change keeps its lines, but they are in the old nick's logs,
    /// so history stops at memory rather than read another conversation's file.
    @Test func renamedQueriesStopAtMemory() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        try seed(logs + "/test/carol", ["2020-01-02": ["09:00:00 <carol> earlier", "09:00:01 <me> reply"]])
        try seed(logs + "/test/carol_", ["2020-01-02": ["09:00:00 <carol_> someone else"]])
        let (client, _) = makeLoggingClient(port: server.port, logs: logs) { $0.logging.backfillLines = 1 }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })

        let carol = await Peer.connect(nick: "carol", server: server)
        defer { carol.connection.disconnect() }
        // Sharing a channel, so the nick change reaches swirc.
        carol.send("JOIN #a")
        #expect(await eventually { client.servers["test"]?.channel("#a")?.members["carol"] != nil })
        carol.send("PRIVMSG me :hi again")
        let query = BufferID.query(server: "test", nick: "carol")
        #expect(await eventually { client.lines(query).contains { $0.text == "hi again" } })
        #expect(client.lines(query).map(\.text) == ["reply", "hi again"])
        let bid = try #require(client.buffers[query]?.bid)
        var page = try client.relayHistory(bid: bid, before: nil, limit: 10).get()
        #expect(page.lines.map(\.text) == ["earlier", "reply", "hi again"])

        carol.send("NICK carol_")
        let renamed = BufferID.query(server: "test", nick: "carol_")
        #expect(await eventually { client.buffers[renamed] != nil })
        page = try client.relayHistory(bid: bid, before: nil, limit: 10).get()
        #expect(page.lines.map(\.text) == client.lines(renamed).map(\.text))
        #expect(page.lines.first?.text == "reply" && !page.more)
    }

    /// Replayed lines reach front-ends as events after their buffer, already read, and the
    /// events still add up to a fresh snapshot.
    @Test func replayKeepsEventsAndStateInStep() throws {
        let logs = temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: logs) }
        try seed(logs + "/@status", ["2020-01-02": ["09:00:00 -!- swirc 0.1.0. Type /help"]])
        try seed(logs + "/test/#a", ["2020-01-02": ["09:00:00 <bob> one", "09:00:01 <bob> me: two"]])
        try seed(logs + "/test/bob", ["2020-01-02": ["09:00:00 <bob> psst"]])
        let (client, _) = makeLoggingClient(port: 1, logs: logs)
        let recorder = EventRecorder()
        client.addCoreObserver { recorder.events.append($0) }
        let start = client.coreSnapshot()
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        for raw in [":me!me@h JOIN #a", ":bob!b@h PRIVMSG #a :three", ":bob!b@h PRIVMSG me :live"] {
            client.handle(try #require(IRCMessage(parsing: raw)), server: server)
        }
        client.flushCoreEvents()
        expectEventsMatch(start, recorder.events, client.coreSnapshot())

        let end = client.coreSnapshot()
        let bidA = try #require(client.buffers[a]?.bid)
        let sent = end.lines[bidA] ?? []
        #expect(sent.prefix(2).map(\.text) == ["one", "me: two"])
        #expect(sent.prefix(2).allSatisfy { $0.replayed } && !sent.dropFirst(2).contains { $0.replayed })
        let read = try #require(end.buffers.first { $0.bid == bidA }?.read.line)
        #expect(sent.prefix(2).allSatisfy { ($0.id ?? .max) <= read })
        let query = try #require(client.buffers[.query(server: "test", nick: "bob")])
        #expect(query.unread.highlights == 1)
    }
}
