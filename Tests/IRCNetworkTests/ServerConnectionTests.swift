import Foundation
@testable import IRCNetwork
import IRCProtocol
import IRCTestServer
import NIOCore
import NIOEmbedded
import Testing

/// Collects events from a connection so tests can wait for a matching one.
actor EventReader {
    private var pending: [ConnectionEvent] = []
    private(set) var seen: [ConnectionEvent] = []

    /// The stream ended: the connection shut down.
    private(set) var finished = false

    static func make(_ stream: AsyncStream<ConnectionEvent>) -> EventReader {
        let reader = EventReader()
        Task {
            for await event in stream { await reader.push(event) }
            await reader.finish()
        }
        return reader
    }

    private func push(_ event: ConnectionEvent) { pending.append(event) }
    private func finish() { finished = true }

    func next(timeout: Duration = .seconds(10), where predicate: @Sendable (ConnectionEvent) -> Bool) async throws -> ConnectionEvent {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            while !pending.isEmpty {
                let event = pending.removeFirst()
                seen.append(event)
                if predicate(event) { return event }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TimeoutError(seen: seen)
    }

    struct TimeoutError: Error, CustomStringConvertible {
        let seen: [ConnectionEvent]
        var description: String { "Timed out; saw \(seen)" }
    }
}

@Sendable func isRegistered(_ e: ConnectionEvent) -> Bool {
    if case .session(.registered) = e { return true } else { return false }
}

@Sendable func isMotd(_ e: ConnectionEvent) -> Bool {
    if case .session(.motdFinished) = e { return true } else { return false }
}

func message(_ command: String) -> @Sendable (ConnectionEvent) -> Bool {
    { event in
        if case .session(.message(let m)) = event, m.command == command { return true }
        return false
    }
}

func waitUntil(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@Suite(.serialized) struct ServerConnectionTests {
    func settings(port: Int, nick: String = "tester", sasl: SASLConfiguration? = nil) -> ConnectionSettings {
        var s = ConnectionSettings(
            host: "127.0.0.1", port: port, useTLS: false,
            session: SessionConfiguration(nick: nick, user: "tester", realname: "Test User", sasl: sasl)
        )
        s.floodBurst = 100
        return s
    }

    @Test func registersWithSASLAndAnswersPing() async throws {
        let server = try await TestIRCServer.start(saslAccounts: ["tester": "secret"])
        defer { await server.stop() }
        let connection = ServerConnection(settings: settings(
            port: server.port,
            sasl: SASLConfiguration(mechanism: .plain(username: "tester", password: "secret"))
        ))
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()

        _ = try await reader.next(where: isRegistered)
        _ = try await reader.next(where: isMotd)
        #expect(await reader.seen.contains(.session(.saslSucceeded(account: "tester"))))

        let lines = await server.state.receivedLines
        #expect(lines.first == "CAP LS 302")
        #expect(lines.contains("AUTHENTICATE PLAIN"))
        #expect(lines.contains("CAP END"))

        await server.state.broadcast("PING :are-you-there")
        #expect(await waitUntil { await server.state.receivedLines.contains("PONG are-you-there") })

        connection.send(IRCMessage("JOIN", "#swift"))
        let join = try await reader.next(where: message("JOIN"))
        if case .session(.message(let m)) = join {
            #expect(m.source?.nick == "tester")
            #expect(m.params == ["#swift"])
            #expect(m.serverTime != nil)
        }

        connection.disconnect(quitMessage: "bye")
        _ = try await reader.next { if case .disconnected(_, nil) = $0 { return true } else { return false } }
        #expect(await server.state.receivedLines.contains("QUIT bye"))
    }

    @Test func lagPingUsesTheServerNameAndMeasuresLag() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        var config = settings(port: server.port)
        config.pingInterval = .milliseconds(200)
        let connection = ServerConnection(settings: config)
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()

        _ = try await reader.next(where: isRegistered)
        let lag = try await reader.next { if case .lag = $0 { return true } else { return false } }
        if case .lag(let duration) = lag {
            #expect(duration >= .zero && duration < .seconds(5))
        }
        // A second PING goes out only once the first was answered.
        _ = try await reader.next { if case .lag = $0 { return true } else { return false } }

        let pings = await server.state.receivedLines.filter { $0.hasPrefix("PING") }
        #expect(pings.count >= 2)
        #expect(pings.allSatisfy { $0 == "PING test.server" })
    }

    /// Some servers answer a PING that carries their own name with our nick. swirc once took
    /// that PING as unanswered and closed the link after `pingTimeout`.
    @Test func lagPingIsAnsweredByAPongWithAnotherToken() async throws {
        let server = try await TestIRCServer.start(answersOwnNameWithNick: true)
        defer { await server.stop() }
        var config = settings(port: server.port)
        config.pingInterval = .milliseconds(200)
        config.pingTimeout = .seconds(1)
        let connection = ServerConnection(settings: config)
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()

        _ = try await reader.next(where: isRegistered)
        for _ in 0..<2 {
            let event = try await reader.next {
                switch $0 {
                case .lag, .disconnected: true
                default: false
                }
            }
            guard case .lag = event else {
                Issue.record("Expected a lag reading, got \(event)")
                return
            }
        }
    }

    @Test func pingTokenFallsBackToTheDialledHost() {
        #expect(ConnectionWorker.pingToken(serverName: "zinc.libera.chat", host: "irc.libera.chat") == "zinc.libera.chat")
        #expect(ConnectionWorker.pingToken(serverName: nil, host: "irc.libera.chat") == "irc.libera.chat")
        #expect(ConnectionWorker.pingToken(serverName: "", host: "irc.libera.chat") == "irc.libera.chat")
        #expect(ConnectionWorker.pingToken(serverName: "bad name", host: "10.0.0.1") == "10.0.0.1")
    }

    /// A login service can be down for a minute, so a failed login is tried again, but swirc
    /// never goes on without it.
    @Test func failedSASLIsTriedAgain() async throws {
        let server = try await TestIRCServer.start(saslAccounts: ["tester": "secret"])
        defer { await server.stop() }
        func login(_ password: String) -> ConnectionSettings {
            settings(port: server.port,
                     sasl: SASLConfiguration(mechanism: .plain(username: "tester", password: password), required: true))
        }
        let connection = ServerConnection(settings: login("wrong"))
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()
        let event = try await reader.next { if case .disconnected = $0 { return true } else { return false } }
        guard case .disconnected(let reason, let reconnect) = event else { return }
        #expect(reason.contains("SASL authentication failed"))
        #expect(reconnect != nil)
        #expect(await server.state.registeredNicks.isEmpty)
        #expect(!(await server.state.receivedLines.contains("CAP END")))

        connection.update(settings: login("secret"))
        _ = try await reader.next(timeout: .seconds(15), where: isRegistered)
    }

    /// Shutting down while the TCP connect is under way must not crash when the connect then
    /// completes (NIO traps on an async channel dropped without finishing its writer).
    @Test func shutdownWhileConnecting() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        for _ in 0..<40 {
            let connection = ServerConnection(settings: settings(port: server.port))
            let reader = EventReader.make(connection.events)
            connection.connect()
            connection.shutdown()
            #expect(await waitUntil { await reader.finished })
        }
    }

    @Test func reconnectsAfterDrop() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let connection = ServerConnection(settings: settings(port: server.port))
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()
        _ = try await reader.next(where: isRegistered)

        await server.state.dropAll()
        let dropped = try await reader.next { if case .disconnected = $0 { return true } else { return false } }
        guard case .disconnected(_, let delay) = dropped else { return }
        #expect(delay != nil)
        _ = try await reader.next(timeout: .seconds(15), where: isRegistered)
    }

    @Test func nickInUseFallsBack() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let first = ServerConnection(settings: settings(port: server.port, nick: "same"))
        defer { first.shutdown() }
        let firstReader = EventReader.make(first.events)
        first.connect()
        _ = try await firstReader.next(where: isRegistered)

        let second = ServerConnection(settings: settings(port: server.port, nick: "same"))
        defer { second.shutdown() }
        let secondReader = EventReader.make(second.events)
        second.connect()
        let registered = try await secondReader.next(where: isRegistered)
        #expect(registered == .session(.registered(nick: "same_")))
    }

    @Test func connectionRefusedSchedulesReconnect() async throws {
        // Grab a free port and close it again so nothing listens there.
        let server = try await TestIRCServer.start()
        let port = server.port
        await server.stop()
        try await Task.sleep(for: .milliseconds(100))

        let connection = ServerConnection(settings: settings(port: port))
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()
        let event = try await reader.next { if case .disconnected = $0 { return true } else { return false } }
        guard case .disconnected(let reason, let delay) = event else { return }
        #expect(reason.hasPrefix("Could not connect to ") && reason.hasSuffix(": Connection refused"))
        #expect(delay != nil)
        connection.disconnect()
        _ = try await reader.next { if case .disconnected(_, nil) = $0 { return true } else { return false } }
    }

    @Test func connectWhileWaitingTriesAtOnce() async throws {
        let server = try await TestIRCServer.start()
        let port = server.port
        await server.stop()
        try await Task.sleep(for: .milliseconds(100))

        let connection = ServerConnection(settings: settings(port: port))
        defer { connection.shutdown() }
        let reader = EventReader.make(connection.events)
        connection.connect()
        // Let the backoff grow until ignoring /connect would be easy to tell apart.
        var wait = Duration.zero
        while wait < .seconds(3) {
            let event = try await reader.next { if case .disconnected = $0 { return true } else { return false } }
            guard case .disconnected(_, let delay?) = event else { return }
            wait = delay
        }
        let start = ContinuousClock.now
        connection.connect()
        let event = try await reader.next { if case .disconnected = $0 { return true } else { return false } }
        #expect(ContinuousClock.now - start < .seconds(2))
        guard case .disconnected(_, let delay?) = event else { return }
        #expect(delay < .seconds(3)) // Started over.
    }
}

