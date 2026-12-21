import Foundation
import IRCProtocol
import RelayProtocol
import Testing
import TerminalUI
@testable import SwircCore

@Suite(.serialized) @MainActor struct ReadMarkerTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")

    /// A started client with #a and #b joined, fed lines directly.
    func joinedClient(statePath: String? = nil) throws -> (Client, ServerState) {
        let (client, _) = makeClient(port: 1, channels: [])
        client.environment.statePath = statePath
        if let statePath { client.state = PersistentState.load(path: statePath) }
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        feed(client, server, [":me!me@h JOIN #a", ":irc.test 366 me #a :End", ":me!me@h JOIN #b", ":irc.test 366 me #b :End"])
        return (client, server)
    }

    func feed(_ client: Client, _ server: ServerState, _ lines: [String]) {
        for raw in lines { client.handle(IRCMessage(parsing: raw)!, server: server) }
    }

    @Test func linesAfterTheMarkerCountByLevel() throws {
        let (client, server) = try joinedClient()
        client.focus(client.statusWindow)
        let buffer = try #require(client.buffers[a])
        var expected = buffer.unread
        feed(client, server, [":bob!b@h JOIN #a", ":bob!b@h PRIVMSG #a :hello", ":bob!b@h PRIVMSG #a :me: hi"])
        expected.events += 1
        expected.messages += 1
        expected.highlights += 1
        #expect(buffer.unread == expected)
        client.say("my own words", to: a)
        #expect(buffer.unread == expected, "own lines never count")
        #expect(buffer.lines.last?.level == Activity.none)
    }

    /// Showing a buffer in the TUI reads it; marking it read from a front-end clears the TUI's
    /// activity list too.
    @Test func readingAnywhereClearsActivity() throws {
        let (client, server) = try joinedClient()
        let windowA = try #require(client.windows(containing: a).first)
        let windowB = try #require(client.windows(containing: b).first)
        client.focus(client.statusWindow)
        feed(client, server, [":bob!b@h PRIVMSG #a :hello", ":bob!b@h PRIVMSG #b :me: look"])
        #expect(windowA.activity == .messages)
        #expect(windowB.activity == .highlight)

        // The web app shows #b.
        let bufferB = try #require(client.buffers[b])
        #expect(client.markRead(b, upTo: bufferB.lastSeq))
        #expect(bufferB.unread == Relay.Unread())
        #expect(windowB.activity == .none)
        #expect(windowA.activity == .messages)

        // The TUI shows #a.
        client.focus(windowA)
        let bufferA = try #require(client.buffers[a])
        #expect(bufferA.readSeq == bufferA.lastSeq)
        #expect(bufferA.unread == Relay.Unread())

        // Lines while #a is on screen are read at the next frame; leaving it leaves nothing unread.
        feed(client, server, [":bob!b@h PRIVMSG #a :still here"])
        _ = client.screen()
        client.focus(windowB)
        #expect(windowA.activity == .none)
        #expect(bufferA.unread == Relay.Unread())
    }

    @Test func markersOnlyMoveForward() throws {
        let (client, server) = try joinedClient()
        client.focus(client.statusWindow)
        feed(client, server, [":bob!b@h PRIVMSG #a :one", ":bob!b@h PRIVMSG #a :two", ":bob!b@h PRIVMSG #a :me: three"])
        let buffer = try #require(client.buffers[a])
        let lines = buffer.lines.elements
        let one = try #require(lines.first { $0.text == "one" })
        #expect(client.markRead(a, upTo: one.seq))
        #expect(buffer.unread == Relay.Unread(messages: 1, highlights: 1))
        #expect(buffer.readTime == one.time)
        #expect(!client.markRead(a, upTo: one.seq - 1), "a marker never moves back")
        #expect(!client.markRead(a, upTo: one.seq))
        #expect(buffer.readSeq == one.seq)
        // A line number past the newest line stops at the newest.
        #expect(client.markRead(a, upTo: Int.max))
        #expect(buffer.readSeq == client.lineSequence)
        #expect(buffer.unread == Relay.Unread())
    }

    /// The TUI reads nothing while the terminal is in the background or the view is scrolled up.
    @Test func unfocusedOrScrolledTerminalReadsNothing() throws {
        let (client, server) = try joinedClient()
        let windowA = try #require(client.windows(containing: a).first)
        client.focus(windowA)
        let buffer = try #require(client.buffers[a])
        client.handleInput(.focus(false))
        feed(client, server, [":bob!b@h PRIVMSG #a :while away"])
        _ = client.screen()
        #expect(buffer.unread == Relay.Unread(messages: 1))
        client.handleInput(.focus(true))
        #expect(buffer.unread == Relay.Unread())

        windowA.scrollOffset = 5
        feed(client, server, [":bob!b@h PRIVMSG #a :while scrolled"])
        _ = client.screen()
        #expect(buffer.unread == Relay.Unread(messages: 1))
        windowA.scrollOffset = 0
        _ = client.screen()
        #expect(buffer.unread == Relay.Unread())
    }

    @Test func markersAreSavedAndRestoredByKey() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("state.json").path
        let (client, server) = try joinedClient(statePath: path)
        client.focus(client.statusWindow)
        feed(client, server, ["@time=2026-12-21T05:57:04.512Z :bob!b@h PRIVMSG #a :hello"])
        let time = try #require(client.buffers[a]?.lines.last?.time)
        client.markRead(a, upTo: client.lineSequence)
        #expect(client.stateSaveTask != nil, "the save waits")
        #expect(!FileManager.default.fileExists(atPath: path))
        client.saveReadMarkersNow()
        #expect(client.stateSaveTask == nil)
        #expect(PersistentState.load(path: path).readMarkers["channel:test/#a"] == time)

        let (restarted, _) = try joinedClient(statePath: path)
        #expect(restarted.buffers[a]?.readTime == time)
        #expect(restarted.buffers[b]?.readTime == nil)
    }

    @Test func savedMarkersAreCapped() {
        var state = PersistentState()
        for i in 0..<10 { state.readMarkers["query:test/n\(i)"] = Date(timeIntervalSince1970: Double(i)) }
        state.trimReadMarkers(to: 3)
        #expect(state.readMarkers.keys.sorted() == ["query:test/n7", "query:test/n8", "query:test/n9"])
    }

    /// A state file from before read markers still loads, keeping everything else.
    @Test func oldStateFilesLoad() throws {
        let json = #"{"ignores":["spam"],"notifyAdded":["alice"]}"#
        let state = try JSONDecoder().decode(PersistentState.self, from: Data(json.utf8))
        #expect(state.ignores == ["spam"])
        #expect(state.readMarkers.isEmpty)
    }

    /// Desktop notifications skip a buffer the user is reading in a front-end.
    @Test func noDesktopNotificationForWhatAFrontEndShows() throws {
        let (client, capture) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        feed(client, server, [":me!me@h JOIN #a", ":me!me@h JOIN #b"])
        client.focus(client.statusWindow)
        client.updatePresence(of: 7, visible: true, focused: a, lastInputAgo: .seconds(3))
        feed(client, server, [":bob!b@h PRIVMSG #a :me: seen in the web app"])
        #expect(capture.writes.isEmpty)
        feed(client, server, [":bob!b@h PRIVMSG #b :me: not shown anywhere"])
        #expect(capture.writes.count == 1)
        client.updatePresence(of: 7, visible: false, focused: a, lastInputAgo: nil)
        feed(client, server, [":bob!b@h PRIVMSG #a :me: tab hidden"])
        #expect(capture.writes.count == 2)
        client.removePresence(of: 7)
        #expect(client.frontEndPresence.isEmpty)
    }

    @Test func keysAndFocusAreTracked() {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        #expect(client.lastInputTime == nil)
        client.handleInput(.key(KeyPress(.character("x"))))
        #expect(client.lastInputTime != nil)
        client.handleInput(.focus(false))
        #expect(!client.terminalFocused)
    }

    /// Front-ends query the channel list without touching the TUI browser's filter or order.
    @Test func listQueriesLeaveTheBrowserAlone() {
        let list = ChannelListState()
        list.add(name: "#swift", users: 50, topic: "Swift talk")
        list.add(name: "#rust", users: 80, topic: "Rust")
        list.add(name: "#swiftui", users: 5, topic: "Views")
        list.filter = "rust"
        let browser = list.visibleEntries()
        let query = list.indices(matching: ListQuery(filter: "swift", minUsers: 10, sort: .name))
        #expect(query.map { list.entries[$0].name } == ["#swift"])
        #expect(list.indices(matching: ListQuery()).map { list.entries[$0].name } == ["#rust", "#swift", "#swiftui"])
        #expect(list.filter == "rust")
        #expect(list.visibleEntries() == browser)
    }
}
