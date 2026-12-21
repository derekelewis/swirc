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

        // The same from the TUI moves its focus when the JOIN arrives.
        client.type("/join #d")
        let d = BufferID.channel(server: "test", name: "#d")
        #expect(await eventually { client.buffers[d] != nil })
        #expect(client.focusedWindow.activeTarget == d)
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

        let list = client.servers["test"]!.channelList
        list.filter = "tui filter"
        #expect(client.runFrontEndInput("/list -min 5 web", in: a, from: web) == nil)
        #expect(await received(server, "LIST"))
        #expect(list.filter == "tui filter")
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
