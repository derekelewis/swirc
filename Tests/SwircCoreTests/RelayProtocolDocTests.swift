import Foundation
import IRCProtocol
import RelayProtocol
@testable import RelayServer
import Testing
@testable import SwircCore

/// docs/relay-protocol.md is what front-end authors read, so each of its JSON examples is
/// checked here and the doc cannot drift from the code. An example is a `json` block after an
/// `<!-- example: name -->` line, one message per line. In an exchange, a message with an
/// `id` and no `re` is a request, sent to a live relay as written; every other line is a
/// message swirc must send next, byte for byte. Behind the relay is `DocHost`, with the
/// buffers, lines and answers the doc shows, so these tests pin the wire format and the
/// session's order of messages; the core's behavior is tested elsewhere. An `object-` example
/// holds one object, checked against the encoder.
@Suite(.serialized) @MainActor struct RelayProtocolDocTests {
    struct Example {
        let name: String
        /// The line of the doc it starts on.
        let line: Int
        let messages: [String]
    }

    /// How an exchange starts before its first line.
    enum Start {
        /// The example begins with hello.
        case connect
        /// Logged in already; the example begins with sync.
        case login
        /// Logged in and synced with this request (id 2).
        case sync(String)
    }

    enum Trigger {
        case none
        /// Events the host sends once the example's front-end is live.
        case events([Relay.Event])
        /// The relay stops, as when swirc quits; the connection must then close with 1001.
        case stop
    }

    struct Exchange {
        var start: Start = .sync(#"{"id":2,"type":"sync"}"#)
        var trigger: Trigger = .none
        /// What the host must have been asked, in order, as `DocHost` records it.
        var calls: [String] = []
    }

    /// The exchanges by name, for running each as its own test case.
    nonisolated static let exchangeNames = [
        "session", "reconnect", "shutdown", "input", "input-refused", "input-window", "history", "read-mark", "members", "buffer-open",
        "buffer-close", "list-query", "complete", "presence", "ping", "error", "line", "line-spans", "buffer", "buffer-read",
        "member", "server", "windows", "list-progress", "presence-event", "notification",
    ]

    static let token = "pZ3x8Wq1Lr7vK2mN9sT4bY6cD0fH5jG8"
    /// The client id the doc shows; the real one is swapped for it.
    static let docClientID = 7

