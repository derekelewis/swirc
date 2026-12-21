import Foundation
import IRCProtocol
import RelayProtocol
import Testing
import TerminalUI
@testable import SwircCore

/// Applies core events to a snapshot the way a front-end would, including the rule that a
/// line after the read marker adds to the unread count for its level.
struct EventReducer {
    var state: CoreSnapshot

    mutating func apply(_ event: CoreEvent) {
        switch event {
        case .server(let server):
            if let i = state.servers.firstIndex(where: { $0.name == server.name }) {
                state.servers[i] = server
            } else {
                state.servers.append(server)
            }
        case .serverRemoved(let name):
            state.servers.removeAll { $0.name == name }
            state.lists[name] = nil
        case .windows(let windows):
            state.windows = windows
        case .buffer(let buffer):
            if let i = state.buffers.firstIndex(where: { $0.bid == buffer.bid }) {
                state.buffers[i] = buffer
            } else {
                state.buffers.append(buffer)
                state.buffers.sort { $0.bid < $1.bid }
                state.lines[buffer.bid] = state.lines[buffer.bid] ?? []
                if buffer.kind == .channel { state.members[buffer.bid] = state.members[buffer.bid] ?? [] }
            }
        case .bufferClosed(let bid):
            state.buffers.removeAll { $0.bid == bid }
            state.lines[bid] = nil
            state.members[bid] = nil
        case .bufferRead(let bid, let read, let unread):
            guard let i = state.buffers.firstIndex(where: { $0.bid == bid }) else {
                Issue.record("read marker for unknown buffer \(bid)")
                return
            }
            state.buffers[i].read = read
            state.buffers[i].unread = unread
        case .line(let line):
            guard let i = state.buffers.firstIndex(where: { $0.bid == line.bid }) else {
                Issue.record("line for unknown buffer \(line.bid)")
                return
            }
            guard let id = line.id else {
                Issue.record("a line event without an id")
                return
            }
            state.lines[line.bid, default: []].append(line)
            state.buffers[i].lastLine = id
            if id > state.buffers[i].read.line { state.buffers[i].unread.add(line.level) }
        case .members(let bid, let members):
            state.members[bid] = members
        case .membersAdded(let bid, let members):
            for member in members {
                if state.members[bid, default: []].contains(where: { $0.nick == member.nick }) {
                    Issue.record("\(member.nick) added twice to \(bid)")
                }
                state.members[bid, default: []].append(member)
            }
        case .membersRemoved(let bid, let nicks):
            for nick in nicks where !(state.members[bid] ?? []).contains(where: { $0.nick == nick }) {
                Issue.record("\(nick) removed from \(bid) but was not there")
            }
            state.members[bid]?.removeAll { nicks.contains($0.nick) }
        case .membersChanged(let bid, let members):
            for member in members {
                guard let i = state.members[bid]?.firstIndex(where: { $0.nick == member.nick }) else {
                    Issue.record("\(member.nick) changed in \(bid) but was not there")
                    continue
                }
                state.members[bid]?[i] = member
            }
        case .listProgress(let server, let progress):
            state.lists[server] = progress
        case .presence(let presence):
            state.presence = presence
        case .notification:
            break
        }
    }
}

/// Collects the events a client sends.
@MainActor final class EventRecorder {
    var events: [CoreEvent] = []
}

/// Member order is the nick list's business; compare members as sets.
func normalized(_ snapshot: CoreSnapshot) -> CoreSnapshot {
    var copy = snapshot
    copy.members = copy.members.mapValues { $0.sorted { $0.nick < $1.nick } }
    return copy
}

