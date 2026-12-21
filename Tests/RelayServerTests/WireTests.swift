import Foundation
import NIOHTTP1
import RelayProtocol
@testable import RelayServer
import Testing

/// The exact JSON of each message, field for field as the protocol document lists them.
@Suite struct WireTests {
    let time = Date(timeIntervalSince1970: 1_798_262_224.25)

    func line(_ text: String, own: Bool = false) -> Relay.Line {
        Relay.Line(id: 41, bid: 3, time: time, kind: .message, nick: "bob", prefix: "@", text: text,
                   highlight: false, own: own, level: own ? .none : .messages)
    }

    @Test func helloShutdownAndResponses() {
        #expect(Wire.hello(relay: "local", version: "0.2.0", run: "k3x9q2ab", features: ["history"], authTimeout: 10)
                == #"{"type":"hello","protocol":1,"minor":0,"swirc":"0.2.0","relay":"local","run":"k3x9q2ab","features":["history"],"authTimeout":10}"#)
        #expect(Wire.shutdown(reason: "swirc is quitting") == #"{"type":"shutdown","reason":"swirc is quitting"}"#)
        #expect(Wire.ok(.int(7)) == #"{"re":7,"ok":true}"#)
        #expect(Wire.ok(.string("a\"b")) { $0.int("lastLine", 9) } == #"{"re":"a\"b","ok":true,"lastLine":9}"#)
        #expect(Wire.failure(.int(8), .noSuchBuffer(99)) == #"{"re":8,"ok":false,"error":{"code":"no_such_buffer","message":"No buffer 99"}}"#)
    }

    @Test func linesInEachTextForm() {
        let styled = line("\u{02}hi\u{02} \u{03}4,12red\u{03} \u{04}FF8000orange")
        let all = Wire.event(.line(styled), forms: [.text, .spans, .plain])
        #expect(all == ##"{"type":"line","line":{"id":41,"bid":3,"time":"2026-12-26T05:17:04.250Z","kind":"message","nick":"bob","prefix":"@","text":"\u0002hi\u0002 \u00034,12red\u0003 \u0004FF8000orange","spans":[{"text":"hi","b":true},{"text":" "},{"text":"red","fg":4,"bg":12},{"text":" "},{"text":"orange","fg":"#ff8000"}],"plain":"hi red orange","highlight":false,"own":false,"level":"messages"}}"##)

        let plain = Wire.event(.line(line("x", own: true)), forms: .plain)
        #expect(plain == #"{"type":"line","line":{"id":41,"bid":3,"time":"2026-12-26T05:17:04.250Z","kind":"message","nick":"bob","prefix":"@","plain":"x","highlight":false,"own":true,"level":"none"}}"#)

        // Replayed from the logs at startup: an id and a flag. Read from the logs by a history
        // request: no id, and the source instead.
        var replayed = line("old")
        replayed.replayed = true
        #expect(Wire.event(.line(replayed), forms: .text)
                == #"{"type":"line","line":{"id":41,"bid":3,"time":"2026-12-26T05:17:04.250Z","kind":"message","nick":"bob","prefix":"@","text":"old","highlight":false,"own":false,"level":"messages","replayed":true}}"#)
        var logged = line("older")
        logged.id = nil
        var json = JSONWriter()
        Wire.write(logged, as: nil, forms: .text, to: &json)
        #expect(json.output == #"{"source":"log","bid":3,"time":"2026-12-26T05:17:04.250Z","kind":"message","nick":"bob","prefix":"@","text":"older","highlight":false,"own":false,"level":"messages"}"#)

        let batch = Wire.lines(bid: 3, [line("a"), line("b")], gap: true, forms: .text)
        let parsed = JSONValue.parse(batch)
        #expect(parsed?["type"] == .string("lines"))
        #expect(parsed?["gap"] == .bool(true))
        guard case .array(let items)? = parsed?["lines"] else { Issue.record("no lines"); return }
        #expect(items.map { $0["text"] } == [.string("a"), .string("b")])
    }

