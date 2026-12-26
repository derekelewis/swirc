import Foundation
import IRCNetwork
import IRCProtocol
import IRCTestServer
import NIOCore
import NIOPosix
import NIOSSL
import Testing
import TerminalUI
@testable import SwircCore

/// /connect, and what a server is told again after the link drops.
@Suite @MainActor struct ReconnectTests {
    let a = BufferID.channel(server: "test", name: "#a")

    /// Starts a client that reconnects, and waits until it is on `channels`.
    func start(_ server: TestIRCServer, _ channels: [String]) async -> Client {
        let (client, _) = makeClient(port: server.port, channels: channels) { $0.servers[0].reconnect = true }
        client.start()
        for channel in channels { #expect(await joins(client, String(channel.prefix { $0 != " " }))) }
        return client
    }

    func joins(_ client: Client, _ channel: String) async -> Bool {
        await eventually { client.servers["test"]?.channel(channel)?.joined == true }
    }

    func receivedTwice(_ server: TestIRCServer, _ line: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if await server.state.receivedLines.count(where: { $0 == line }) >= 2 { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return false
    }

    /// Drops the link, waits until the client is registered again, and returns what it sent since.
    func drop(_ client: Client, _ server: TestIRCServer) async throws -> [String] {
        let before = await server.state.receivedLines.count
        await server.state.dropAll()
        #expect(await eventually { client.servers["test"]!.status != .connected })
        #expect(await eventually { client.servers["test"]!.status == .connected })
        client.send(client.servers["test"]!, IRCMessage("PRIVMSG", "nobody", "after \(before)"))
        #expect(await received(server, "PRIVMSG nobody :after \(before)"))
        return Array(await server.state.receivedLines.dropFirst(before))
    }

    /// A password fixed after a failed login is used without a restart or a config change.
    @Test(arguments: ["/connect test", "/reload"])
    func fixedPasswordIsReadAgain(command: String) async throws {
        let server = try await TestIRCServer.start(saslAccounts: ["me": "right"])
        defer { await server.stop() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-sasl-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: file) }
        try "wrong".write(toFile: file, atomically: true, encoding: .utf8)
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) {
            $0.servers[0].reconnect = true
            var sasl = SASLSettings(mechanism: .plain)
            sasl.username = "me"
            sasl.password = .command("cat \(file)")
            $0.servers[0].sasl = sasl
        }
        client.start()
        func waiting() -> Bool {
            if case .waitingToReconnect? = client.servers["test"]?.status { return true }
            return false
        }
        #expect(await eventually { waiting() })
        #expect(client.lines(.server("test")).last?.text.contains("/connect test or /reload reads it again") == true)

        try "right".write(toFile: file, atomically: true, encoding: .utf8)
        if command == "/reload" {
            #expect(client.apply(client.config) == ["test: the next reconnect uses the new settings"])
        } else {
            client.type(command)
        }
        #expect(await joins(client, "#a"))
        #expect(client.servers["test"]?.loginFailed == false)
        #expect(client.apply(client.config).isEmpty)
        await client.shutdown()
    }

    @Test func connectLeavesALiveConnectionAlone() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await start(server, ["#a"])
        client.focus(client.windows(containing: a)[0])
        client.type("/connect test")
        client.type("/connect")
        #expect(client.servers["test"]!.status == .connected)
        #expect(client.lines(a).last?.text == "Already connected to test. /reconnect test starts over.")
        client.type("still here")
        #expect(await received(server, "PRIVMSG #a :still here"))