    static let exchanges: [String: Exchange] = [
        "session": Exchange(start: .connect),
        "reconnect": Exchange(start: .login),
        "shutdown": Exchange(trigger: .stop),
        "input": Exchange(calls: [#"input 12 "hello everyone" literal:false"#]),
        "input-refused": Exchange(calls: [#"input 12 "/window goto 3" literal:false"#]),
        "input-window": Exchange(calls: [#"input 12 window:2 "/window add query:*/*" literal:false"#]),
        "history": Exchange(calls: ["history 12 line:40232 limit:3", "history 12 cursor:log:2026-12-20:18342 limit:3"]),
        "read-mark": Exchange(calls: ["read.mark 12 40233"]),
        "members": Exchange(calls: ["members 12"]),
        "buffer-open": Exchange(calls: ["buffer.open libera alice"]),
        "buffer-close": Exchange(calls: ["buffer.close 15"]),
        "list-query": Exchange(calls: ["list.query libera filter:swift min:10 max:- sort:users offset:0 limit:2"]),
        "complete": Exchange(calls: [#"complete 12 "al" cursor:2"#]),
        "presence": Exchange(calls: ["presence swirc-web visible:true focused:12 idle:4"]),
        "ping": Exchange(),
        "error": Exchange(calls: ["history 99 line:- limit:100"]),
        "line": Exchange(trigger: .events([.line(Doc.buildQuestion)])),
        "line-spans": Exchange(start: .sync(#"{"id":2,"type":"sync","text":["spans","plain"]}"#),
                               trigger: .events([.line(Doc.buildQuestion)])),
        "buffer": Exchange(trigger: .events([.buffer(Doc.newTopic), .bufferClosed(bid: 15)])),
        "buffer-read": Exchange(trigger: .events([
            .bufferRead(bid: 12, read: Relay.ReadMarker(line: 40236, time: Doc.time("2026-12-21T06:00:00.000Z")),
                        unread: Relay.Unread()),
        ])),
        "member": Exchange(trigger: .events([
            .membersAdded(bid: 12, [Relay.Member(nick: "bob", prefixes: "", user: "bob", host: "198.51.100.4", account: nil, away: false)]),
            .membersChanged(bid: 12, [Relay.Member(nick: "bob", prefixes: "+", user: "bob", host: "198.51.100.4", account: nil, away: false)]),
            .membersRemoved(bid: 12, nicks: ["carol"]),
            .members(bid: 12, [
                Doc.members[0],
                Relay.Member(nick: "bob", prefixes: "+", user: "bob", host: "198.51.100.4", account: nil, away: false),
                Relay.Member(nick: "dave", prefixes: "", user: "dave", host: "192.0.2.44", account: nil, away: false),
                Doc.members[2],
            ]),
        ])),
        "server": Exchange(trigger: .events([.server(Doc.waiting), .serverRemoved(name: "oftc")])),
        "windows": Exchange(trigger: .events([.windows(Doc.windows + [
            Relay.WindowDef(wid: 3, number: 3, name: "chat", status: false, buffers: [15], patterns: ["query:*/*"], target: 15),
        ])])),
        "list-progress": Exchange(trigger: .events([
            .listProgress(server: "libera", Relay.ListProgress(count: 1200, receiving: true)),
            .listProgress(server: "libera", Relay.ListProgress(count: 2450, receiving: false)),
        ])),
        "presence-event": Exchange(trigger: .events([.presence(Relay.Presence(
            present: false, tui: .init(focused: false, lastInputAgo: 2400),
            clients: [.init(clientId: docClientID, name: "swirc-web", visible: false, focused: nil, lastInputAgo: 560)]))])),
        "notification": Exchange(trigger: .events([
            .notification(Relay.Notification(reason: .highlight, line: 40235, bid: 12, key: "channel:libera/#swift",
                                              title: "bob in #swift", body: "derek: did the build pass?", present: true,
                                              presence: Doc.idleInTmux(2400))),
            .notification(Relay.Notification(reason: .notify, server: "libera", nick: "alice", title: "alice is online",
                                              body: "on libera", present: true, presence: Doc.idleInTmux(2410))),
        ])),
    ]

    /// Each object example, as the encoder writes it.
    static func objects() -> [String: String] {
        func encode(_ write: (inout JSONWriter) -> Void) -> String {
            var json = JSONWriter()
            write(&json)
            return json.output
        }
        let span = IRCFormatting.parse("\u{02}\u{1D}\u{1F}\u{1E}\u{11}\u{16}\u{04}ff0000,ff8800warning")
        return [
            "object-server": encode { Wire.write(Doc.server, as: nil, to: &$0) },
            "object-buffer": encode { Wire.write(Doc.channel, as: nil, to: &$0) },
            "object-line": encode { Wire.write(Doc.channelLines[3], as: nil, forms: .text, to: &$0) },
            "object-span": encode { json in for run in span { Wire.write(run, to: &json) } },
            "object-member": encode {
                Wire.write(Relay.Member(nick: "alice", prefixes: "@+", user: "alice", host: "example.org", account: "alice",
                                        away: false), to: &$0)
            },
            "object-window": encode {
                Wire.write(Relay.WindowDef(wid: 2, number: 2, name: "chat", status: false, buffers: [12, 15],
                                           patterns: ["channel:libera/#swift*", "query:*/*"], target: 12), as: nil, to: &$0)
            },
        ]
    }

    // MARK: Reading the doc

    static func docPath() -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/relay-protocol.md").path
    }

    /// Every example in the doc, and how many `json` blocks it has in all.
    static func examples() throws -> (examples: [Example], jsonBlocks: Int) {
        let lines = try String(contentsOfFile: docPath(), encoding: .utf8).components(separatedBy: "\n")
        var examples: [Example] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("<!-- example: "), line.hasSuffix(" -->"), index + 1 < lines.count, lines[index + 1] == "```json" {
                let name = String(line.dropFirst("<!-- example: ".count).dropLast(" -->".count))
                var messages: [String] = []
                var end = index + 2
                while end < lines.count, lines[end] != "```" {
                    messages.append(lines[end])
                    end += 1
                }
                examples.append(Example(name: name, line: index + 1, messages: messages))
                index = end
            }
            index += 1
        }
        return (examples, lines.count { $0 == "```json" })
    }

    // MARK: Tests

    /// Every `json` block is a named example, each name once, and each name is checked here.
    @Test func everyExampleIsChecked() throws {
        let (examples, blocks) = try Self.examples()
        #expect(examples.count == blocks)
        let names = examples.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(Set(names) == Set(Self.exchanges.keys).union(Self.objects().keys))
        #expect(Set(Self.exchangeNames) == Set(Self.exchanges.keys) && Self.exchangeNames.count == Self.exchanges.count)
        for example in examples {
            #expect(!example.messages.isEmpty, "\(example.name)")
            for message in example.messages {
                #expect(JSONValue.parse(message) != nil, "\(example.name), line \(example.line): \(message)")
            }
        }
    }

    @Test func objectsAreWhatTheEncoderWrites() throws {
        let objects = Self.objects()
        for example in try Self.examples().examples {
            guard let expected = objects[example.name] else { continue }
            #expect(example.messages == [expected], "\(example.name), line \(example.line)")
        }
    }

    @Test(arguments: exchangeNames)
    func exchangeHappensAsShown(_ name: String) async throws {
        let examples = try Self.examples().examples
        let example = try #require(examples.first(where: { $0.name == name }))
        let exchange = try #require(Self.exchanges[name])
        let host = DocHost()
        let directory = "/tmp/sd-" + UUID().uuidString.prefix(8).lowercased()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var settings = RelaySettings(name: "local", socketPath: directory + "/r.sock",
                                     tokens: [.init(name: "web", value: Self.token)])
        settings.closeTimeout = .milliseconds(300)
        let relay = RelayServer(settings: settings, host: host)
        try await relay.start()
        let web = try await RelayTestClient.connect(path: directory + "/r.sock")
        defer { await web.close() }

        // The real client id, once known, is shown as the doc's.
        var clientID: Int?
        func normalized(_ text: String) -> String {
            guard let clientID, clientID != Self.docClientID else { return text }
            return text.replacingOccurrences(of: "\"clientId\":\(clientID),", with: "\"clientId\":\(Self.docClientID),")
                .replacingOccurrences(of: "\"clientId\":\(clientID)}", with: "\"clientId\":\(Self.docClientID)}")
        }
        func learnClientID(_ text: String) {
            if case .int(let id)? = JSONValue.parse(text)?["clientId"], JSONValue.parse(text)?["re"] == .int(1) { clientID = id }
        }
        /// Reads up to and including the response to request `id`.
        func skip(through id: Int) async throws {
            while true {
                let text = try #require(await web.text(), "no response to \(id) before \(name)")
                learnClientID(text)
                if JSONValue.parse(text)?["re"] == .int(id) {
                    #expect(JSONValue.parse(text)?["ok"] == .bool(true), "\(text)")
                    return
                }
            }
        }

        switch exchange.start {
        case .connect:
            break
        case .login, .sync:
            _ = try #require(await web.text())
            web.send(#"{"id":1,"type":"auth","token":"\#(Self.token)","client":{"name":"swirc-web","version":"0.1.0"}}"#)
            try await skip(through: 1)
            if case .sync(let request) = exchange.start {
                web.send(request)
                try await skip(through: 2)
            }
        }
        var stopping: Task<Void, Never>?
        switch exchange.trigger {
        case .none: break
        case .events(let events): for event in events { host.emit(event) }
        case .stop: stopping = Task { await relay.stop(reason: "swirc is quitting") }
        }

        for (offset, message) in example.messages.enumerated() {
            let where_ = "\(name), line \(example.line + 2 + offset)"
            let parsed = try #require(JSONValue.parse(message), "\(where_)")
            if parsed["id"] != nil, parsed["re"] == nil {
                web.send(message)
                continue
            }
            guard let text = await web.text() else {
                Issue.record("\(where_): nothing came, expected \(message)")
                break
            }
            learnClientID(text)
            guard normalized(text) == message else {
                Issue.record("\(where_): swirc sent\n\(normalized(text))\nand the doc says\n\(message)")
                break
            }
        }
        #expect(host.calls == exchange.calls)
        if let stopping {
            #expect(await web.closeCode() == RelayCloseCode.goingAway.rawValue)
            await stopping.value
        } else {
            // And nothing the doc leaves out.
            let extra = await web.text(timeout: .milliseconds(100))
            #expect(extra == nil, "\(name): swirc also sent \(extra ?? "")")
        }
        await web.close()
        await relay.stop(reason: "done")
    }
}

// MARK: The state the doc shows

/// The servers, buffers, lines and members the doc's examples show.
@MainActor enum Doc {
    /// A time on the wire, such as `2026-12-21T05:57:04.512Z`. A tenth of a millisecond more,
    /// so that rounding down to milliseconds gives the same text back.
    static func time(_ text: String) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let digits = text.split { !$0.isNumber }.map { Int($0)! }
        let date = calendar.date(from: DateComponents(year: digits[0], month: digits[1], day: digits[2],
                                                      hour: digits[3], minute: digits[4], second: digits[5]))!
        return date.addingTimeInterval(Double(digits[6]) / 1000 + 0.0001)
    }

    static let isupport = Relay.ISupport(casemapping: "rfc1459", prefix: [["o", "@"], ["v", "+"]], chantypes: "#&")
    static let server = Relay.Server(name: "libera", network: "Libera.Chat", status: .connected, nick: "derek", away: false,
                                     account: "derek", secure: true, lagMs: 42, userModes: "iw", reconnectAt: nil,
                                     isupport: isupport)
    static let waiting = Relay.Server(name: "libera", network: "Libera.Chat", status: .waiting, nick: "derek", away: false,
                                      account: nil, secure: true, lagMs: nil, userModes: "",
                                      reconnectAt: time("2026-12-21T06:05:30.000Z"), isupport: isupport)
    static let windows = [
        Relay.WindowDef(wid: 1, number: 1, name: "status", status: true, buffers: [1, 2], patterns: [], target: nil),
        Relay.WindowDef(wid: 2, number: 2, name: nil, status: false, buffers: [12], patterns: [], target: 12),
    ]
    static let presence = Relay.Presence(present: true, tui: .init(focused: true, lastInputAgo: 12), clients: [])

    static func idleInTmux(_ seconds: Int) -> Relay.Presence {
        Relay.Presence(present: true, tui: .init(focused: true, lastInputAgo: seconds), clients: [])
    }

    static let status = Relay.Buffer(bid: 1, key: "status", kind: .status, server: nil, name: "status",
                                     read: Relay.ReadMarker(line: 40100, time: time("2026-12-21T05:00:00.000Z")),
                                     lastLine: 40100)
    static let serverBuffer = Relay.Buffer(bid: 2, key: "server:libera", kind: .server, server: "libera", name: "libera",
                                           read: Relay.ReadMarker(line: 40220, time: time("2026-12-21T05:00:03.250Z")),
                                           lastLine: 40220)
    static let channel = Relay.Buffer(bid: 12, key: "channel:libera/#swift", kind: .channel, server: "libera", name: "#swift",
                                      topic: "Swift talk", topicBy: "alice", topicTime: time("2026-12-20T18:01:00.000Z"),
                                      modes: "+nt", joined: true,
                                      read: Relay.ReadMarker(line: 40231, time: time("2026-12-21T05:40:12.120Z")),
                                      unread: Relay.Unread(events: 1, messages: 0, highlights: 1), lastLine: 40233)
    static let newTopic = Relay.Buffer(bid: 12, key: "channel:libera/#swift", kind: .channel, server: "libera", name: "#swift",
                                       topic: "Swift 6.4 is out", topicBy: "alice", topicTime: time("2026-12-21T06:00:00.000Z"),
                                       modes: "+nt", joined: true,
                                       read: Relay.ReadMarker(line: 40233, time: time("2026-12-21T05:57:04.512Z")),
                                       unread: Relay.Unread(events: 1, messages: 0, highlights: 1), lastLine: 40236)
    static let query = Relay.Buffer(bid: 15, key: "query:libera/alice", kind: .query, server: "libera", name: "alice",
                                    read: Relay.ReadMarker(line: 40233, time: nil))

    static func line(_ id: Int?, _ bid: Int, _ time: String, _ kind: Relay.LineKind, nick: String? = nil, prefix: String? = nil,
                     _ text: String, highlight: Bool = false, own: Bool = false, _ level: Relay.Level,
                     replayed: Bool = false) -> Relay.Line {
        Relay.Line(id: id, bid: bid, time: Doc.time(time), kind: kind, nick: nick, prefix: prefix, text: text,
                   highlight: highlight, own: own, level: level, replayed: replayed)
    }

    static let statusLines = [
        line(40100, 1, "2026-12-21T05:00:00.000Z", .info,
             "swirc 0.2.0. Type /help for commands; Alt-1..9 switch windows; /quit exits.", .events),
    ]
    static let serverLines = [
        line(40220, 2, "2026-12-21T05:00:03.250Z", .notice, nick: "NickServ", "You are now identified for derek.", .messages),
    ]
    static let channelLines = [
        line(40230, 12, "2026-12-20T22:14:41.000Z", .info, "bob [bob@198.51.100.4] has quit [Quit: bye]", .events, replayed: true),
        line(40231, 12, "2026-12-21T05:40:12.120Z", .message, nick: "alice", prefix: "@", "morning", .messages),
        line(40232, 12, "2026-12-21T05:56:50.000Z", .join, "\u{02}carol\u{02} [carol@203.0.113.7] has joined #swift", .events),
        line(40233, 12, "2026-12-21T05:57:04.512Z", .message, nick: "alice", prefix: "@", "\u{02}hi\u{02} derek",
             highlight: true, .highlight),
    ]
    static let buildQuestion = line(40235, 12, "2026-12-21T05:58:30.000Z", .message, nick: "bob", prefix: "+",
                                    "derek: did the \u{03}04build\u{03} pass?", highlight: true, .highlight)
    static let members = [
        Relay.Member(nick: "alice", prefixes: "@", user: "alice", host: "example.org", account: "alice", away: false),
        Relay.Member(nick: "carol", prefixes: "", user: "carol", host: "203.0.113.7", account: nil, away: true),
        Relay.Member(nick: "derek", prefixes: "", user: "derek", host: "user/derek", account: "derek", away: false),
    ]
}

/// The core behind the doc's relay: the state in `Doc`, the answers the doc shows, and a
/// record of what it was asked.
@MainActor final class DocHost: RelayHost {
    var relayRunID: String { "k3v9q2ab" }
    var relaySoftwareVersion: String { "0.2.0" }
    var relayLastLine: Int { 40233 }
    private var observers: [Int: @MainActor (Relay.Event) -> Void] = [:]
    private var nextObserver = 1
    /// The requests that reached the host, in order.
    private(set) var calls: [String] = []

    func emit(_ event: Relay.Event) {
        for id in observers.keys.sorted() { observers[id]?(event) }
    }

    func relaySubscribe(_ observer: @escaping @MainActor (Relay.Event) -> Void) -> Int {
        nextObserver += 1
        observers[nextObserver] = observer
        return nextObserver
    }

    func relayUnsubscribe(_ id: Int) {
        observers[id] = nil
    }

    func relaySnapshot(lines limit: Int, after have: [Int: Int]) -> Relay.Snapshot {
        let all = [1: Doc.statusLines, 2: Doc.serverLines, 12: Doc.channelLines]
        var lines: [Int: [Relay.Line]] = [:]
        var gaps: Set<Int> = []
        for (bid, bufferLines) in all {
            if let seen = have[bid] {
                var new = bufferLines.filter { ($0.id ?? 0) > seen }
                if new.count > limit {
                    new = Array(new.suffix(limit))
                    gaps.insert(bid)
                }
                lines[bid] = new
            } else {
                lines[bid] = Array(bufferLines.suffix(limit))
            }
        }
        return Relay.Snapshot(servers: [Doc.server], windows: Doc.windows, buffers: [Doc.status, Doc.serverBuffer, Doc.channel],
                              lines: lines, members: [12: Doc.members],
                              lists: ["libera": Relay.ListProgress(count: 0, receiving: false)], gaps: gaps,
                              presence: Doc.presence)
    }

    func relayHistory(bid: Int, before: RelayHistoryStart?, limit: Int) -> Result<RelayHistoryPage, RelayRequestError> {
        let start: String
        switch before {
        case .line(let line)?: start = "line:\(line)"
        case .cursor(let cursor)?: start = "cursor:\(cursor)"
        case nil: start = "line:-"
        }
        calls.append("history \(bid) \(start) limit:\(limit)")
        guard bid == 12 else { return .failure(.noSuchBuffer(bid)) }
        if case .cursor = before {
            return .success(RelayHistoryPage(lines: [
                Doc.line(nil, 12, "2026-12-20T22:09:30.000Z", .action, nick: "derek", "waves", own: true, .none),
                Doc.line(nil, 12, "2026-12-20T22:09:58.000Z", .message, nick: "bob", prefix: "+", "derek: night",
                         highlight: true, .highlight),
            ], more: false))
        }
        return .success(RelayHistoryPage(lines: [
            Doc.line(nil, 12, "2026-12-20T22:10:05.000Z", .message, nick: "bob", "see you tomorrow", .messages),
            Doc.channelLines[0], Doc.channelLines[1],
        ], more: true, cursor: "log:2026-12-20:18342"))
    }

    func relayInput(bid: Int, wid: Int?, text: String, literal: Bool, client: Int) -> RelayRequestError? {
        calls.append("input \(bid) \(wid.map { "window:\($0) " } ?? "")\"\(text)\" literal:\(literal)")
        if text.hasPrefix("/window goto") {
            let refusal = InputRefusal.terminalOnly(command: "window goto")
            return RelayRequestError(code: refusal.code, message: refusal.message)
        }
        if text.hasPrefix("/window add") {
            emit(.windows([Doc.windows[0], Relay.WindowDef(wid: 2, number: 2, name: nil, status: false, buffers: [12, 15],
                                                           patterns: ["query:*/*"], target: 12)]))
            return nil
        }
        emit(.line(Doc.line(40234, bid, "2026-12-21T05:58:00.000Z", .message, nick: "derek", text, own: true, .none)))
        return nil
    }

    func relayMarkRead(bid: Int, line: Int) -> RelayRequestError? {
        calls.append("read.mark \(bid) \(line)")
        emit(.bufferRead(bid: bid, read: Relay.ReadMarker(line: line, time: Doc.time("2026-12-21T05:57:04.512Z")),
                         unread: Relay.Unread()))
        return nil
    }

    func relayMembers(bid: Int) -> Result<[Relay.Member], RelayRequestError> {
        calls.append("members \(bid)")
        return .success(Doc.members)
    }

    func relayOpenQuery(server: String, nick: String) -> Result<Int, RelayRequestError> {
        calls.append("buffer.open \(server) \(nick)")
        emit(.buffer(Doc.query))
        return .success(Doc.query.bid)
    }

    func relayCloseBuffer(bid: Int) -> RelayRequestError? {
        calls.append("buffer.close \(bid)")
        emit(.bufferClosed(bid: bid))
        return nil
    }

    func relayListQuery(_ query: RelayListQuery) -> Result<RelayListPage, RelayRequestError> {
        calls.append("list.query \(query.server) filter:\(query.filter) min:\(query.minUsers) max:\(query.maxUsers.map(String.init) ?? "-") "
                     + "sort:\(query.sort.rawValue) offset:\(query.offset) limit:\(query.limit)")
        return .success(RelayListPage(total: 5, entries: [
            Relay.ListEntry(name: "#swift", users: 812, topic: "Swift talk"),
            Relay.ListEntry(name: "#swift-lang", users: 240, topic: "The Swift language"),
        ], receiving: false))
    }

    func relayComplete(bid: Int, text: String, cursor: Int) -> Result<RelayCompletion, RelayRequestError> {
        calls.append("complete \(bid) \"\(text)\" cursor:\(cursor)")
        return .success(RelayCompletion(start: 0, end: cursor, candidates: ["alice: "]))
    }

    func relayPresence(client: Int, name: String?, visible: Bool, focused: Int?, lastInputAgo: Int?) -> RelayRequestError? {
        calls.append("presence \(name ?? "-") visible:\(visible) focused:\(focused.map(String.init) ?? "-") "
                     + "idle:\(lastInputAgo.map(String.init) ?? "-")")
        // Like swirc, which gathers presence changes and sends them a moment later.
        let presence = Relay.Presence(present: true, tui: .init(focused: false, lastInputAgo: 1840), clients: [
            .init(clientId: client, name: name, visible: visible, focused: focused, lastInputAgo: lastInputAgo),
        ])
        Task { @MainActor in self.emit(.presence(presence)) }
        return nil
    }

    func relayClientLeft(_ client: Int) {}
    func relayNote(_ text: String, error: Bool) {}
    func relayClientsChanged() {}
}