    @Test func buffersReadMarkersAndWindows() {
        let buffer = Relay.Buffer(bid: 3, key: "channel:libera/#swift", kind: .channel, server: "libera", name: "#swift",
                                  topic: "Swift", joined: true, read: Relay.ReadMarker(line: 40, time: time),
                                  unread: Relay.Unread(events: 1, messages: 2, highlights: 0), lastLine: 41)
        #expect(Wire.event(.buffer(buffer), forms: .text)
                == ##"{"type":"buffer","buffer":{"bid":3,"key":"channel:libera/#swift","kind":"channel","server":"libera","name":"#swift","topic":"Swift","joined":true,"read":{"line":40,"time":"2026-12-26T05:17:04.250Z"},"unread":{"events":1,"messages":2,"highlights":0},"lastLine":41}}"##)
        #expect(Wire.event(.bufferRead(bid: 3, read: Relay.ReadMarker(line: 41, time: nil), unread: Relay.Unread()), forms: .text)
                == #"{"type":"buffer.read","bid":3,"read":{"line":41},"unread":{"events":0,"messages":0,"highlights":0}}"#)
        #expect(Wire.event(.bufferClosed(bid: 3), forms: .text) == #"{"type":"buffer.closed","bid":3}"#)
        #expect(Wire.event(.serverRemoved(name: "libera"), forms: .text) == #"{"type":"server.removed","name":"libera"}"#)
        let window = Relay.WindowDef(wid: 2, number: 2, name: "chat", status: false, buffers: [3, 4], patterns: ["libera/#*"], target: 3)
        #expect(Wire.event(.windows([window]), forms: .text)
                == #"{"type":"windows","windows":[{"wid":2,"number":2,"name":"chat","status":false,"buffers":[3,4],"patterns":["libera/#*"],"target":3}]}"#)
    }

    @Test func nickListsAndChannelLists() {
        let alice = Relay.Member(nick: "alice", prefixes: "@+", user: "al", host: "example.org", account: "alice", away: false)
        let bob = Relay.Member(nick: "bob", prefixes: "", user: nil, host: nil, account: nil, away: true)
        #expect(Wire.event(.members(bid: 12, [alice, bob]), forms: .text)
                == #"{"type":"members","bid":12,"members":[{"nick":"alice","prefixes":"@+","user":"al","host":"example.org","account":"alice","away":false},{"nick":"bob","prefixes":"","away":true}]}"#)
        #expect(Wire.event(.membersAdded(bid: 12, [bob]), forms: .text)
                == #"{"type":"member","bid":12,"op":"add","members":[{"nick":"bob","prefixes":"","away":true}]}"#)
        #expect(Wire.event(.membersChanged(bid: 12, [alice]), forms: .text)
                == #"{"type":"member","bid":12,"op":"change","members":[{"nick":"alice","prefixes":"@+","user":"al","host":"example.org","account":"alice","away":false}]}"#)
        #expect(Wire.event(.membersRemoved(bid: 12, nicks: ["bob", "carol"]), forms: .text)
                == #"{"type":"member","bid":12,"op":"remove","nicks":["bob","carol"]}"#)
        #expect(Wire.event(.listProgress(server: "libera", Relay.ListProgress(count: 48210, receiving: true)), forms: .text)
                == #"{"type":"list.progress","server":"libera","count":48210,"receiving":true}"#)
    }