        // Right after /disconnect it connects again.
        client.type("/disconnect")
        client.type("/connect test")
        // Count the joins the server saw: the client can be off #a too briefly to catch it.
        #expect(await receivedTwice(server, "JOIN #a"))
        #expect(await joins(client, "#a"))
        await client.shutdown()
    }

    @Test func rejoinsWithKeysAndKeepsAway() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await start(server, ["#secret hunter2", "#a"])
        client.type("/join #other pass2")
        #expect(await joins(client, "#other"))
        await server.state.broadcast(":op!o@h MODE #a +k newkey")
        #expect(await eventually { client.servers["test"]!.channelKey("#a") == "newkey" })
        client.type("/away lunch")
        await server.state.broadcast(":test.server 306 me :You have been marked as being away")
        #expect(await eventually { client.servers["test"]!.away })

        var sent = try await drop(client, server)
        #expect(sent.contains("JOIN #secret,#a,#other hunter2,newkey,pass2"))
        #expect(sent.contains { $0 == "AWAY lunch" || $0 == "AWAY :lunch" })
        #expect(!client.servers["test"]!.away) // The server has not confirmed it yet.

        client.type("/back")
        #expect(await received(server, "AWAY")) // Before the link drops, not counted after it.
        sent = try await drop(client, server)
        #expect(!sent.contains { $0.hasPrefix("AWAY") })
        await client.shutdown()
    }

    @Test func doesNotRejoinChannelsYouLeft() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await start(server, ["#a"])
        client.focus(client.windows(containing: a)[0])
        client.type("/part")
        #expect(await eventually { client.servers["test"]!.rejoin.isEmpty })
        let sent = try await drop(client, server)
        #expect(!sent.contains { $0.hasPrefix("JOIN") })
        await client.shutdown()
    }

    @Test func keepsTryingAChannelItCouldNotJoinAndForgetsAClosedOne() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await start(server, ["#a", "#b"])
        // As if the server had refused #b, for one: it was never joined.
        client.servers["test"]!.channels["#b"]!.joined = false
        #expect(try await drop(client, server).contains("JOIN #a,#b"))
        #expect(await joins(client, "#b"))

        client.type("/disconnect")
        #expect(await eventually { client.servers["test"]!.status == .disconnected })
        client.focus(client.windows(containing: a)[0])
        client.type("/close")
        client.type("/connect test")
        #expect(await received(server, "JOIN #b"))
        await client.shutdown()
    }

    @Test func cycleKeepsTheWindowAndTheKey() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await start(server, ["#a hunter2", "#b"])
        let window = client.windows(containing: a)[0]
        client.focus(window)
        let order = client.windows.map { client.windowTitle($0) }
        client.servers["test"]!.channel("#a")!.topic = "old topic"
        client.type("/cycle")
        #expect(await eventually { client.lines(a).filter { $0.kind == .join }.count == 2 })
        #expect(await joins(client, "#a"))
        #expect(client.focusedWindow === window)
        #expect(client.windows.map { client.windowTitle($0) } == order)
        #expect(await server.state.receivedLines.contains("JOIN #a hunter2"))
        // Leaving destroyed the channel, and its topic with it.
        #expect(client.servers["test"]!.channel("#a")!.topic == nil)
        // A later /part closes the window as always.
        client.type("/part")
        #expect(await eventually { client.buffers[a] == nil })
        await client.shutdown()
    }

    @Test func offlineCommandsDoNotLookSent() async throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        client.type("/msg bob are you there")
        client.type("/notice bob hello")
        client.type("/ctcp bob PING")
        client.type("/list")
        let texts = client.buffers.values.flatMap { $0.lines.elements.map(\.text) }
        #expect(!texts.contains { $0.contains("→") })
        #expect(texts.filter { $0 == "Not connected to test" }.count == 4)
        #expect(!client.screen().contains { $0.contains("oading") })
        await client.shutdown()
    }

    @Test func invitesFromIgnoredUsersAreHidden() async throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = client.servers["test"]!
        client.type("/ignore spammer")
        client.handle(IRCMessage(parsing: ":spammer!x@y INVITE me #spam")!, server: server)
        client.handle(IRCMessage(parsing: ":friend!x@y INVITE me #good")!, server: server)
        let texts = client.buffers.values.flatMap { $0.lines.elements.map(\.text) }
        #expect(!texts.contains { $0.contains("#spam") })
        #expect(texts.contains { $0.contains("#good") })
        await client.shutdown()
    }

    @Test func addingAWatchedNickAsksAboutAllOfThem() async throws {
        let irc = try await TestIRCServer.start()
        defer { await irc.stop() }
        let (client, capture) = makeClient(port: irc.port, channels: ["#a"])
        client.start()
        #expect(await joins(client, "#a"))
        let server = client.servers["test"]!
        server.isupport = ISupport() // No MONITOR.
        client.type("/notify add alice")
        client.handleISON("alice", server: server)
        client.type("/notify add bob")
        #expect(await received(irc, "ISON :alice bob"))
        client.handleISON("alice", server: server)
        #expect(!capture.writes.contains { $0.contains("alice") })
        client.handleISON("alice bob", server: server)
        #expect(capture.writes.contains { $0.contains("bob") })
        #expect(!capture.writes.contains { $0.contains("alice") })
        await client.shutdown()
    }

    @Test func windowRemoveTakesOutBuffersAndPatterns() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await start(server, ["#a", "#b"])
        let b = BufferID.channel(server: "test", name: "#b")
        let window = client.windows(containing: a)[0]
        client.focus(window)
        client.type("/window add channel:test/#b")
        client.type("/window target #a")
        client.type("/window remove channel:test/#A")
        #expect(!window.contains(a, displayName: "#a"))
        #expect(client.windows(containing: a).count == 1)
        #expect(client.currentTarget == b)
        client.type("/window remove channel:test/#zzz")
        #expect(client.buffers.values.contains { $0.lines.elements.contains { $0.text == "Nothing in this window matches channel:test/#zzz" } })
        client.type("/window remove channel:test/#b")
        #expect(client.windows(containing: b).count == 1)
        #expect(window.activeTarget == nil)
        await client.shutdown()
    }
}

