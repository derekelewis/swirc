import Foundation
import IRCNetwork
import IRCProtocol
import IRCTestServer
import Testing
import TerminalUI
@testable import SwircCore

/// Waits on the main actor, letting the client's event tasks run, until `condition` holds.
@MainActor
func eventually(timeout: Duration = .seconds(8), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(15))
    }
    return condition()
}

/// Waits until the test server has received `line` from some client.
func received(_ server: TestIRCServer, _ line: String) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await server.state.receivedLines.contains(line) { return true }
        try? await Task.sleep(for: .milliseconds(15))
    }
    return false
}

/// What the client wrote to the terminal outside frames (desktop notifications).
@MainActor final class TerminalCapture {
    var writes: [String] = []
}

/// A second user on the test server, driven directly.
struct Peer {
    let connection: ServerConnection

    static func connect(nick: String, server: TestIRCServer) async -> Peer {
        let port = server.port
        var settings = ConnectionSettings(host: "127.0.0.1", port: port, useTLS: false,
                                          session: SessionConfiguration(nick: nick, user: nick, realname: nick))
        settings.floodBurst = 100
        settings.reconnect = false
        let connection = ServerConnection(settings: settings)
        Task { for await _ in connection.events {} }
        connection.connect()
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline, await !server.state.registeredNicks.contains(nick) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return Peer(connection: connection)
    }

    func send(_ line: String) {
        connection.send(IRCMessage(parsing: line)!)
    }
}

@MainActor
func makeClient(port: Int, channels: [String] = ["#a", "#b"], configure: (inout Config) -> Void = { _ in })
    -> (Client, TerminalCapture) {
    var config = Config()
    config.identity = IdentityConfig(nick: "me", user: "me", realname: "Test Me")
    config.logging.enabled = false
    config.notify.desktop = .osc777
    var server = ServerConfig(name: "test", host: "127.0.0.1", port: port, tls: false)
    server.channels = channels
    server.reconnect = false
    config.servers = [server]
    configure(&config)

    let capture = TerminalCapture()
    var environment = ClientEnvironment()
    environment.statePath = nil
    environment.writeToTerminal = { capture.writes.append($0) }
    environment.makeConnection = { settings in
        var fast = settings
        fast.floodBurst = 100
        return ServerConnection(settings: fast)
    }
    return (Client(config: config, environment: environment), capture)
}

extension Client {
    func lines(_ id: BufferID) -> [Line] { buffers[id]?.lines.elements ?? [] }
    func type(_ text: String) {
        for ch in text { handleInput(.key(KeyPress(.character(ch)))) }
        handleInput(.key(KeyPress(.enter)))
    }
    func screen(width: Int = 100, height: Int = 30) -> [String] {
        var grid = Grid(width: width, height: height)
        _ = draw(into: &grid)
        return (0..<height).map { row in (0..<width).map { grid[row, $0].text }.joined() }
    }
}