    @Test func presenceAndNotifications() {
        let presence = Relay.Presence(present: true, tui: .init(focused: false, lastInputAgo: 1840),
                                      clients: [.init(clientId: 7, name: "swirc-web", visible: true, focused: 12, lastInputAgo: 4),
                                                .init(clientId: 8, name: nil, visible: false, focused: nil, lastInputAgo: nil)])
        #expect(Wire.event(.presence(presence), forms: .text)
                == #"{"type":"presence","present":true,"tui":{"focused":false,"lastInputAgo":1840},"clients":[{"clientId":7,"name":"swirc-web","visible":true,"focused":12,"lastInputAgo":4},{"clientId":8,"visible":false}]}"#)
        let highlight = Relay.Notification(reason: .highlight, line: 40233, bid: 12, key: "channel:libera/#swift",
                                           title: "alice in #swift", body: "hi derek", present: false)
        #expect(Wire.event(.notification(highlight), forms: .text)
                == #"{"type":"notification","line":40233,"bid":12,"key":"channel:libera/#swift","reason":"highlight","title":"alice in #swift","body":"hi derek","present":false}"#)
        let away = Relay.Presence(present: true, tui: .init(focused: true, lastInputAgo: 600), clients: [])
        let tmux = Relay.Notification(reason: .highlight, line: 40234, bid: 12, key: "channel:libera/#swift",
                                      title: "alice in #swift", body: "still there?", present: true, presence: away)
        #expect(Wire.event(.notification(tmux), forms: .text)
                == #"{"type":"notification","line":40234,"bid":12,"key":"channel:libera/#swift","reason":"highlight","title":"alice in #swift","body":"still there?","present":true,"presence":{"present":true,"tui":{"focused":true,"lastInputAgo":600},"clients":[]}}"#)
        let online = Relay.Notification(reason: .notify, server: "libera", nick: "alice", title: "alice is online",
                                        body: "on libera", present: false)
        #expect(Wire.event(.notification(online), forms: .text)
                == #"{"type":"notification","reason":"notify","server":"libera","nick":"alice","title":"alice is online","body":"on libera","present":false}"#)
    }

    @Test func textFormNames() {
        #expect(TextForms(names: ["text"]) == .text)
        #expect(TextForms(names: ["plain", "spans", "plain"]) == [.plain, .spans])
        #expect(TextForms(names: []) == nil)
        #expect(TextForms(names: ["text", "html"]) == nil)
    }

    /// Names a front-end sends about itself end up in the status window.
    @MainActor @Test func clientNamesArePrintable() {
        #expect(RelaySession.printable("web\u{07}\u{1B}[31m\u{202E}app", limit: 64) == "web??[31m?app")
        #expect(RelaySession.printable("abcdef", limit: 3) == "abc")
        #expect(RelaySession.printable("café 😀", limit: 64) == "café 😀")
    }

    @Test func upgradesOnlyRelayWithTheSubprotocol() {
        func head(_ uri: String, _ protocols: [String]) -> HTTPRequestHead {
            var headers = HTTPHeaders([("Host", "localhost")])
            for value in protocols { headers.add(name: "Sec-WebSocket-Protocol", value: value) }
            return HTTPRequestHead(version: .http1_1, method: .GET, uri: uri, headers: headers)
        }
        let accepted = RelayServer.upgradeHeaders(for: head("/relay", ["swirc.v1"]), allowedOrigins: [])
        #expect(accepted?["Sec-WebSocket-Protocol"] == ["swirc.v1"])
        #expect(RelayServer.upgradeHeaders(for: head("/relay?client=web", ["swirc.v1"]), allowedOrigins: []) != nil)
        #expect(RelayServer.upgradeHeaders(for: head("/relay", ["chat, swirc.v1"]), allowedOrigins: []) != nil)
        #expect(RelayServer.upgradeHeaders(for: head("/relay", ["chat", "swirc.v1"]), allowedOrigins: []) != nil)
        #expect(RelayServer.upgradeHeaders(for: head("/relay", []), allowedOrigins: []) == nil)
        #expect(RelayServer.upgradeHeaders(for: head("/relay", ["swirc.v2"]), allowedOrigins: []) == nil)
        #expect(RelayServer.upgradeHeaders(for: head("/relay/", ["swirc.v1"]), allowedOrigins: []) == nil)
        #expect(RelayServer.upgradeHeaders(for: head("/", ["swirc.v1"]), allowedOrigins: []) == nil)
    }
}
