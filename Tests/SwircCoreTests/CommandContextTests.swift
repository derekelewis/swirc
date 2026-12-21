import Foundation
import IRCProtocol
import IRCTestServer
import Testing
import TerminalUI
@testable import SwircCore

/// Input from relay front-ends runs against the buffer they name and leaves the TUI's view alone.
@Suite(.serialized) @MainActor struct CommandContextTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")
    let web = 7

    func started(_ server: TestIRCServer) async -> Client {
        let (client, _) = makeClient(port: server.port)
        client.start()
        _ = await eventually { client.servers["test"]?.channel("#b")?.joined == true }
        return client
    }

    @Test func joinFromAFrontEndLeavesTheTUIFocusAlone() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        client.focus(client.statusWindow)
        #expect(client.runFrontEndInput("/join #c", in: a, from: web) == nil)
        #expect(client.pendingJoinFocus == nil)
        let c = BufferID.channel(server: "test", name: "#c")
        #expect(await eventually { client.buffers[c] != nil })
        #expect(client.focusedWindow === client.statusWindow)

        // The same from the TUI moves its focus when the JOIN arrives, once.
        client.type("/join #d")
        let d = BufferID.channel(server: "test", name: "#d")
        #expect(await eventually { client.buffers[d] != nil })
        #expect(client.focusedWindow.activeTarget == d)
        #expect(client.pendingJoinFocus == nil)
    }

    /// A TUI /join whose JOIN never came (a ban, +i) must not pull the focus when a front-end
    /// joins that channel later.
    @Test func aStaleTUIJoinDoesNotFollowAFrontEnd() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        client.focus(client.statusWindow)
        client.pendingJoinFocus = ("test", ["#x", "#y"])
        #expect(client.runFrontEndInput("/join #x", in: a, from: web) == nil)
        let x = BufferID.channel(server: "test", name: "#x")
        #expect(await eventually { client.buffers[x] != nil })
        #expect(client.focusedWindow === client.statusWindow)
        #expect(client.pendingJoinFocus?.channels == ["#y"])
    }

    /// Replies that arrive after a front-end's command (WHOIS, errors) go to its buffer, not
    /// to the window the TUI has focused, until the TUI sends a command to that server.
    @Test func serverRepliesFollowTheFrontEnd() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        client.focus(try #require(client.windows(containing: a).first))
        #expect(client.runFrontEndInput("/whois nobody", in: b, from: web) == nil)
        #expect(await eventually { client.lines(b).contains { $0.text.contains("No such nick") } })
        #expect(!client.lines(a).contains { $0.text.contains("No such nick") })

        client.type("/whois ghost")
        #expect(await eventually { client.lines(a).contains { $0.text.contains("ghost") && $0.text.contains("No such nick") } })
        #expect(!client.lines(b).contains { $0.text.contains("ghost") })
    }

    /// Once a front-end's /part closes its query, later commands of the same input do not
    /// open it again.
    @Test func aClosedQueryStaysClosed() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        #expect(client.runFrontEndInput("/query bob", in: a, from: web) == nil)
        let query = BufferID.query(server: "test", nick: "bob")
        let windows = client.windows.count
        client.runCommandLine("/alias bye /part; /echo closed")
        #expect(client.runFrontEndInput("/bye", in: query, from: web) == nil)
        #expect(client.buffers[query] == nil)
        #expect(client.windows.count <= windows, "no window opened for it again")
        #expect(client.lines(.server("test")).contains { $0.text == "closed" })
    }

    /// The limit counts messages after long lines are split, and commands have a length cap.
    @Test func floodsAreRefusedWhole() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let sent = client.lines(a).count
        let blob = String(repeating: "x", count: 100_000)
        #expect(client.runFrontEndInput(blob, in: a, from: web) == .tooManyLines(limit: 100))
        #expect(client.runFrontEndInput("first\n" + blob, in: a, from: web) == .tooManyLines(limit: 100))
        #expect(client.runFrontEndInput("/say " + blob, in: a, from: web) == .tooLong(limit: 4096))
        #expect(client.lines(a).count == sent)
        // A few long lines are fine.
        #expect(client.runFrontEndInput(String(repeating: "y", count: 2000), in: a, from: web) == nil)
        #expect(client.lines(a).count > sent)
    }

    @Test func textAndRepliesGoToTheNamedBuffer() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        client.focus(try #require(client.windows(containing: a).first))
        #expect(client.runFrontEndInput("hello from the web", in: b, from: web) == nil)
        #expect(await received(server, "PRIVMSG #b :hello from the web"))
        #expect(client.lines(b).contains { $0.own && $0.text == "hello from the web" })
        #expect(client.runFrontEndInput("/echo echoed", in: b, from: web) == nil)
        #expect(client.lines(b).contains { $0.text == "echoed" })
        #expect(!client.lines(a).contains { $0.text == "echoed" })
        #expect(client.runFrontEndInput("/me waves", in: b, from: web) == nil)
        #expect(await received(server, "PRIVMSG #b :\u{01}ACTION waves\u{01}"))
        #expect(client.runFrontEndInput("//slash first", in: b, from: web) == nil)
        #expect(await received(server, "PRIVMSG #b :/slash first"))
        #expect(client.runFrontEndInput("/not a command", in: b, from: web, literal: true) == nil)
        #expect(await received(server, "PRIVMSG #b :/not a command"))
        // The TUI still types into #a.
        #expect(client.currentTarget == a)
        #expect(client.commandContext == nil)
    }

    /// Several lines are messages, never commands, as with a confirmed paste.
    @Test func severalLinesAreAlwaysMessages() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        #expect(client.runFrontEndInput("first\n/quit\r\n\nlast", in: a, from: web) == nil)
        // A last parameter without spaces goes without a colon.
        #expect(await received(server, "PRIVMSG #a first"))
        #expect(await received(server, "PRIVMSG #a /quit"))
        #expect(await received(server, "PRIVMSG #a last"))
        #expect(client.quitMessage == nil)

        let tooMany = (1...101).map { "line \($0)" }.joined(separator: "\n")
        #expect(client.runFrontEndInput(tooMany, in: a, from: web) == .tooManyLines(limit: 100))
        #expect(client.runFrontEndInput("hi", in: .channel(server: "test", name: "#gone"), from: web) == .noSuchBuffer)
    }

    /// Commands that change only the terminal's view refuse front-ends, aliases included.
    @Test func terminalOnlyCommandsAreRefused() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let windowA = try #require(client.windows(containing: a).first)
        client.focus(client.statusWindow)
        let panes = client.panes.count
        let linesInA = client.lines(a).count
        let windowLines = windowA.lines.count
        #expect(client.runFrontEndInput("/clear", in: a, from: web) == .terminalOnly(command: "clear"))
        #expect(client.runFrontEndInput("/lastlog x", in: a, from: web) == .terminalOnly(command: "lastlog"))
        for subcommand in ["goto 1", "show 1", "hide", "only", "next", "prev", "nicklist off", "target #a"] {
            let name = String(subcommand.prefix { $0 != " " })
            #expect(client.runFrontEndInput("/window \(subcommand)", in: a, from: web) == .terminalOnly(command: "window \(name)"))
        }
        client.runCommandLine("/alias gowin /window goto $0")
        #expect(client.runFrontEndInput("/gowin 3", in: a, from: web) == .terminalOnly(command: "window goto"))
        #expect(client.focusedWindow === client.statusWindow)
        #expect(client.panes.count == panes)
        #expect(windowA.nicklistVisible == nil)
        #expect(windowA.lines.count == windowLines)
        #expect(client.lines(a).count == linesInA)
    }

    /// Window definitions are shared, so a front-end can merge, name, make and close windows.
    /// The terminal shows the new layout, but its focus stays where it was.
    @Test func frontEndsChangeWindows() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        client.focus(client.statusWindow)
        let windowA = try #require(client.windows(containing: a).first)
        let windowB = try #require(client.windows(containing: b).first)

        // Typed in #a with no window named: the window that shows #a.
        #expect(client.runFrontEndInput("/window add channel:test/#b", in: a, from: web) == nil)
        #expect(client.windows(containing: b).map(\.id) == [windowA.id])
        #expect(!client.windows.contains { $0 === windowB })
        #expect(client.runFrontEndInput("/window name both", in: b, from: web) == nil)
        #expect(windowA.name == "both")
        // Front-ends hear of every buffer a window shows, by pattern too.
        let bids = try [a, b].map { try #require(client.buffers[$0]?.bid) }
        #expect(client.relayWindows().first { $0.wid == windowA.id }?.buffers == bids.sorted())
        let serverBid = try #require(client.buffers[.server("test")]?.bid)
        #expect(client.relayWindows().first?.buffers.contains(serverBid) == true)
        #expect(client.lines(a).contains { $0.text.contains("now shows channel:test/#b") })
        #expect(client.focusedWindow === client.statusWindow)
        #expect(windowA.activeTarget == a)

        // A new window is made, not focused; the front-end then names it to fill it.
        #expect(client.runFrontEndInput("/window new web", in: a, from: web) == nil)
        let made = try #require(client.windows.first { $0.name == "web" })
        #expect(client.focusedWindow === client.statusWindow)
        #expect(client.lines(a).contains { $0.text.contains("Created window \(client.windowNumber(made))") })
        #expect(client.runFrontEndInput("/join -here #c", in: a, window: made.id, from: web) == nil)
        let c = BufferID.channel(server: "test", name: "#c")
        #expect(await eventually { client.buffers[c] != nil })
        #expect(client.windows(containing: c).map(\.id) == [made.id])
        #expect(made.activeTarget == c)
        #expect(client.focusedWindow === client.statusWindow)
        #expect(client.runFrontEndInput("/window move 2", in: c, window: made.id, from: web) == nil)
        #expect(client.windowNumber(made) == 2)

        // /close in a merged window closes the view and keeps the channels.
        #expect(client.runFrontEndInput("/close", in: a, window: windowA.id, from: web) == nil)
        #expect(!client.windows.contains { $0 === windowA })
        #expect(client.windows(containing: a).count == 1)
        #expect(client.windows(containing: b).count == 1)
        #expect(client.servers["test"]?.channel("#b")?.joined == true)
        #expect(client.runFrontEndInput("/window close", in: a, window: windowA.id, from: web) == .noSuchWindow)
        #expect(client.runFrontEndInput("/window close", in: .status, from: web) == nil)
        #expect(client.lines(.status).contains { $0.kind == .error && $0.text == "The status window cannot be closed." })
        #expect(client.focusedWindow === client.statusWindow)

        // A window made here survives other buffers closing before it is filled.
        #expect(client.runFrontEndInput("/window new later", in: a, from: web) == nil)
        let later = try #require(client.windows.first { $0.name == "later" })
        #expect(client.runFrontEndInput("/query bob", in: a, from: web) == nil)
        #expect(client.runFrontEndInput("/part", in: .query(server: "test", nick: "bob"), from: web) == nil)
        #expect(client.windows.contains { $0 === later })

        // A channel already joined moves into the window at once, and the TUI stays put.
        #expect(client.runFrontEndInput("/join -here #a", in: c, from: web) == nil)
        #expect(client.windows(containing: a).map(\.id) == [made.id])
        #expect(made.activeTarget == c)
        #expect(client.focusedWindow === client.statusWindow)
    }

    /// When a front-end merges the buffer the terminal is showing into another window, the
    /// terminal follows the buffer there instead of falling back to an unrelated window.
    @Test func theTerminalFollowsItsBufferIntoAMerge() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        #expect(client.runFrontEndInput("/window new web", in: a, from: web) == nil)
        let made = try #require(client.windows.first { $0.name == "web" })
        client.focus(try #require(client.windows(containing: b).first))
        #expect(client.runFrontEndInput("/window add channel:test/#b", in: a, window: made.id, from: web) == nil)
        #expect(client.focusedWindow === made)
        #expect(made.activeTarget == b)

        // The same with /join -here, from another window.
        let windowA = try #require(client.windows(containing: a).first)
        client.focus(windowA)
        #expect(client.runFrontEndInput("/window remove channel:test/#b", in: b, window: made.id, from: web) == nil)
        client.focus(try #require(client.windows(containing: b).first))
        #expect(client.runFrontEndInput("/join -here #b", in: a, from: web) == nil)
        #expect(client.focusedWindow === windowA)
        #expect(windowA.activeTarget == b)
    }

    @Test func queriesAndListsOpenWithoutMovingTheTUI() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let windowA = try #require(client.windows(containing: a).first)
        client.focus(windowA)
        #expect(client.runFrontEndInput("/query bob hi bob", in: a, from: web) == nil)
        let query = BufferID.query(server: "test", nick: "bob")
        #expect(client.buffers[query] != nil)
        #expect(client.focusedWindow === windowA)
        #expect(await received(server, "PRIVMSG bob :hi bob"))

        // /part in a query closes it, whatever window shows it.
        #expect(client.runFrontEndInput("/part", in: query, from: web) == nil)
        #expect(client.buffers[query] == nil)
        #expect(client.focusedWindow === windowA)

        // A front-end's /list fetches the whole list (it filters for itself) and leaves the
        // TUI browser's filter and position alone; the new list replaces the old one whole.
        let list = client.servers["test"]!.channelList
        list.add(name: "#old1", users: 9, topic: "")
        list.add(name: "#old2", users: 8, topic: "")
        list.add(name: "#old3", users: 7, topic: "")
        list.filter = ""
        list.selected = 1
        #expect(client.runFrontEndInput("/list -min 5 web", in: a, from: web) == nil)
        #expect(list.receiving)
        #expect(list.entries.count == 3, "the old list stays until the new one is complete")
        #expect(await received(server, "LIST"))
        #expect(await eventually { !list.receiving })
        #expect(list.entries.map(\.name).sorted() == ["#a", "#b"])
        #expect(list.selected == 1)
        #expect(list.minUsers == 0)
        #expect(client.buffers[.channelList(server: "test")] == nil)
        #expect(client.focusedWindow === windowA)
        #expect(client.editor.text.isEmpty)
    }

    /// Without a context, commands still follow the TUI's focused window.
    @Test func theTUIKeepsItsOwnContext() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        client.focus(try #require(client.windows(containing: b).first))
        client.type("/echo in b")
        #expect(client.lines(b).contains { $0.text == "in b" })
        client.type("/window new mine")
        #expect(client.windows.contains { $0.name == "mine" })
    }
}