/// Checks that the recorded events turn `start` into `end`, and reports the first difference.
func expectEventsMatch(_ start: CoreSnapshot, _ events: [CoreEvent], _ end: CoreSnapshot,
                       sourceLocation: SourceLocation = #_sourceLocation) {
    var reducer = EventReducer(state: start)
    for event in events { reducer.apply(event) }
    var replayed = normalized(reducer.state)
    let fresh = normalized(end)
    // Rings drop old lines; the replay keeps them all.
    for (bid, lines) in fresh.lines { replayed.lines[bid] = Array((replayed.lines[bid] ?? []).suffix(lines.count)) }
    #expect(replayed.servers == fresh.servers, sourceLocation: sourceLocation)
    #expect(replayed.windows == fresh.windows, sourceLocation: sourceLocation)
    #expect(replayed.buffers.map(\.bid) == fresh.buffers.map(\.bid), sourceLocation: sourceLocation)
    for (a, b) in zip(replayed.buffers, fresh.buffers) where a != b {
        Issue.record("buffer \(b.bid) \(b.key): replayed \(a), fresh \(b)", sourceLocation: sourceLocation)
    }
    #expect(replayed.lines == fresh.lines, sourceLocation: sourceLocation)
    for (bid, members) in fresh.members where replayed.members[bid] != members {
        Issue.record("members of \(bid): replayed \(replayed.members[bid] ?? []), fresh \(members)", sourceLocation: sourceLocation)
    }
    #expect(replayed.members.keys.sorted() == fresh.members.keys.sorted(), sourceLocation: sourceLocation)
    #expect(replayed.lists == fresh.lists, sourceLocation: sourceLocation)
}