@Suite struct LineCodecTests {
    @Test func decodesLinesAndLatin1() throws {
        let channel = EmbeddedChannel(handler: ByteToMessageHandler(IRCLineDecoder(maximumLineLength: 64)))
        var buffer = channel.allocator.buffer(capacity: 128)
        buffer.writeString("PING :a\r\nPRIVMSG #c :caf")
        buffer.writeBytes([0xE9]) // Latin-1 é
        buffer.writeString("\r\n:partial")
        try channel.writeInbound(buffer)
        let ping = try channel.readInbound(as: IRCMessage.self)
        #expect(ping?.command == "PING")
        let privmsg = try channel.readInbound(as: IRCMessage.self)
        #expect(privmsg?.params.last == "café")
        #expect(try channel.readInbound(as: IRCMessage.self) == nil)

        // Over-long lines are dropped, and the stream recovers at the next newline.
        var long = channel.allocator.buffer(capacity: 256)
        long.writeString(String(repeating: "x", count: 100))
        try channel.writeInbound(long)
        var rest = channel.allocator.buffer(capacity: 64)
        rest.writeString("yyy\r\nPING :ok\r\n")
        try channel.writeInbound(rest)
        let ok = try channel.readInbound(as: IRCMessage.self)
        #expect(ok?.params == ["ok"])
        _ = try channel.finish()
    }

    @Test func encodesWithCRLF() throws {
        let channel = EmbeddedChannel(handler: MessageToByteHandler(IRCLineEncoder()))
        try channel.writeOutbound(IRCMessage("PRIVMSG", "#c", "hello world"))
        var out = try #require(try channel.readOutbound(as: ByteBuffer.self))
        #expect(out.readString(length: out.readableBytes) == "PRIVMSG #c :hello world\r\n")
        _ = try channel.finish()
    }
}