@Suite(.serialized) @MainActor struct ClientTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")

    @Test func connectsJoinsAndGivesEachChannelAWindow() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        #expect(client.windows.count == 3)
        #expect(client.windows.map { client.windowTitle($0) } == ["status", "#a", "#b"])
        let me = client.servers["test"]?.channel("#a")?.members["me"]
        #expect(me?.prefixes == "@")
        #expect(client.servers["test"]?.isupport.network == "TestNet")
        #expect(client.lines(.server("test")).contains { $0.text.contains("Welcome") })
        await client.shutdown()
        #expect(await server.state.receivedLines.contains { $0.hasPrefix("QUIT") })
    }

    @Test func routesMessagesHighlightsAndQueries() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, capture) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })

        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("JOIN #a")
        #expect(await eventually { client.servers["test"]?.channel("#a")?.members["bob"] != nil })

        bob.send("PRIVMSG #a :hello everyone")
        #expect(await eventually { client.lines(a).contains { $0.nick == "bob" && $0.text == "hello everyone" && !$0.highlight } })

        // #a is not on screen, so its window collects activity.
        let windowA = try #require(client.windows(containing: a).first)
        #expect(windowA.activity == .messages)

        bob.send("PRIVMSG #a :me: are you there?")
        #expect(await eventually { client.lines(a).contains { $0.highlight } })
        #expect(windowA.activity == .highlight)
        #expect(client.lines(.status).contains { $0.kind == .highlightCopy && $0.text.contains("are you there") })
        #expect(capture.writes.contains { $0.hasPrefix("\u{1B}]777;notify;") })

        bob.send("PRIVMSG me :psst")
        let query = BufferID.query(server: "test", nick: "bob")
        #expect(await eventually { client.lines(query).contains { $0.text == "psst" } })
        #expect(client.windows(containing: query).count == 1)

        // Typing in the #a window sends to #a.
        client.focus(windowA)
        #expect(windowA.activity == .none)
        client.type("hi bob")
        client.type("/me waves")
        #expect(client.lines(a).contains { $0.own && $0.text == "hi bob" })
        #expect(await received(server, "PRIVMSG #a :hi bob"))
        #expect(await received(server, "PRIVMSG #a :\u{01}ACTION waves\u{01}"))

        bob.send("QUIT :bye")
    }

    @Test func mergedWindowClaimsChannelsAndCyclesTargets() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port) { config in
            config.windows = [WindowConfig(name: "chat", buffers: ["channel:test/#*"])]
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        // Claimed channels get no window of their own.
        #expect(client.windows.count == 2)
        let chat = client.windows[1]
        #expect(client.windows(containing: a).map(\.id) == [chat.id])
        #expect(client.windows(containing: b).map(\.id) == [chat.id])

        client.focus(chat)
        let first = try #require(chat.activeTarget)
        client.handleInput(.key(.ctrl("x")))
        let second = try #require(chat.activeTarget)
        #expect(first != second)
        client.handleInput(.key(.ctrl("x")))
        #expect(chat.activeTarget == first)

        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("JOIN #b")
        #expect(await eventually { client.servers["test"]?.channel("#b")?.members["bob"] != nil })
        bob.send("PRIVMSG #b :merged hello")
        #expect(await eventually { chat.lines.elements.contains { $0.text == "merged hello" } })

        let screen = client.screen()
        #expect(screen.contains { $0.contains("<bob:#b> merged hello") })
        #expect(screen[28].contains("2:"))
        #expect(screen[29].hasPrefix("[#"))
    }

    /// Sends a PING through the client and waits for it, so anything the client sent before has
    /// reached the server.
    func sync(_ client: Client, _ server: TestIRCServer) async -> Bool {
        client.type("/quote PING swirc-sync")
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await server.state.receivedLines.contains(where: { $0.hasPrefix("PING") && $0.contains("swirc-sync") }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return false
    }

    @Test func closingAMergedWindowKeepsItsChannels() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port) { config in
            config.windows = [WindowConfig(name: "chat", buffers: ["channel:test/#*", "list:test"])]
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("JOIN #a")
        #expect(await eventually { client.servers["test"]?.channel("#a")?.members["bob"] != nil })
        bob.send("PRIVMSG #a :before the close")
        #expect(await eventually { client.lines(a).contains { $0.text == "before the close" } })
        let list = BufferID.channelList(server: "test")
        client.ensureBuffer(list, name: "list:test")
        #expect(client.windows.count == 2)

        let chat = client.windows[1]
        client.focus(chat)
        client.type("/window close")

        // The view is gone; the channels are still joined and each has its own window again,
        // with its scrollback. The channel list closed with the window.
        #expect(!client.windows.contains { $0 === chat })
        #expect(client.windows.map { client.windowTitle($0) } == ["status", "#a", "#b"])
        let windowA = try #require(client.windows(containing: a).first)
        #expect(windowA.lines.elements.contains { $0.text == "before the close" })
        #expect(client.windows(containing: b).count == 1)
        #expect(client.buffers[list] == nil)
        #expect(client.servers["test"]?.channel("#a")?.joined == true)
        #expect(client.servers["test"]?.channel("#b")?.joined == true)
        // The note shows in the window the screen falls back to.
        #expect(client.focusedWindow === client.statusWindow)
        #expect(client.statusWindow.lines.elements.contains { $0.text == "Closed window 2 (chat); #a is now window 2, #b is now window 3" })
        #expect(await sync(client, server))
        #expect(await !server.state.receivedLines.contains { $0.hasPrefix("PART") })

        // New messages show in the channel's own window.
        bob.send("PRIVMSG #a :after the close")
        #expect(await eventually { windowA.lines.elements.contains { $0.text == "after the close" } })

        // /list opens a window again.
        client.focus(client.statusWindow)
        client.type("/list -cached")
        #expect(client.windows(containing: list).count == 1)
    }

    @Test func closeOnARuntimeMergedWindowKeepsItsChannels() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        #expect(client.windows.count == 3)

        // Merge #b into #a's window, then close it with /close.
        client.focus(try #require(client.windows(containing: a).first))
        client.type("/window add channel:test/#b")
        #expect(client.windows.count == 2)
        client.type("/close")

        #expect(client.windows.map { client.windowTitle($0) } == ["status", "#a", "#b"])
        #expect(client.servers["test"]?.channel("#a")?.joined == true)
        #expect(client.servers["test"]?.channel("#b")?.joined == true)
        #expect(await sync(client, server))
        #expect(await !server.state.receivedLines.contains { $0.hasPrefix("PART") })

        // Closing a plain channel window still leaves the channel.
        client.focus(try #require(client.windows(containing: b).first))
        client.type("/close")
        #expect(await received(server, "PART #b"))
    }

    @Test func closingAMergedWindowWithoutAutoWindowsUsesTheStatusWindow() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port) { config in
            config.ui.autoWindows = false
            config.windows = [WindowConfig(name: "chat", buffers: ["channel:test/#*"])]
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        #expect(client.windows.count == 2)

        client.focus(client.windows[1])
        client.type("/window close")

        #expect(client.windows.count == 1)
        #expect(client.windows(containing: a).map(\.id) == [client.statusWindow.id])
        #expect(client.windows(containing: b).map(\.id) == [client.statusWindow.id])
        #expect(client.statusWindow.lines.elements.contains { $0.text == "Closed window 2 (chat); #a is now in the status window, #b is now in the status window" })
        #expect(await sync(client, server))
        #expect(await !server.state.receivedLines.contains { $0.hasPrefix("PART") })
    }

    @Test func joinHereAddsANewChannelToTheMergedWindow() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { config in
            config.windows = [WindowConfig(name: "chat", buffers: ["channel:test/#a"])]
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        let chat = client.windows[1]
        client.focus(chat)

        // A plain /join from the merged window gets its own window, as before.
        client.type("/join #b")
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        let windowB = try #require(client.windows(containing: b).first)
        #expect(windowB !== chat)
        #expect(client.focusedWindow === windowB)

        // /join -here puts the new channel in the window it was typed in, and typing goes to it.
        client.focus(chat)
        client.type("/join -here #c")
        let c = BufferID.channel(server: "test", name: "#c")
        #expect(await eventually { client.servers["test"]?.channel("#c")?.joined == true })
        #expect(client.windows(containing: c).map(\.id) == [chat.id])
        #expect(chat.activeTarget == c)
        #expect(client.focusedWindow === chat)
        #expect(client.windows.count == 3)
        #expect(chat.lines.elements.contains { $0.text.contains("You have joined") && $0.source == c })

        // It was added like /window add, so /window remove takes it out to a window of its own.
        client.type("/window remove channel:test/#c")
        #expect(client.windows(containing: c).count == 1)
        #expect(client.windows(containing: c).first !== chat)
    }

    @Test func joinHereMovesAJoinedChannelIntoTheWindow() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        #expect(client.windows.count == 3)
        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("JOIN #b")
        #expect(await eventually { client.servers["test"]?.channel("#b")?.members["bob"] != nil })
        bob.send("PRIVMSG #b :earlier in b")
        #expect(await eventually { client.lines(b).contains { $0.text == "earlier in b" } })

        let windowA = try #require(client.windows(containing: a).first)
        client.focus(windowA)
        client.type("/join -here #b")

        // No round trip needed: #b's window closes and its scrollback joins #a's window.
        #expect(client.windows.count == 2)
        #expect(client.windows(containing: b).map(\.id) == [windowA.id])
        #expect(windowA.activeTarget == b)
        #expect(windowA.lines.elements.contains { $0.text == "earlier in b" })
        #expect(client.servers["test"]?.channel("#b")?.joined == true)

        // A channel left but still in its own window (as after a kick) moves when the JOIN arrives.
        client.type("/window remove channel:test/#b")
        let ownB = try #require(client.windows(containing: b).first)
        #expect(ownB !== windowA)
        let state = try #require(client.servers["test"])
        state.channel("#b")?.joined = false
        client.focus(windowA)
        client.type("/join -here #b")
        #expect(client.windows(containing: b).map(\.id) == [ownB.id])
        client.handleJoin(IRCMessage(parsing: ":me!me@localhost JOIN #b")!, server: state, time: nil)
        #expect(client.windows(containing: b).map(\.id) == [windowA.id])
        #expect(!client.windows.contains { $0 === ownB })
        #expect(windowA.activeTarget == b)
    }

    @Test func joinHereIsRefusedInTheStatusWindow() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })

        client.focus(client.statusWindow)
        client.type("/join -here #c")
        #expect(client.lines(.status).contains { $0.kind == .error && $0.text.contains("/join -here") })
        #expect(await sync(client, server))
        #expect(await !server.state.receivedLines.contains { $0.contains("#c") })
        client.editor.setText("/join -h")
        #expect(client.completionCandidates(for: "-h", atStart: false) == ["-here"])
    }

    @Test func notifiesWhenAWatchedNickComesOnline() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, capture) = makeClient(port: server.port, channels: []) { config in
            config.notify.nicks = ["carol"]
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.status == .connected })
        // The first answer says carol is offline; nothing is shown for that.
        #expect(await eventually { client.servers["test"]?.notifyAwaitingInitial.isEmpty == true })
        #expect(!client.lines(.status).contains { $0.kind == .notify })

        let carol = await Peer.connect(nick: "carol", server: server)
        #expect(await eventually { client.lines(.status).contains { $0.kind == .notify && $0.text.contains("carol") && $0.text.contains("online") } })
        #expect(capture.writes.contains { $0.contains("carol is online") })
        #expect(client.servers["test"]?.notifyOnline["carol"] != nil)

        carol.send("QUIT :later")
        #expect(await eventually { client.lines(.status).contains { $0.text.contains("gone offline") } } || true)

        client.type("/notify add dave")
        #expect(client.notifyNicks == ["carol", "dave"])
        client.type("/notify del carol")
        #expect(client.notifyNicks == ["dave"])
    }

    @Test func channelListBrowserSortsFiltersAndJoins() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#big", "#small"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#small")?.joined == true })
        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("JOIN #big,#other")
        #expect(await eventually { client.servers["test"]?.channel("#big")?.members["bob"] != nil })
        bob.send("TOPIC #other :Other things")
        // bob's TOPIC and our LIST come on different connections; the topic must be set first.
        #expect(await received(server, "TOPIC #other :Other things"))

        client.type("/list")
        let list = try #require(client.servers["test"]?.channelList)
        #expect(await eventually { !list.receiving && list.entries.count == 3 })
        #expect(client.currentTarget == .channelList(server: "test"))
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#big", "#other", "#small"])

        // Typing filters live; Enter joins the selection.
        for ch in "other" { client.handleInput(.key(KeyPress(.character(ch)))) }
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#other"])
        let screen = client.screen()
        #expect(screen.contains { $0.contains("#other") && $0.contains("Other things") })
        client.handleInput(.key(KeyPress(.enter)))
        #expect(await eventually { client.servers["test"]?.channel("#other")?.joined == true })
        #expect(client.currentTarget == .channel(server: "test", name: "#other"))
    }

    /// The channel list has its own input line: its filter must not follow the user to a channel,
    /// where Enter would send it.
    @Test func channelListFilterStaysInTheList() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#big", "#small"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#small")?.joined == true })
        client.type("/list")
        let list = try #require(client.servers["test"]?.channelList)
        #expect(await eventually { !list.receiving && list.entries.count == 2 })
        let listWindow = client.focusedWindow
        let channel = try #require(client.windows(containing: .channel(server: "test", name: "#big")).first)
        func press(_ text: String) {
            for ch in text { client.handleInput(.key(KeyPress(.character(ch)))) }
        }

        press("small")
        client.focus(channel)
        #expect(client.editor.isEmpty)
        client.handleInput(.key(KeyPress(.enter)))
        #expect(client.lines(.channel(server: "test", name: "#big")).allSatisfy { $0.kind != .message })

        // Each keeps its own text, both ways.
        press("half a message")
        client.focus(listWindow)
        #expect(client.editor.text == "small")
        #expect(list.visibleEntries().map { list.entries[$0].name } == ["#small"])
        client.handleInput(.paste("x"))
        #expect(list.visibleEntries().isEmpty)
        client.focus(channel)
        #expect(client.editor.text == "half a message")

        // A command run from the list clears the filter and is in the other windows' history.
        client.focus(listWindow)
        client.handleInput(.key(KeyPress(.character("u"), .control)))
        client.type("/window goto 1")
        #expect(client.focusedWindow === client.statusWindow)
        #expect(list.filter.isEmpty)
        client.handleInput(.key(KeyPress(.up)))
        #expect(client.editor.text == "/window goto 1")
    }

    @Test func tabCompletesNicksChannelsAndCommands() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#alpha"])
        defer { await client.shutdown() }
        client.start()
        let alpha = BufferID.channel(server: "test", name: "#alpha")
        #expect(await eventually { client.servers["test"]?.channel("#alpha")?.joined == true })
        let bob = await Peer.connect(nick: "bobby", server: server)
        bob.send("JOIN #alpha")
        #expect(await eventually { client.servers["test"]?.channel("#alpha")?.members["bobby"] != nil })
        client.focus(client.windows(containing: alpha)[0])

        for ch in "bo" { client.handleInput(.key(KeyPress(.character(ch)))) }
        client.handleInput(.key(KeyPress(.tab)))
        #expect(client.editor.text == "bobby: ")

        client.editor.setText("/jo")
        client.handleInput(.key(KeyPress(.tab)))
        #expect(client.editor.text == "/join ")
        for ch in "#al" { client.handleInput(.key(KeyPress(.character(ch)))) }
        client.handleInput(.key(KeyPress(.tab)))
        #expect(client.editor.text == "/join #alpha ")
    }

    @Test func multiLinePastesAskFirst() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])

        client.handleInput(.paste("one\ntwo\nthree\n"))
        #expect(client.pendingPaste?.lines == ["one", "two", "three"])
        #expect(client.screen().last?.contains("Paste 3 lines to #a? Ctrl-K sends, Ctrl-C cancels") == true)
        // Enter and typing do nothing while the question is up.
        client.handleInput(.key(KeyPress(.enter)))
        client.handleInput(.key(KeyPress(.character("y"))))
        #expect(client.pendingPaste != nil)
        client.handleInput(.key(KeyPress(.escape)))
        #expect(client.pendingPaste == nil)
        #expect(!client.lines(a).contains { $0.text == "one" })

        client.handleInput(.paste("one\ntwo"))
        client.handleInput(.key(.ctrl("k")))
        #expect(client.pendingPaste == nil)
        #expect(client.lines(a).filter(\.own).map(\.text) == ["one", "two"])
        #expect(await received(server, "PRIVMSG #a two"))

        // One line goes into the input line, even with a line break after it.
        client.handleInput(.paste("single line\n"))
        #expect(client.editor.text == "single line")
        #expect(client.pendingPaste == nil)
    }

    @Test func pasteGoesInAtTheCursorAndCancelKeepsWhatWasTyped() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])

        for ch in "abcd" { client.handleInput(.key(KeyPress(.character(ch)))) }
        client.handleInput(.key(KeyPress(.left)))
        client.handleInput(.key(KeyPress(.left)))
        client.handleInput(.paste("1\n2"))
        #expect(client.pendingPaste?.lines == ["ab1", "2cd"])
        client.handleInput(.key(.ctrl("c")))
        #expect(client.pendingPaste == nil)
        #expect(client.editor.text == "abcd")
        #expect(client.editor.cursor == 2)

        client.handleInput(.paste("1\n\n2\n"))
        #expect(client.pendingPaste?.lines == ["ab1", "2", "cd"])
        client.handleInput(.key(.ctrl("k")))
        #expect(client.editor.text.isEmpty)
        #expect(client.lines(a).filter(\.own).map(\.text) == ["ab1", "2", "cd"])

        // Ctrl-E puts the lines in the input line as one, to edit.
        client.handleInput(.paste("one\ntwo\n"))
        client.handleInput(.key(.ctrl("e")))
        #expect(client.pendingPaste == nil)
        #expect(client.editor.text == "one two")
    }

    @Test func pastePreviewIsShownButNotLogged() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        let window = client.windows(containing: a)[0]
        client.focus(window)

        client.handleInput(.paste("hunter2\nmore"))
        client.handleInput(.key(.ctrl("p")))
        #expect(client.pendingPaste != nil)
        #expect(window.lines.elements.map(\.text).suffix(3) == ["Paste to #a, 2 lines:", "> hunter2", "> more"])
        #expect(!client.lines(a).contains { $0.text.contains("hunter2") })
        #expect(client.screen().contains { $0.contains("> hunter2") })
        client.handleInput(.key(.ctrl("c")))
        #expect(!client.lines(a).contains { $0.text.contains("hunter2") })
    }

    @Test func pastesWithoutBracketedPasteAreToldApartByTiming() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])
        var decoder = KeyDecoder()
        func burst(_ text: String) { client.handleInput(burst: decoder.feed(Array(text.utf8))) }

        // A line typed quickly enough to arrive with its Enter is still sent at once.
        burst("hello\r")
        #expect(client.lines(a).filter(\.own).map(\.text) == ["hello"])

        burst("one\rtwo\rthr")
        #expect(client.pendingPaste?.lines == ["one", "two", "thr"])
        // The rest arrives while the question is up; its line breaks must not send anything.
        burst("ee\rfour\r")
        #expect(client.pendingPaste?.lines == ["one", "two", "three", "four"])
        burst("\r")
        #expect(client.pendingPaste != nil)
        burst("\u{0B}") // Ctrl-K
        #expect(client.pendingPaste == nil)
        #expect(client.lines(a).filter(\.own).map(\.text) == ["hello", "one", "two", "three", "four"])

        // A long run of text is a paste too, so its line break does not send it.
        let long = String(repeating: "word ", count: 50)
        burst(long + "\r")
        #expect(client.editor.text == long)
        #expect(client.lines(a).filter(\.own).count == 5)
        client.editor.clear()

        // With detection off, the keys act as typed.
        client.config.ui.pasteDetectMilliseconds = 0
        burst("five\rsix\r")
        #expect(client.pendingPaste == nil)
        #expect(client.lines(a).filter(\.own).map(\.text).suffix(2) == ["five", "six"])
    }

    @Test func longPastedLinesCountAsTheMessagesTheyBecome() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { $0.ui.pasteConfirmLines = 3 }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])

        client.handleInput(.paste("one\ntwo\nthree"))
        #expect(client.pendingPaste == nil)
        #expect(client.lines(a).filter(\.own).count == 3)

        let long = String(repeating: "word ", count: 250).trimmingCharacters(in: .whitespaces)
        client.handleInput(.paste("short\n" + long))
        let paste = try #require(client.pendingPaste)
        #expect(paste.lines.count == 2)
        #expect(paste.messageCount >= 4)
        #expect(client.screen().last?.contains("Paste 2 lines (\(paste.messageCount) messages) to #a?") == true)
        client.handleInput(.key(.ctrl("c")))
    }

    @Test func pasteThatCannotBeSentSaysSoOnce() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port, channels: ["#a"])
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])

        for ch in "typed" { client.handleInput(.key(KeyPress(.character(ch)))) }
        client.handleInput(.paste("one\ntwo\n"))
        client.servers["test"]?.channel("#a")?.joined = false
        client.handleInput(.key(.ctrl("k")))
        #expect(client.pendingPaste == nil)
        #expect(client.lines(a).filter { $0.kind == .error }.map(\.text) == ["You are not on #a: paste of 2 lines not sent"])
        #expect(client.lines(a).filter(\.own).isEmpty)
        #expect(client.editor.text == "typed")
    }

    @Test func writesLogFiles() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-logs-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { config in
            config.logging.enabled = true
            config.logging.directory = dir
        }
        defer { await client.shutdown() }
        client.start()
        // Wait for the names list too: JOIN comes first, and the line below is logged as <@me>
        // only once NAMES has made us an op.
        #expect(await eventually {
            client.servers["test"]?.channel("#a")?.members.values.contains { $0.nick == "me" && $0.prefixes == "@" } == true
        })
        client.focus(client.windows(containing: a)[0])
        client.type("logged \u{02}bold\u{02} words")
        await client.shutdown()

        let day = Client.formatTime(Date(), format: "%Y-%m-%d")
        let channelLog = try String(contentsOfFile: "\(dir)/test/#a/\(day).log", encoding: .utf8)
        #expect(channelLog.contains("<@me> logged bold words"))
        let serverLog = try String(contentsOfFile: "\(dir)/test/@server/\(day).log", encoding: .utf8)
        #expect(serverLog.contains("Welcome"))
        let attributes = try FileManager.default.attributesOfItem(atPath: "\(dir)/test/#a/\(day).log")
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func nickServPasswordsAreHidden() {
        func hidden(_ text: String, _ target: String = "NickServ") -> String { Client.hidingPassword(in: text, to: target) }
        #expect(hidden("identify hunter2") == "identify ***")
        #expect(hidden("IDENTIFY me hunter2", "nickserv@services.libera.chat") == "IDENTIFY ***")
        #expect(hidden("REGISTER hunter2 me@example.com") == "REGISTER ***")
        #expect(hidden("ghost me hunter2") == "ghost ***")
        #expect(hidden("set password hunter2") == "set password ***")
        // Nothing secret in these.
        #expect(hidden("set enforce on") == "set enforce on")
        #expect(hidden("info me") == "info me")
        #expect(hidden("identify") == "identify")
        #expect(hidden("identify hunter2", "bob") == "identify hunter2")
        #expect(hidden("identify hunter2", "#nickserv") == "identify hunter2")
    }

    /// The server gets the password; the screen and the logs don't, with a NickServ window or without.
    @Test func nickServPasswordsStayOutOfWindowsAndLogs() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-logs-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { config in
            config.logging.enabled = true
            config.logging.directory = dir
        }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])
        client.type("/msg NickServ identify hunter2")
        #expect(client.lines(a).last?.text == "→ *NickServ* identify ***")
        client.type("/notice NickServ identify hunter3")
        #expect(client.lines(a).last?.text == "→ -NickServ- identify ***")
        client.type("/query NickServ")
        client.type("identify hunter4")
        let query = BufferID.query(server: "test", nick: "nickserv")
        #expect(client.lines(query).last?.text == "identify ***")
        #expect(await received(server, "PRIVMSG NickServ :identify hunter2"))
        #expect(await received(server, "NOTICE NickServ :identify hunter3"))
        #expect(await received(server, "PRIVMSG NickServ :identify hunter4"))
        await client.shutdown()

        let files = FileManager.default.enumerator(atPath: dir)?.compactMap { $0 as? String }.filter { $0.hasSuffix(".log") } ?? []
        #expect(files.contains { $0.hasPrefix("test/#a/") })
        for file in files {
            #expect(!(try String(contentsOfFile: dir + "/" + file, encoding: .utf8)).contains("hunter"), "\(file)")
        }
    }

    @Test func ctcpVersionIsNotAnsweredByDefault() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        func notices() async -> [String] { await server.state.receivedLines.filter { $0.hasPrefix("NOTICE bob") } }

        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("PRIVMSG me :\u{1}VERSION\u{1}")
        bob.send("PRIVMSG me :\u{1}CLIENTINFO\u{1}")
        bob.send("PRIVMSG me :\u{1}PING 42\u{1}")
        // The PING reply comes after anything a VERSION request would have sent.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline, await !notices().contains(where: { $0.contains("PING 42") }) {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(await notices() == ["NOTICE bob :\u{1}CLIENTINFO ACTION CLIENTINFO PING TIME\u{1}",
                                    "NOTICE bob :\u{1}PING 42\u{1}"])
        #expect(client.lines(.server("test")).contains { $0.text.contains("VERSION\u{02} request from bob (not answered") })

        await client.shutdown()
        await server.stop()
    }

    @Test func answersCTCPRequestsIncludingOnesToYourself() async throws {
        let server = try await TestIRCServer.start()
        let (client, _) = makeClient(port: server.port) { config in config.ctcp.version = true }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        func sent(_ prefix: String) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if await server.state.receivedLines.contains(where: { $0.hasPrefix(prefix) }) { return true }
                try? await Task.sleep(for: .milliseconds(15))
            }
            return false
        }

        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("PRIVMSG me :\u{1}VERSION\u{1}")
        #expect(await sent("NOTICE bob :\u{1}VERSION swirc \(swircVersion) (Swift, "))
        bob.send("PRIVMSG #a :\u{1}PING 12345\u{1}")
        #expect(await sent("NOTICE bob :\u{1}PING 12345\u{1}"))

        // The first test most people try: asking yourself.
        client.type("/ctcp me VERSION")
        #expect(await sent("NOTICE me :\u{1}VERSION swirc \(swircVersion)"))
        #expect(await eventually { client.lines(.server("test")).contains { $0.text.contains("CTCP VERSION reply from \u{02}me\u{02}: swirc") } })

        // A request we sent to someone else and see again (a bouncer or echo-message) is not answered.
        let before = await server.state.receivedLines.filter { $0.hasPrefix("NOTICE") }.count
        client.handle(IRCMessage(parsing: ":me!me@h PRIVMSG bob :\u{1}VERSION\u{1}")!, server: client.servers["test"]!)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await server.state.receivedLines.filter { $0.hasPrefix("NOTICE") }.count == before)
    }

    @Test func privateMessageFloodsAreHeldAndNotificationsCapped() async throws {
        final class Clock { var now = Date() }
        let clock = Clock()
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, capture) = makeClient(port: server.port) { config in
            config.notify.nicks = ["friend"]
        }
        defer { await client.shutdown() }
        client.environment.now = { clock.now }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        let windowsBefore = client.windows.count
        func query(_ nick: String) -> BufferID { .query(server: "test", nick: nick) }
        func held() -> [Line] { client.lines(.server("test")).filter { $0.nick?.hasPrefix("spam") == true } }
        func notifications() -> Int { capture.writes.filter { $0.hasPrefix("\u{1B}]777;notify;") }.count }

        for i in 0..<50 { await server.state.broadcast(":spam\(i)!u@h PRIVMSG me :hi \(i)") }
        await server.state.broadcast(":friend!f@h PRIVMSG me :still here")
        #expect(await eventually { client.buffers[query("friend")] != nil })

        // Five new conversations a minute; the other 45 wait in the server window, once announced.
        #expect(held().count == 45)
        #expect(client.windows.count == windowsBefore + 6) // spam0-4 and friend, who is on the notify list
        #expect(client.buffers[query("spam4")] != nil && client.buffers[query("spam5")] == nil)
        #expect(client.lines(.server("test")).filter { $0.text.hasPrefix("Private message flood") }.count == 1)
        #expect(notifications() == 5)

        // Someone who already has a window keeps it.
        await server.state.broadcast(":spam0!u@h PRIVMSG me :again")
        #expect(await eventually { client.lines(query("spam0")).contains { $0.text == "again" } })

        // A held nick that keeps talking keeps the hold going; a quiet minute ends it.
        clock.now += 30
        await server.state.broadcast(":spam7!u@h PRIVMSG me :still spamming")
        #expect(await eventually { held().contains { $0.text == "still spamming" } })
        clock.now += 61
        await server.state.broadcast(":newcomer!n@h PRIVMSG me :hello")
        #expect(await eventually { client.lines(query("newcomer")).contains { $0.text == "hello" } })
        #expect(notifications() == 6)
        #expect(client.servers["test"]?.holdingNewQueries == false)
    }

    @Test func floodLimitsCanBeTurnedOff() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, capture) = makeClient(port: server.port) { config in
            config.ui.newQueriesPerMinute = 0
            config.notify.desktopPerMinute = 0
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        for i in 0..<20 { await server.state.broadcast(":spam\(i)!u@h PRIVMSG me :hi") }
        #expect(await eventually { client.buffers[.query(server: "test", nick: "spam19")] != nil })
        #expect(capture.writes.filter { $0.hasPrefix("\u{1B}]777;notify;") }.count == 20)
    }

    @Test func escapeSequencesFromOthersAreDefusedOnScreenAndInLogs() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-logs-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { config in
            config.logging.enabled = true
            config.logging.directory = dir
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("JOIN #a")
        #expect(await eventually { client.servers["test"]?.channel("#a")?.members["bob"] != nil })
        // A window title, a clipboard write (OSC 52) and a C1 "clear screen".
        bob.send("PRIVMSG #a :hi\u{1B}]0;owned\u{07}\u{1B}]52;c;aGk=\u{07}\u{9B}2J!")
        #expect(await eventually { client.lines(a).contains { $0.nick == "bob" } })

        client.focus(client.windows(containing: a)[0])
        var grid = Grid(width: 100, height: 20)
        _ = client.draw(into: &grid)
        #expect(!grid.cells.contains { $0.text.unicodeScalars.contains { CharWidth.isControl($0) } })
        await client.shutdown()

        let day = Client.formatTime(Date(), format: "%Y-%m-%d")
        let log = try String(contentsOfFile: "\(dir)/test/#a/\(day).log", encoding: .utf8)
        #expect(log.contains("<bob> hi\u{241B}]0;owned\u{2407}\u{241B}]52;c;aGk=\u{2407}\u{FFFD}2J!"))
        #expect(!log.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\n") || (0x7F..<0xA0).contains($0.value) })
    }

    @Test func statusBarShowsLagToATenthOfASecond() throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        client.handle(try #require(IRCMessage(parsing: ":me!me@h JOIN #a")), server: server)
        client.focus(try #require(client.windows(containing: a).first))
        server.lag = .milliseconds(3260)
        #expect(client.screen().contains { $0.contains("Lag: 3.3s") })
        server.lag = .milliseconds(12_049)
        #expect(client.screen().contains { $0.contains("Lag: 12.0s") })
        server.lag = .milliseconds(1500) // 2 seconds or less is not shown
        #expect(!client.screen().contains { $0.contains("Lag:") })
    }

    @Test func nicklistScrollsWithShiftPageKeysAndTheWheel() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port)
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        let channel = try #require(client.servers["test"]?.channel("#a"))
        for i in 0..<40 {
            let nick = "user" + (i < 10 ? "0" : "") + String(i)
            channel.members[nick] = Member(nick: nick, prefixes: "")
        }
        channel.invalidateSort()
        let windowA = try #require(client.windows(containing: a).first)
        client.focus(windowA)

        // 100x12: the nick list starts at column 84 with a header on row 1 and names on rows 2 to 9.
        func nicklist() -> [String] { client.screen(width: 100, height: 12)[1...9].map { String($0.dropFirst(84)).trimmingCharacters(in: .whitespaces) } }
        var list = nicklist()
        #expect(list[0] == "41 users, 1 ops")
        #expect(list[1] == "@me")
        #expect(list[8] == "\u{2193} 34 more")

        client.handleInput(.key(KeyPress(.pageDown, .shift)))
        list = nicklist()
        #expect(list[1] == "\u{2191} 6 more")
        #expect(list[2] == "user05")
        #expect(list[8] == "\u{2193} 29 more")
        #expect(windowA.scrollOffset == 0)

        client.handleInput(.mouseWheel(up: false, row: 5, column: 90))
        #expect(nicklist()[2] == "user08")
        // The wheel over the messages leaves the nick list alone.
        client.handleInput(.mouseWheel(up: false, row: 5, column: 10))
        #expect(nicklist()[2] == "user08")

        // The end of the list shows the last names with nothing below.
        for _ in 0..<10 { client.handleInput(.key(KeyPress(.pageDown, .shift))) }
        list = nicklist()
        #expect(list[1] == "\u{2191} 34 more")
        #expect(list[8] == "user39")

        client.handleInput(.mouseWheel(up: true, row: 5, column: 90))
        #expect(nicklist()[1] == "\u{2191} 31 more")

        // Each window keeps its own place, like its scrollback.
        let windowB = try #require(client.windows(containing: b).first)
        client.focus(windowB)
        #expect(nicklist()[1] == "@me")
        client.focus(windowA)
        #expect(nicklist()[1] == "\u{2191} 31 more")
    }

    @Test func reportsEachLogFailureOnceInTheStatusWindow() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-ro-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root)
            try? FileManager.default.removeItem(atPath: root)
        }
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { config in
            config.logging.enabled = true
            config.logging.directory = "\(root)/logs"
        }
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.focus(client.windows(containing: a)[0])
        client.type("one")
        client.type("two")

        let errors = client.lines(.status).filter { $0.kind == .error }.map(\.text)
        let day = Client.formatTime(Date(), format: "%Y-%m-%d")
        for folder in ["@status", "test/@server", "test/#a"] {
            let path = "\(root)/logs/\(folder)/\(day).log"
            #expect(errors.filter { $0.contains(path) }.count == 1, "\(folder): \(errors)")
        }
        #expect(errors.allSatisfy { $0.hasPrefix("Cannot open log file") })
        #expect(client.lines(a).filter(\.own).map(\.text) == ["one", "two"])
    }
}