@Suite(.serialized) @MainActor struct CoreEventTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")

    func feed(_ client: Client, _ server: ServerState, _ lines: [String]) throws {
        for raw in lines { client.handle(try #require(IRCMessage(parsing: raw)), server: server) }
    }

    /// The events from a scripted session, applied to the snapshot taken when the observer
    /// attached, give exactly the state of a fresh snapshot: nothing changed without an event.
    @Test func eventsMatchState() throws {
        let (client, _) = makeClient(port: 1, channels: [])
        let recorder = EventRecorder()
        client.addCoreObserver { recorder.events.append($0) }
        let start = client.coreSnapshot()
        #expect(start.buffers.isEmpty && start.servers.isEmpty)

        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        try feed(client, server, [
            ":irc.test 005 me PREFIX=(ov)@+ CHANTYPES=# NETWORK=TestNet :are supported",
            ":me!me@h JOIN #a",
            ":irc.test 353 me = #a :@me +bob carol",
            ":irc.test 366 me #a :End of /NAMES list.",
            ":irc.test 332 me #a :Hello topic",
            ":irc.test 333 me #a alice 1700000000",
            ":bob!b@h PRIVMSG #a :hi all",
            ":bob!b@h PRIVMSG #a :me: ping",
        ])
        client.flushCoreEvents()
        try feed(client, server, [
            ":carol!c@h NICK Carol",
            ":bob!b@h MODE #a +o Carol",
            ":dave!d@h JOIN #a",
            ":dave!d@h PART #a :bye",
            ":bob!b@h AWAY :gone",
        ])
        client.flushCoreEvents()
        try feed(client, server, [
            ":bob!b@h PRIVMSG me :private",
            ":bob!b@h NICK robert",
            ":robert!b@h PRIVMSG me :again",
            ":me!me@h JOIN #b",
            ":irc.test 353 me = #b :me " + (1...40).map { "x\($0)" }.joined(separator: " "),
            ":irc.test 366 me #b :End of /NAMES list.",
            ":me!me@h TOPIC #b :new topic",
            ":op!o@h KICK #b x1 :out",
            ":x2!x@h QUIT :gone",
            ":me!me@h MODE me +iw",
            ":irc.test 321 me Channel :Users Name",
            ":irc.test 322 me #big 120 :big channel",
            ":irc.test 322 me #small 3 :small channel",
        ])
        // The TUI reads #a, a front-end reads the query, and windows change.
        client.focus(try #require(client.windows(containing: a).first))
        let query = BufferID.query(server: "test", nick: "robert")
        client.markRead(query, upTo: client.lineSequence)
        client.runCommandLine("/window new merged")
        client.runCommandLine("/window add channel:test/#b")
        client.flushCoreEvents()
        try feed(client, server, [
            ":irc.test 323 me :End of /LIST",
            ":robert!b@h PRIVMSG #b :in b",
            ":me!me@h PART #b",
            ":robert!b@h PRIVMSG me :third",
        ])
        #expect(client.runFrontEndInput("/part", in: query, from: 1) == nil)
        server.lag = .milliseconds(42)
        server.status = .waitingToReconnect(Date(timeIntervalSince1970: 1_800_000_000))

        let end = client.coreSnapshot()
        expectEventsMatch(start, recorder.events, end)
        #expect(client.buffers[query] == nil)
        #expect(recorder.events.contains { if case .members = $0 { return true } else { return false } },
                "40 names at once go out as a whole list")
        #expect(recorder.events.contains { if case .membersAdded = $0 { return true } else { return false } })
        #expect(recorder.events.contains { if case .membersRemoved = $0 { return true } else { return false } })
        #expect(recorder.events.contains { if case .membersChanged = $0 { return true } else { return false } })
        #expect(recorder.events.contains { if case .listProgress(_, ListProgress(count: 2, receiving: false)) = $0 { return true } else { return false } })
    }

    /// A query keeps its bid when the nick changes, and front-ends hear the new key.
    @Test func renamedQueryKeepsItsBid() throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        let recorder = EventRecorder()
        client.addCoreObserver { recorder.events.append($0) }
        try feed(client, server, [":bob!b@h PRIVMSG me :hi"])
        let bid = try #require(client.buffers[.query(server: "test", nick: "bob")]?.bid)
        try feed(client, server, [":bob!b@h NICK robert"])
        #expect(client.buffers[.query(server: "test", nick: "robert")]?.bid == bid)
        let renamed = recorder.events.compactMap { event -> Relay.Buffer? in
            if case .buffer(let buffer) = event, buffer.bid == bid { return buffer } else { return nil }
        }
        #expect(renamed.map(\.key) == ["query:test/bob", "query:test/robert"])
    }

    /// With no observer, nothing is recorded or compared.
    @Test func noObserverNoHub() throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        #expect(client.eventHub == nil)
        let id = client.addCoreObserver { _ in }
        #expect(client.eventHub != nil)
        client.removeCoreObserver(id)
        #expect(client.eventHub == nil)
    }

    /// Hostile servers cannot make state change without events either.
    @Test func eventsMatchStateUnderHostileInput() throws {
        var rng = SplitMix64(seed: 4)
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        let recorder = EventRecorder()
        client.addCoreObserver { recorder.events.append($0) }
        let numerics = ["001", "005", "221", "301", "305", "306", "321", "322", "323", "324", "329", "332", "333", "353",
                        "366", "401", "433", "730", "731", "900"]
        for (phase, tokens) in hostileISupports.enumerated() {
            let start = client.coreSnapshot()
            recorder.events.removeAll()
            var support = ISupport()
            support.apply(tokens)
            server.isupport = support
            try feed(client, server, [":me!me@h JOIN #a", ":me!me@h JOIN #b", ":bob!b@h JOIN #a",
                                      ":irc.test 353 me = #a :@me +bob ~&@%+x !weird", ":irc.test 366 me #a :End"])
            for round in 0..<600 {
                let command = round % 3 == 0 ? numerics.pick(&rng) : hostileCommands.pick(&rng)
                client.handle(hostileMessage(command, &rng), server: server)
                if round % 50 == 0 { client.flushCoreEvents() }
                if round % 120 == 0, let window = client.windows.dropFirst(Int(rng.next() % 3)).first {
                    client.focus(window)
                }
            }
            // The snapshot flushes pending changes, so take it before reading the events.
            let end = client.coreSnapshot()
            expectEventsMatch(start, recorder.events, end)
            #expect(!recorder.events.isEmpty, "phase \(phase)")
        }
    }
}
