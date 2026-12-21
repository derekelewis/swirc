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

    /// Commands that change the terminal's view refuse front-ends, aliases included.
    @Test func terminalOnlyCommandsAreRefused() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let windows = client.windows.count
        let linesInA = client.lines(a).count
        #expect(client.runFrontEndInput("/window new web", in: a, from: web) == .terminalOnly(command: "window"))
        #expect(client.runFrontEndInput("/close", in: a, from: web) == .terminalOnly(command: "close"))
        #expect(client.runFrontEndInput("/clear", in: a, from: web) == .terminalOnly(command: "clear"))
        #expect(client.runFrontEndInput("/lastlog x", in: a, from: web) == .terminalOnly(command: "lastlog"))
        #expect(client.runFrontEndInput("/join -here #c", in: a, from: web) == .terminalOnly(command: "join -here"))
        client.runCommandLine("/alias mkwin /window new $0")
        #expect(client.runFrontEndInput("/mkwin web", in: a, from: web) == .terminalOnly(command: "window"))
        #expect(client.windows.count == windows)
        #expect(client.lines(a).count == linesInA)
        #expect(client.buffers[a] != nil)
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