@Suite @MainActor struct DayChangeTests {
    @Test func scrollbackShowsTheDayWhenItChanges() async throws {
        let (client, _) = makeClient(port: 1, channels: [])
        var parts = DateComponents(year: 2026, month: 12, day: 20, hour: 12)
        let first = Calendar.current.date(from: parts)!
        parts.day = 21
        let second = Calendar.current.date(from: parts)!
        client.environment.now = { second }
        client.start(autoconnect: false)
        let id = BufferID.channel(server: "test", name: "#days")
        client.addLine(id, kind: .message, nick: "ann", text: "from yesterday", time: first)
        client.addLine(id, kind: .message, nick: "ann", text: "more from yesterday", time: first)
        client.addLine(id, kind: .message, nick: "ann", text: "from today", time: second)
        let window = client.windows(containing: id)[0]
        client.focus(window)

        func rows() -> [String] {
            client.screen().filter { $0.contains("yesterday") || $0.contains("today") || $0.contains("—") }
        }
        var shown = rows()
        try #require(shown.count == 5)
        #expect(shown[0].contains("— Sun 20 Dec 2026 —"))
        #expect(shown[1].contains("from yesterday"))
        #expect(shown[2].contains("more from yesterday"))
        #expect(shown[3].contains("— Mon 21 Dec 2026 —"))
        #expect(shown[4].contains("from today"))
        // They are not lines: nothing is stored, logged or sent to front-ends.
        #expect(client.lines(id).count == 3)

        // Copied to a /lastlog, the lines keep their day, and its own lines are from today.
        client.type("/lastlog yesterday")
        shown = rows()
        #expect(shown.filter { $0.contains("— Sun 20 Dec 2026 —") }.count == 2)

        client.config.ui.timestampFormat = ""
        let plain = BufferID.channel(server: "test", name: "#plain")
        client.addLine(plain, kind: .message, nick: "ann", text: "from yesterday", time: first)
        client.focus(client.windows(containing: plain)[0])
        #expect(rows().count == 1)
        await client.shutdown()
    }

    @Test func aScrolledUpViewStaysPutWhenTheDayChanges() async throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let id = BufferID.channel(server: "test", name: "#days")
        for i in 0..<100 { client.addLine(id, kind: .message, nick: "ann", text: "message \(i).") }
        client.focus(client.windows(containing: id)[0])
        _ = client.screen()
        client.scroll(client.focusedWindow, by: 20)
        let top = client.screen()[2]
        #expect(top.contains("message"))
        client.addLine(id, kind: .message, nick: "ann", text: "tomorrow", time: Date.now + 86_400)
        #expect(client.screen()[2] == top)
        await client.shutdown()
    }

    @Test func aRefusedLoginIsSaidOnce() async throws {
        let server = try await TestIRCServer.start(saslAccounts: ["me": "secret"])
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port) { config in
            config.servers[0].sasl = SASLSettings(mechanism: .plain, username: "me", password: .plain("wrong"))
        }
        defer { await client.shutdown() }
        client.start()
        let log = BufferID.server("test")
        #expect(await eventually { client.lines(log).contains { $0.text.hasPrefix("Disconnected") } })
        #expect(client.lines(log).map { $0.text }.filter { $0.contains("SASL") }
            == ["Disconnected: SASL authentication failed. Use /connect test to try again."])
    }

    @Test func aRefusedCertificateIsExplained() async throws {
        let certificate = try NIOSSLCertificate(bytes: Array(TestCertificate.certificate.utf8), format: .pem)
        let key = try NIOSSLPrivateKey(bytes: Array(TestCertificate.key.utf8), format: .pem)
        let context = try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(key)))
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        defer { try? await listener.close() }
        let (client, _) = makeClient(port: try #require(listener.localAddress?.port)) { $0.servers[0].tls = true }
        defer { await client.shutdown() }
        client.start()
        let log = BufferID.server("test")
        #expect(await eventually { client.lines(log).contains { $0.text.hasPrefix("Disconnected") } })
        let line = try #require(client.lines(log).first { $0.text.hasPrefix("Disconnected") })
        #expect(line.text.hasPrefix("Disconnected: The server's certificate could not be verified."))
        #expect(!line.text.contains("SSL"))
    }
}
