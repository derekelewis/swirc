import Foundation
import IRCProtocol
import IRCTestServer
import NIOCore
import RelayProtocol
@testable import RelayServer
import TerminalUI
import Testing
@testable import SwircCore

/// End to end: nick lists, buffers opened and closed from a front-end, /LIST queries, tab
/// completion, presence and notifications.
@Suite(.serialized) @MainActor struct RelayCatalogTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")
    let token = "test-token-0123456789abcdef"

    func started(_ server: TestIRCServer, configure: (inout Config) -> Void = { _ in }) async -> (Client, TerminalCapture) {
        let (client, capture) = makeClient(port: server.port, configure: configure)
        client.start()
        _ = await eventually { client.servers["test"]?.channel("#b")?.joined == true }
        client.focus(client.statusWindow)
        return (client, capture)
    }

    func socketPath() -> (path: String, directory: String) {
        let directory = "/tmp/sr-" + UUID().uuidString.prefix(8).lowercased()
        return (directory + "/r.sock", directory)
    }

    func startRelay(for client: Client, path: String, configure: (inout RelaySettings) -> Void = { _ in }) async throws -> RelayServer {
        var settings = RelaySettings(name: "test", socketPath: path, tokens: [.init(name: "web", value: token)])
        settings.closeTimeout = .milliseconds(300)
        configure(&settings)
        let relay = RelayServer(settings: settings, host: client)
        try await relay.start()
        client.relayServers.append(relay)
        return relay
    }

    /// Logs in and syncs, returning everything the sync sent.
    func attach(_ path: String, token: String? = nil, sync: String = #"{"id":2,"type":"sync"}"#) async throws -> (RelayTestClient, [JSONValue]) {
        let web = try await RelayTestClient.connect(path: path)
        _ = await web.message()
        web.send(#"{"id":1,"type":"auth","token":"\#(token ?? self.token)","client":{"name":"test-web","version":"1.0"}}"#)
        guard await web.response(to: 1)?["ok"] == .bool(true) else { throw AttachFailed() }
        web.send(sync)
        let snapshot = await web.messages(through: 2)
        return (web, snapshot)
    }

    /// Every message the front-end was sent so far, read or not.
    func everything(_ web: RelayTestClient) -> [JSONValue] {
        web.inbox.withLockedValue { inbox in
            inbox.frames.filter { $0.opcode == .text }.compactMap { JSONValue.parse(String(buffer: $0.unmaskedData)) }
        }
    }

    func nicks(_ value: JSONValue?) -> [String] {
        guard case .array(let members)? = value else { return [] }
        return members.compactMap { if case .string(let nick)? = $0["nick"] { nick } else { nil } }
    }

    // MARK: Nick lists

    @Test func nickListsAndMemberEvents() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }
        let bidA = try #require(client.buffers[a]?.bid)
        let statusBid = try #require(client.buffers[.status]?.bid)

        let (web, snapshot) = try await attach(path)
        defer { await web.close() }
        let members = snapshot.first { $0["type"] == .string("members") && $0["bid"] == .int(bidA) }
        #expect(nicks(members?["members"]) == ["me"])
        #expect(!snapshot.contains { $0["type"] == .string("members") && $0["bid"] == .int(statusBid) })
        // Nick lists come after every buffer's lines, before the response.
        let lastLines = try #require(snapshot.lastIndex { $0["type"] == .string("lines") })
        let firstMembers = try #require(snapshot.firstIndex { $0["type"] == .string("members") })
        #expect(lastLines < firstMembers)

        let (quiet, quietSnapshot) = try await attach(path, sync: #"{"id":2,"type":"sync","members":"none"}"#)
        defer { await quiet.close() }
        #expect(!quietSnapshot.contains { $0["type"] == .string("members") })

        await server.state.broadcast(":bob!b@h JOIN #a")
        let joined = try #require(await web.message { $0["type"] == .string("member") })
        #expect(joined["bid"] == .int(bidA))
        #expect(joined["op"] == .string("add"))
        #expect(joined["members"] == .array([.object(["nick": .string("bob"), "prefixes": .string(""), "user": .string("b"),
                                                       "host": .string("h"), "away": .bool(false)])]))

        await server.state.broadcast(":irc.test MODE #a +o bob")
        let opped = try #require(await web.message { $0["type"] == .string("member") })
        #expect(opped["op"] == .string("change"))
        #expect(opped["members"]?[0]?["prefixes"] == .string("@"))

        await server.state.broadcast(":bob!b@h NICK bobby")
        let gone = try #require(await web.message { $0["type"] == .string("member") })
        #expect(gone["op"] == .string("remove"))
        #expect(gone["nicks"] == .array([.string("bob")]))
        let renamed = try #require(await web.message { $0["type"] == .string("member") })
        #expect(renamed["op"] == .string("add"))
        #expect(nicks(renamed["members"]) == ["bobby"])
        #expect(renamed["members"]?[0]?["prefixes"] == .string("@"))

        await server.state.broadcast(":bobby!b@h PART #a")
        let parted = try #require(await web.message { $0["type"] == .string("member") })
        #expect(parted["op"] == .string("remove"))
        #expect(parted["nicks"] == .array([.string("bobby")]))

        // The front-end that synced without nick lists saw the lines, never the member events,
        // and can still ask for a list.
        quiet.send(#"{"id":3,"type":"ping"}"#)
        _ = await quiet.response(to: 3)
        #expect(everything(quiet).contains { $0["type"] == .string("line") && $0["line"]?["bid"] == .int(bidA) })
        #expect(!everything(quiet).contains { $0["type"] == .string("member") || $0["type"] == .string("members") })
        quiet.send(#"{"id":4,"type":"members","bid":\#(bidA)}"#)
        let asked = try #require(await quiet.response(to: 4))
        #expect(asked["ok"] == .bool(true))
        #expect(nicks(asked["members"]) == ["me"])

        quiet.send(#"{"id":5,"type":"members","bid":\#(statusBid)}"#)
        #expect(await quiet.response(to: 5)?["error"]?["code"] == .string("bad_request"))
        quiet.send(#"{"id":6,"type":"members","bid":99999}"#)
        #expect(await quiet.response(to: 6)?["error"]?["code"] == .string("no_such_buffer"))

        // Asking for a list subscribes to that channel's changes, and only that channel's.
        await server.state.broadcast(":carol!c@h JOIN #b")
        await server.state.broadcast(":carol!c@h JOIN #a")
        let carol = try #require(await quiet.message { $0["type"] == .string("member") })
        #expect(carol["bid"] == .int(bidA))
        #expect(carol["op"] == .string("add"))
        #expect(nicks(carol["members"]) == ["carol"])
        let session = try #require(relay.sessions.first { !$0.wantsMembers })
        #expect(session.memberBids == [bidA])
        // A closed channel's subscription goes with it.
        web.send(#"{"id":4,"type":"buffer.close","bid":\#(bidA)}"#)
        _ = await quiet.message { $0["type"] == .string("buffer.closed") && $0["bid"] == .int(bidA) }
        #expect(session.memberBids.isEmpty)

        web.send(#"{"id":3,"type":"sync","members":"some"}"#)
        #expect(await web.response(to: 3)?["error"]?["code"] == .string("bad_request"))
    }

    /// A nick list fetched with `members` already holds the changes not yet sent as member
    /// events, so they go out before the answer and are not repeated after it.
    @Test func memberListsAnswerAfterPendingChanges() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = await started(server)
        defer { await client.shutdown() }
        let bidA = try #require(client.buffers[a]?.bid)
        final class Events { var all: [Relay.Event] = [] }
        let events = Events()
        let observer = client.relaySubscribe { events.all.append($0) }
        defer { client.relayUnsubscribe(observer) }
        func addsDave() -> Int {
            events.all.count { event in
                if case .membersAdded(_, let members) = event { return members.contains { $0.nick == "dave" } }
                return false
            }
        }

        // dave joins; the member event would go out with the next flush, a moment later.
        let state = try #require(client.servers["test"])
        client.handle(try #require(IRCMessage(parsing: ":dave!d@h JOIN #a")), server: state)
        #expect(addsDave() == 0)
        let list = try client.relayMembers(bid: bidA).get()
        #expect(list.contains { $0.nick == "dave" })
        #expect(addsDave() == 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(addsDave() == 1)
    }

    // MARK: Buffers

    @Test func buffersOpenAndCloseWithoutMovingTheTerminal() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }
        let (web, _) = try await attach(path)
        defer { await web.close() }
        let carol = BufferID.query(server: "test", nick: "carol")

        web.send(#"{"id":3,"type":"buffer.open","server":"test","nick":"Carol"}"#)
        let opened = await web.messages(through: 3)
        let bid = try #require(client.buffers[carol]?.bid)
        #expect(opened.last?["bid"] == .int(bid))
        let event = opened.first { $0["type"] == .string("buffer") && $0["buffer"]?["bid"] == .int(bid) }
        #expect(event?["buffer"]?["kind"] == .string("query"))
        #expect(event?["buffer"]?["name"] == .string("Carol"))
        #expect(client.focusedWindow === client.statusWindow)

        web.send(#"{"id":4,"type":"buffer.open","server":"test","nick":"carol"}"#)
        #expect(await web.response(to: 4)?["bid"] == .int(bid))
        for (id, request) in [
            (5, ##""server":"test","nick":"#chan""##),
            (6, #""server":"test","nick":"two words""#),
            (7, #""server":"test","nick":"""#),
            (8, #""server":"nope","nick":"carol""#),
            (9, #""server":"test""#),
        ] {
            web.send(#"{"id":\#(id),"type":"buffer.open",\#(request)}"#)
            #expect(await web.response(to: id)?["error"]?["code"] == .string("bad_request"), "\(request)")
        }

        web.send(#"{"id":10,"type":"buffer.close","bid":\#(bid)}"#)
        let closed = await web.messages(through: 10)
        #expect(closed.last?["ok"] == .bool(true))
        #expect(closed.contains { $0["type"] == .string("buffer.closed") && $0["bid"] == .int(bid) })
        #expect(client.buffers[carol] == nil)

        // A joined channel is parted; it closes when the server says so.
        let bidB = try #require(client.buffers[b]?.bid)
        web.send(#"{"id":11,"type":"buffer.close","bid":\#(bidB)}"#)
        #expect(await web.response(to: 11)?["ok"] == .bool(true))
        #expect(await received(server, "PART #b"))
        #expect(await web.message { $0["type"] == .string("buffer.closed") && $0["bid"] == .int(bidB) } != nil)
        #expect(client.buffers[b] == nil)

        let statusBid = try #require(client.buffers[.status]?.bid)
        let serverBid = try #require(client.buffers[.server("test")]?.bid)
        web.send(#"{"id":12,"type":"buffer.close","bid":\#(statusBid)}"#)
        #expect(await web.response(to: 12)?["error"]?["code"] == .string("bad_request"))
        web.send(#"{"id":13,"type":"buffer.close","bid":\#(serverBid)}"#)
        #expect(await web.response(to: 13)?["error"]?["code"] == .string("bad_request"))
        web.send(#"{"id":14,"type":"buffer.close","bid":99999}"#)
        #expect(await web.response(to: 14)?["error"]?["code"] == .string("no_such_buffer"))
        #expect(client.buffers[.status] != nil && client.buffers[.server("test")] != nil)
    }

    // MARK: Channel lists

    @Test func channelListQueries() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }
        let (web, snapshot) = try await attach(path)
        defer { await web.close() }
        // An empty list that is not arriving is not worth an event.
        #expect(!snapshot.contains { $0["type"] == .string("list.progress") })

        await server.state.broadcast(":irc.test 321 me Channel :Users  Name")
        for (name, users, topic) in [("#swift", 120, "Swift talk"), ("#rust", 80, "Rust"), ("#swiftui", 15, "[+nt] SwiftUI"),
                                     ("#quiet", 1, "")] {
            await server.state.broadcast(":irc.test 322 me \(name) \(users) :\(topic)")
        }
        let progress = try #require(await web.message { $0["type"] == .string("list.progress") && $0["count"] == .int(4) })
        #expect(progress["server"] == .string("test"))
        #expect(progress["receiving"] == .bool(true))

        func query(_ id: Int, _ fields: String) async -> JSONValue? {
            web.send(#"{"id":\#(id),"type":"list.query","server":"test"\#(fields)}"#)
            return await web.response(to: id)
        }
        let swift = try #require(await query(3, #","filter":"SWIFT","limit":1"#))
        #expect(swift["total"] == .int(2))
        #expect(swift["entries"] == .array([.object(["name": .string("#swift"), "users": .int(120), "topic": .string("Swift talk")])]))
        #expect(swift["receiving"] == .bool(true))
        let second = try #require(await query(4, #","filter":"swift","offset":1"#))
        #expect(second["entries"]?[0]?["name"] == .string("#swiftui"))
        #expect(second["entries"]?[0]?["topic"] == .string("SwiftUI"))
        let byName = try #require(await query(5, #","sort":"name","minUsers":10,"maxUsers":100"#))
        #expect(byName["total"] == .int(2))
        #expect(nicksOrNames(byName["entries"]) == ["#rust", "#swiftui"])
        let past = try #require(await query(6, #","offset":10"#))
        #expect(past["total"] == .int(4))
        #expect(past["entries"] == .array([]))

        await server.state.broadcast(":irc.test 323 me :End of /LIST")
        let done = try #require(await web.message { $0["type"] == .string("list.progress") })
        #expect(done["count"] == .int(4))
        #expect(done["receiving"] == .bool(false))
        #expect(await query(7, "")?["receiving"] == .bool(false))

        // The terminal's /LIST browser keeps its own filter and order.
        let list = try #require(client.servers["test"]?.channelList)
        #expect(list.filter.isEmpty && list.sort == .users && list.minUsers == 0)

        #expect(await query(8, #","limit":0"#)?["error"]?["code"] == .string("bad_request"))
        #expect(await query(9, #","limit":501"#)?["error"]?["code"] == .string("bad_request"))
        #expect(await query(10, #","sort":"size""#)?["error"]?["code"] == .string("bad_request"))
        #expect(await query(11, #","minUsers":-1"#)?["error"]?["code"] == .string("bad_request"))
        web.send(#"{"id":12,"type":"list.query","server":"nope"}"#)
        #expect(await web.response(to: 12)?["error"]?["code"] == .string("bad_request"))
    }

    func nicksOrNames(_ value: JSONValue?) -> [String] {
        guard case .array(let entries)? = value else { return [] }
        return entries.compactMap { if case .string(let name)? = $0["name"] { name } else { nil } }
    }

    // MARK: Completion

    @Test func tabCompletion() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }
        let (web, _) = try await attach(path)
        defer { await web.close() }
        let bidA = try #require(client.buffers[a]?.bid)
        let statusBid = try #require(client.buffers[.status]?.bid)
        await server.state.broadcast(":bob!b@h JOIN #a")
        _ = await eventually { client.servers["test"]?.channel("#a")?.members["bob"] != nil }

        var next = 3
        func complete(_ bid: Int, _ text: String, cursor: Int? = nil) async -> JSONValue? {
            next += 1
            let text = text.replacingOccurrences(of: "\"", with: "\\\"")
            web.send(#"{"id":\#(next),"type":"complete","bid":\#(bid),"text":"\#(text)"\#(cursor.map { ",\"cursor\":\($0)" } ?? "")}"#)
            return await web.response(to: next)
        }

        let nick = try #require(await complete(bidA, "bo"))
        #expect(nick["start"] == .int(0) && nick["end"] == .int(2))
        #expect(nick["candidates"] == .array([.string("bob: ")]))
        let later = try #require(await complete(bidA, "hi bo"))
        #expect(later["start"] == .int(3) && later["end"] == .int(5))
        #expect(later["candidates"] == .array([.string("bob ")]))
        let command = try #require(await complete(bidA, "/jo"))
        guard case .array(let commands)? = command["candidates"] else { Issue.record("no candidates"); return }
        #expect(commands.contains(.string("/join ")))
        // Offsets count UTF-16 code units, as JavaScript strings do.
        let wave = try #require(await complete(bidA, "👋 bo rest", cursor: 5))
        #expect(wave["start"] == .int(3) && wave["end"] == .int(5))
        #expect(wave["candidates"] == .array([.string("bob ")]))
        // The status buffer completes against the first server's channels.
        let channels = try #require(await complete(statusBid, "#"))
        #expect(channels["candidates"] == .array([.string("#a "), .string("#b ")]))
        let none = try #require(await complete(bidA, "zz"))
        #expect(none["candidates"] == .array([]))

        #expect(await complete(bidA, "👋", cursor: 1)?["error"]?["code"] == .string("bad_request"))
        #expect(await complete(bidA, "bo", cursor: 3)?["error"]?["code"] == .string("bad_request"))
        #expect(await complete(99999, "bo")?["error"]?["code"] == .string("no_such_buffer"))
        #expect(await complete(bidA, String(repeating: "x", count: 4097))?["error"]?["code"] == .string("bad_request"))
        // The terminal's input line is untouched.
        #expect(client.editor.text.isEmpty)
    }

    // MARK: Presence and notifications

    @Test func presenceDecidesNotifications() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, capture) = await started(server) {
            $0.notify.nicks = ["dave"]
            $0.notify.desktopPerMinute = 5
        }
        defer { await client.shutdown() }
        _ = await eventually { client.servers["test"]?.notifyAwaitingInitial.isEmpty == true }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let notifyToken = "notify-token-0123456789abcd"
        let relay = try await startRelay(for: client, path: path) {
            $0.tokens = [.init(name: "web", value: token), .init(name: "push", value: notifyToken, scope: .notify)]
        }
        defer { await relay.stop(reason: "done") }
        let bidA = try #require(client.buffers[a]?.bid)
        let bidB = try #require(client.buffers[b]?.bid)

        let (web, snapshot) = try await attach(path)
        let presence = try #require(snapshot.first { $0["type"] == .string("presence") })
        #expect(presence["present"] == .bool(true))
        #expect(presence["tui"]?["focused"] == .bool(true))
        #expect(presence["clients"] == .array([]))
        let (pusher, _) = try await attach(path, token: notifyToken)
        defer { await pusher.close() }

        // The terminal loses focus: nobody is looking.
        client.handleInput(.focus(false))
        let away = try #require(await web.message { $0["type"] == .string("presence") })
        #expect(away["present"] == .bool(false))
        #expect(away["tui"]?["focused"] == .bool(false))

        // The web front-end shows #a.
        web.send(#"{"id":3,"type":"presence","visible":true,"focused":\#(bidA),"lastInputAgo":3}"#)
        #expect(await web.response(to: 3)?["ok"] == .bool(true))
        let looking = try #require(await web.message { $0["type"] == .string("presence") })
        #expect(looking["present"] == .bool(true))
        guard case .array(let clients)? = looking["clients"], clients.count == 1 else { Issue.record("no clients"); return }
        #expect(clients[0]["name"] == .string("test-web"))
        #expect(clients[0]["visible"] == .bool(true))
        #expect(clients[0]["focused"] == .int(bidA))
        #expect(clients[0]["lastInputAgo"] == .int(3))
        guard case .int = clients[0]["clientId"] else { Issue.record("no clientId"); return }

        // A highlight in the buffer the user reads there: no notification anywhere.
        await server.state.broadcast(":bob!b@h PRIVMSG #a :me: look here")
        _ = await web.message { $0["type"] == .string("line") && $0["line"]?["highlight"] == .bool(true) }
        // Moving to #b is a change worth an event; a new input time alone is not.
        web.send(#"{"id":4,"type":"presence","visible":true,"focused":\#(bidA),"lastInputAgo":0}"#)
        _ = await web.response(to: 4)
        web.send(#"{"id":5,"type":"presence","visible":true,"focused":\#(bidB)}"#)
        _ = await web.response(to: 5)
        let moved = try #require(await web.message { $0["type"] == .string("presence") })
        #expect(moved["clients"]?[0]?["focused"] == .int(bidB))
        #expect(!everything(web).contains { $0["type"] == .string("notification") })
        #expect(!capture.writes.contains { $0.contains("look here") })

        // A highlight elsewhere: the terminal and both front-ends hear of it.
        await server.state.broadcast(":bob!b@h PRIVMSG #a :me: over here")
        let line = try #require(await web.message { $0["type"] == .string("line") && $0["line"]?["highlight"] == .bool(true) })
        let highlight = try #require(await pusher.message { $0["type"] == .string("notification") })
        #expect(highlight["reason"] == .string("highlight"))
        #expect(highlight["line"] == line["line"]?["id"])
        #expect(highlight["bid"] == .int(bidA))
        #expect(highlight["key"] == .string("channel:test/#a"))
        #expect(highlight["title"] == .string("bob in #a"))
        #expect(highlight["body"] == .string("me: over here"))
        #expect(highlight["present"] == .bool(true))
        #expect(highlight["server"] == nil)
        #expect(await web.message { $0["type"] == .string("notification") } == highlight)
        #expect(capture.writes.contains { $0.contains("bob in #a") && $0.contains("over here") })

        await server.state.broadcast(":carol!c@h PRIVMSG me :psst")
        let whisper = try #require(await pusher.message { $0["type"] == .string("notification") })
        #expect(whisper["reason"] == .string("private"))
        #expect(whisper["bid"] == client.buffers[.query(server: "test", nick: "carol")].map { .int($0.bid) })
        #expect(whisper["key"] == .string("query:test/carol"))
        #expect(whisper["title"] == .string("carol (test)"))
        #expect(whisper["body"] == .string("psst"))

        let dave = await Peer.connect(nick: "dave", server: server)
        defer { dave.connection.disconnect() }
        let online = try #require(await pusher.message { $0["type"] == .string("notification") })
        #expect(online["reason"] == .string("notify"))
        #expect(online["server"] == .string("test"))
        #expect(online["nick"] == .string("dave"))
        #expect(online["title"] == .string("dave is online"))
        #expect(online["body"] == .string("on test"))
        #expect(online["line"] == nil && online["bid"] == nil)

        // Like desktop notifications, at most desktop_per_minute a minute.
        for i in 1...3 { await server.state.broadcast(":bob!b@h PRIVMSG #a :me: again \(i)") }
        _ = await eventually { client.lines(a).contains { $0.text == "me: again 3" } }
        pusher.send(#"{"id":3,"type":"ping"}"#)
        _ = await pusher.response(to: 3)
        let sent = everything(pusher).filter { $0["type"] == .string("notification") }
        #expect(sent.count == 5)
        #expect(sent.last?["body"] == .string("me: again 2"))
        // A notify token never sees the lines themselves.
        #expect(!everything(pusher).contains { $0["type"] == .string("line") || $0["type"] == .string("lines") })

        // The web front-end leaves: its presence goes with it.
        await web.close()
        let left = try #require(await pusher.message { $0["type"] == .string("presence") && $0["clients"] == .array([]) })
        #expect(left["present"] == .bool(false))
        #expect(client.frontEndPresence.isEmpty)
    }

    /// A terminal in tmux sends no focus events and counts as focused, so the buffer it shows
    /// gets no desktop notification, but front-ends still hear of it with the terminal's idle
    /// time, for a push agent to judge.
    @Test func notificationsReachFrontEndsWhileTheTerminalShowsTheBuffer() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let (client, capture) = await started(server)
        defer { await client.shutdown() }
        client.environment.now = { clock.now }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let notifyToken = "notify-token-0123456789abcd"
        let relay = try await startRelay(for: client, path: path) {
            $0.tokens = [.init(name: "web", value: token), .init(name: "push", value: notifyToken, scope: .notify)]
        }
        defer { await relay.stop(reason: "done") }
        let bidA = try #require(client.buffers[a]?.bid)
        let (web, _) = try await attach(path)
        defer { await web.close() }
        let (pusher, _) = try await attach(path, token: notifyToken)
        defer { await pusher.close() }

        // The terminal shows #a and has never had a focus event; the last key was 10 minutes ago.
        client.focus(client.windows(containing: a)[0])
        client.handleInput(.key(KeyPress(.character("x"))))
        clock.now += 600
        await server.state.broadcast(":bob!b@h PRIVMSG #a :me: still there?")
        let alert = try #require(await pusher.message { $0["type"] == .string("notification") })
        #expect(alert["bid"] == .int(bidA))
        #expect(alert["present"] == .bool(true))
        #expect(alert["presence"]?["tui"]?["focused"] == .bool(true))
        #expect(alert["presence"]?["tui"]?["lastInputAgo"] == .int(600))
        #expect(alert["presence"]?["clients"] == .array([]))
        #expect(!capture.writes.contains { $0.contains("still there") })

        // A report naming a buffer that just closed still counts, as showing no buffer.
        web.send(#"{"id":3,"type":"presence","visible":true,"focused":\#(bidA)}"#)
        #expect(await web.response(to: 3)?["ok"] == .bool(true))
        web.send(#"{"id":4,"type":"presence","visible":false,"focused":99999,"lastInputAgo":5}"#)
        #expect(await web.response(to: 4)?["ok"] == .bool(true))
        let report = try #require(client.frontEndPresence.values.first)
        #expect(!report.visible)
        #expect(report.focused == nil)
        #expect(!client.isReadingInFrontEnd(a))
    }

    // MARK: Scopes

    @Test func newRequestsFollowScopes() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let readToken = "read-token-0123456789abcdef"
        let notifyToken = "notify-token-0123456789abcd"
        let relay = try await startRelay(for: client, path: path) {
            $0.tokens = [.init(name: "dash", value: readToken, scope: .read), .init(name: "push", value: notifyToken, scope: .notify)]
        }
        defer { await relay.stop(reason: "done") }
        let bidA = try #require(client.buffers[a]?.bid)

        let (reader, _) = try await attach(path, token: readToken)
        defer { await reader.close() }
        reader.send(#"{"id":3,"type":"members","bid":\#(bidA)}"#)
        #expect(await reader.response(to: 3)?["ok"] == .bool(true))
        reader.send(#"{"id":4,"type":"list.query","server":"test"}"#)
        #expect(await reader.response(to: 4)?["ok"] == .bool(true))
        reader.send(#"{"id":5,"type":"presence","visible":false}"#)
        #expect(await reader.response(to: 5)?["ok"] == .bool(true))
        reader.send(#"{"id":6,"type":"complete","bid":\#(bidA),"text":"m"}"#)
        #expect(await reader.closeCode() == 4003)

        let (pusher, _) = try await attach(path, token: notifyToken)
        defer { await pusher.close() }
        pusher.send(#"{"id":3,"type":"presence","visible":true}"#)
        #expect(await pusher.response(to: 3)?["ok"] == .bool(true))
        pusher.send(#"{"id":4,"type":"buffer.open","server":"test","nick":"carol"}"#)
        #expect(await pusher.closeCode() == 4003)
        #expect(client.buffers[.query(server: "test", nick: "carol")] == nil)

        let (other, _) = try await attach(path, token: notifyToken)
        defer { await other.close() }
        other.send(#"{"id":3,"type":"members","bid":\#(bidA)}"#)
        #expect(await other.closeCode() == 4003)
        // Each front-end's presence went when it closed.
        _ = await eventually { client.frontEndPresence.isEmpty }
        #expect(client.frontEndPresence.isEmpty)
    }
}

struct AttachFailed: Error {}

fileprivate extension JSONValue {
    subscript(index: Int) -> JSONValue? {
        if case .array(let items) = self, items.indices.contains(index) { return items[index] }
        return nil
    }
}
