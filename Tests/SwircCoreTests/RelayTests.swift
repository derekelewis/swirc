import Foundation
import IRCProtocol
import IRCTestServer
import NIOCore
import NIOPosix
import NIOWebSocket
import RelayProtocol
@testable import RelayServer
import Testing
@testable import SwircCore

/// End to end: a real Client and IRCTestServer behind a relay on a Unix socket, driven by a
/// WebSocket client.
@Suite(.serialized) @MainActor struct RelayTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let b = BufferID.channel(server: "test", name: "#b")
    let token = "test-token-0123456789abcdef"

    /// A short socket path in a new directory: macOS allows only 103 bytes.
    func socketPath() -> (path: String, directory: String) {
        let directory = "/tmp/sr-" + UUID().uuidString.prefix(8).lowercased()
        return (directory + "/r.sock", directory)
    }

    func started(_ server: TestIRCServer, configure: (inout Config) -> Void = { _ in }) async -> Client {
        let (client, _) = makeClient(port: server.port, configure: configure)
        client.start()
        _ = await eventually { client.servers["test"]?.channel("#b")?.joined == true }
        client.focus(client.statusWindow)
        return client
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

    func auth(_ id: Int = 1, token: String? = nil) -> String {
        #"{"id":\#(id),"type":"auth","token":"\#(token ?? self.token)","client":{"name":"test-web","version":"1.0"}}"#
    }

    // MARK: Sessions

    @Test func helloAuthSyncAndLiveLines() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }

        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        let web = try await RelayTestClient.connect(path: path)
        defer { await web.close() }
        let hello = try #require(await web.message())
        #expect(hello["type"] == .string("hello"))
        #expect(hello["protocol"] == .int(1))
        #expect(hello["relay"] == .string("test"))
        #expect(hello["run"] == .string(client.runID))
        #expect(hello["swirc"] == .string(swircVersion))
        #expect(hello["features"] == .array([.string("history"), .string("members"), .string("presence"), .string("notify")]))
        #expect(hello["authTimeout"] == .int(10))

        web.send(auth())
        let login = try #require(await web.response(to: 1))
        #expect(login["ok"] == .bool(true))
        #expect(login["scope"] == .string("full"))
        guard case .int = login["clientId"] else { Issue.record("no clientId"); return }
        #expect(relay.authenticatedCount == 1)
        #expect(client.relayClientCount == 1)
        #expect(client.lines(.status).contains { $0.text.contains("logged in with token web") })
        #expect(client.screen().contains { $0.contains("[Relay: 1]") })

        client.info(a, "before sync")
        web.send(#"{"id":2,"type":"sync","text":["text","spans","plain"],"lines":5}"#)
        let snapshot = await web.messages(through: 2)
        let bidA = try #require(client.buffers[a]?.bid)
        #expect(snapshot.contains { $0["type"] == .string("server") && $0["server"]?["name"] == .string("test") })
        #expect(snapshot.contains { $0["type"] == .string("windows") })
        #expect(snapshot.contains { $0["type"] == .string("buffer") && $0["buffer"]?["key"] == .string("channel:test/#a") })
        let lines = try #require(snapshot.first { $0["type"] == .string("lines") && $0["bid"] == .int(bidA) })
        guard case .array(let sent) = lines["lines"] else { Issue.record("no lines"); return }
        #expect(sent.count <= 5)
        #expect(sent.last?["plain"] == .string("before sync"))
        #expect(lines["gap"] == .bool(false))
        #expect(snapshot.last?["ok"] == .bool(true))
        #expect(snapshot.last?["lastLine"] == .int(client.lineSequence))

        await server.state.broadcast(":bob!b@h PRIVMSG #a :\u{02}hello\u{02} relay")
        let line = try #require(await web.message { $0["type"] == .string("line") && $0["line"]?["bid"] == .int(bidA) })
        #expect(line["line"]?["text"] == .string("\u{02}hello\u{02} relay"))
        #expect(line["line"]?["plain"] == .string("hello relay"))
        #expect(line["line"]?["spans"] == .array([.object(["text": .string("hello"), "b": .bool(true)]), .object(["text": .string(" relay")])]))
        #expect(line["line"]?["nick"] == .string("bob"))
        #expect(line["line"]?["kind"] == .string("message"))
        #expect(line["line"]?["level"] == .string("messages"))
    }

    @Test func inputHistoryReadMarkersAndPing() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }
        let (web, _) = try await RelayTestClient.attach(path: path, token: token)
        defer { await web.close() }
        let bidA = try #require(client.buffers[a]?.bid)

        web.send(#"{"id":3,"type":"input","bid":\#(bidA),"text":"hi from the web"}"#)
        // The echo of the message is sent before the response.
        let afterInput = await web.messages(through: 3)
        #expect(afterInput.last?["ok"] == .bool(true))
        #expect(await received(server, "PRIVMSG #a :hi from the web"))
        let own = afterInput.first { $0["type"] == .string("line") && $0["line"]?["own"] == .bool(true) }
        #expect(own?["line"]?["text"] == .string("hi from the web"))
        #expect(client.focusedWindow === client.statusWindow)

        web.send(#"{"id":4,"type":"input","bid":99999,"text":"hi"}"#)
        #expect(await web.response(to: 4)?["error"]?["code"] == .string("no_such_buffer"))
        web.send(#"{"id":5,"type":"input","bid":\#(bidA),"text":"/window new web"}"#)
        #expect(await web.response(to: 5)?["error"]?["code"] == .string("terminal_only"))

        for i in 1...5 { client.info(a, "history \(i)") }
        web.send(#"{"id":6,"type":"history","bid":\#(bidA),"limit":2}"#)
        let page = try #require(await web.response(to: 6))
        guard case .array(let newest) = page["lines"] else { Issue.record("no lines"); return }
        #expect(newest.map { $0["text"] } == [.string("history 4"), .string("history 5")])
        #expect(page["more"] == .bool(true))
        let firstID = try #require(newest.first?["id"])
        guard case .int(let before) = firstID else { Issue.record("no id"); return }
        web.send(#"{"id":7,"type":"history","bid":\#(bidA),"before":\#(before),"limit":1}"#)
        let older = try #require(await web.response(to: 7))
        let third = try #require(historyLine(client, text: "history 3"))
        #expect(older["lines"] == .array([third]))
        web.send(#"{"id":8,"type":"history","bid":\#(bidA),"limit":501}"#)
        #expect(await web.response(to: 8)?["error"]?["code"] == .string("bad_request"))

        let last = client.lineSequence
        web.send(#"{"id":9,"type":"read.mark","bid":\#(bidA),"line":\#(last)}"#)
        let afterMark = await web.messages(through: 9)
        #expect(afterMark.last?["ok"] == .bool(true))
        #expect(client.buffers[a]?.readSeq == last)
        let read = afterMark.first { $0["type"] == .string("buffer.read") && $0["bid"] == .int(bidA) }
        #expect(read?["read"]?["line"] == .int(last))
        #expect(read?["unread"] == .object(["events": .int(0), "messages": .int(0), "highlights": .int(0)]))

        web.send(#"{"id":"p","type":"ping","data":{"x":[1,"y",true,null]}}"#)
        let pong = try #require(await web.message { $0["re"] == .string("p") })
        #expect(pong["data"] == .object(["x": .array([.int(1), .string("y"), .bool(true), .null])]))

        web.send(#"{"id":10,"type":"teleport"}"#)
        #expect(await web.response(to: 10)?["error"]?["code"] == .string("unknown_request"))
        web.send(##"{"id":11,"type":"input","bid":"#a","text":"x"}"##)
        #expect(await web.response(to: 11)?["error"]?["code"] == .string("bad_request"))
        web.send(auth(12))
        #expect(await web.response(to: 12)?["error"]?["code"] == .string("already_authenticated"))
    }

    /// The history response encodes a line as the front-end's sync asked; this finds the line
    /// with `text` the same way.
    func historyLine(_ client: Client, text: String) -> JSONValue? {
        guard let buffer = client.buffers[a], let line = buffer.lines.elements.last(where: { $0.text == text }) else { return nil }
        var json = JSONWriter()
        Wire.write(client.relayLine(line, bid: buffer.bid), as: nil, forms: .text, to: &json)
        return JSONValue.parse(json.output)
    }

    /// A front-end that comes back with what it had gets only newer lines, and a gap when
    /// lines were dropped in between.
    @Test func reconnectsCatchUp() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server) { $0.ui.scrollbackLines = 100 }
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }
        let bidA = try #require(client.buffers[a]?.bid)
        let bidB = try #require(client.buffers[b]?.bid)
        let seen = client.lineSequence
        for i in 1...3 { client.info(a, "new \(i)") }

        let have = #"{"id":3,"type":"sync","have":{"run":"\#(client.runID)","lines":{"\#(bidA)":\#(seen),"\#(bidB)":\#(seen)}}}"#
        let check = try await RelayTestClient.connect(path: path)
        defer { await check.close() }
        _ = await check.message()
        check.send(auth())
        _ = await check.response(to: 1)
        check.send(have)
        let catchUp = await check.messages(through: 3)
        let linesA = try #require(catchUp.first { $0["type"] == .string("lines") && $0["bid"] == .int(bidA) })
        #expect(linesA["lines"].map { value -> Int in
            if case .array(let items) = value { return items.count }
            return -1
        } == 3)
        #expect(linesA["gap"] == .bool(false))
        #expect(!catchUp.contains { $0["type"] == .string("lines") && $0["bid"] == .int(bidB) }, "nothing new in #b")

        // A different run means the ids mean nothing: everything comes again.
        let other = have.replacingOccurrences(of: client.runID, with: "oldrun00").replacingOccurrences(of: #""id":3"#, with: #""id":4"#)
        check.send(other)
        let full = await check.messages(through: 4)
        #expect(full.contains { $0["type"] == .string("lines") && $0["bid"] == .int(bidB) })

        // More lines than the scrollback holds: the buffer is marked as a gap.
        let mark = client.lineSequence
        for i in 1...150 { client.info(a, "flood \(i)") }
        check.send(#"{"id":5,"type":"sync","have":{"run":"\#(client.runID)","lines":{"\#(bidA)":\#(mark)}}}"#)
        let gapped = await check.messages(through: 5)
        let gapLines = try #require(gapped.first { $0["type"] == .string("lines") && $0["bid"] == .int(bidA) })
        #expect(gapLines["gap"] == .bool(true))

        // A larger scrollback after /reload does not hide the lines that were dropped.
        client.resizeScrollback(to: 5000)
        check.send(#"{"id":6,"type":"sync","have":{"run":"\#(client.runID)","lines":{"\#(bidA)":\#(mark)}}}"#)
        let resized = await check.messages(through: 6)
        #expect(resized.first { $0["type"] == .string("lines") && $0["bid"] == .int(bidA) }?["gap"] == .bool(true))
        // A front-end that has every line it missed gets no gap.
        let newest = client.lineSequence
        client.info(a, "after resize")
        check.send(#"{"id":7,"type":"sync","have":{"run":"\#(client.runID)","lines":{"\#(bidA)":\#(newest)}}}"#)
        let current = await check.messages(through: 7)
        let fresh = try #require(current.first { $0["type"] == .string("lines") && $0["bid"] == .int(bidA) })
        #expect(fresh["gap"] == .bool(false))
        #expect(fresh["lines"].map { value -> Int in
            if case .array(let items) = value { return items.count }
            return -1
        } == 1)
    }

    // MARK: Refusals

    @Test func badLoginsAndBadFramesCloseTheConnection() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path) {
            // Long enough that a busy machine still reads the messages below in time.
            $0.authTimeout = .seconds(1)
            $0.maxClients = 1
        }
        defer { await relay.stop(reason: "done") }

        func closed(after messages: [String] = [], frames: [WebSocketFrame] = [], login: Bool = false) async throws -> UInt16? {
            let web = try await RelayTestClient.connect(path: path)
            defer { Task { await web.close() } }
            _ = await web.message()
            if login {
                web.send(auth())
                _ = await web.response(to: 1)
            }
            for message in messages { web.send(message) }
            for frame in frames { web.send(frame) }
            return await web.closeCode()
        }

        #expect(try await closed(after: [auth(token: "wrong-token-0123456789")]) == 4001)
        #expect(client.lines(.status).contains { $0.text.contains("login failed") })
        #expect(try await closed(after: [#"{"id":1,"type":"ping"}"#]) == 4002)
        #expect(try await closed() == 4002, "no auth within the timeout")
        #expect(try await closed(after: ["not json"]) == 4400)
        #expect(try await closed(after: [#"{"type":"auth","token":"x"}"#]) == 4400)
        let arrayCode = try await closed(after: ["[1,2]"])
        #expect(arrayCode == 4400)
        #expect(try await closed(frames: [WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(), data: ByteBuffer(string: "{}"))]) == 1003)
        #expect(try await closed(frames: [WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(bytes: [0x7B, 0xFF, 0xFE, 0x7D]))]) == 1007)
        let big = String(repeating: "x", count: 70_000)
        #expect(try await closed(after: [big]) == 1009)
        let half = ByteBuffer(string: String(repeating: "y", count: 40_000))
        #expect(try await closed(frames: [
            WebSocketFrame(fin: false, opcode: .text, maskKey: .random(), data: half),
            WebSocketFrame(fin: true, opcode: .continuation, maskKey: .random(), data: half),
        ]) == 1009)

        // A message in two fragments is fine.
        let first = try await RelayTestClient.connect(path: path)
        defer { Task { await first.close() } }
        _ = await first.message()
        first.send(WebSocketFrame(fin: false, opcode: .text, maskKey: .random(), data: ByteBuffer(string: String(auth().prefix(10)))))
        first.send(WebSocketFrame(fin: true, opcode: .continuation, maskKey: .random(), data: ByteBuffer(string: String(auth().dropFirst(10)))))
        #expect(await first.response(to: 1)?["ok"] == .bool(true))
        // max_clients is 1.
        #expect(try await closed(login: true) == 4009)
        #expect(relay.authenticatedCount == 1)
    }

    @Test func plainHTTPAndWrongSubprotocolsAreRefused() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        defer { await relay.stop(reason: "done") }

        let notFound = try await rawExchange(path: path, "GET /nope HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(notFound.hasPrefix("HTTP/1.1 404"))
        let plain = try await rawExchange(path: path, "GET /relay HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(plain.hasPrefix("HTTP/1.1 400"))
        #expect(plain.contains("swirc.v1"))
        await #expect(throws: HTTPStatusError(status: .badRequest)) {
            _ = try await RelayTestClient.connect(path: path, subprotocol: "")
        }
        await #expect(throws: HTTPStatusError(status: .badRequest)) {
            _ = try await RelayTestClient.connect(path: path, subprotocol: "swirc.v2")
        }
    }

    // MARK: Slow and silent clients

    @Test func clientsThatStopReadingAreDropped() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path) {
            $0.outboundLimit = 16 << 10
            $0.outboundGrace = .milliseconds(100)
        }
        defer { await relay.stop(reason: "done") }

        let (web, _) = try await RelayTestClient.attach(path: path, token: token)
        defer { await web.close() }
        try await web.channel.setOption(ChannelOptions.autoRead, value: false).get()
        let text = String(repeating: "x", count: 1000)
        for i in 0..<3000 { client.info(.status, "\(text) \(i)") }
        #expect(await eventually { relay.authenticatedCount == 0 })
        // The connection may already be gone.
        _ = try? await web.channel.setOption(ChannelOptions.autoRead, value: true).get()
        #expect(await web.waitUntilClosed())
    }

    /// A snapshot bigger than the outbound limit reaches a client that reads it slowly, so
    /// the client is not dropped and asked for the same snapshot again on every reconnect.
    @Test func bigSnapshotsAreNotDropped() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server) { $0.ui.scrollbackLines = 3000 }
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path) {
            $0.outboundLimit = 16 << 10
            $0.outboundGrace = .milliseconds(100)
        }
        defer { await relay.stop(reason: "done") }
        let text = String(repeating: "x", count: 1000)
        for i in 0..<3000 { client.info(.status, "\(text) \(i)") }

        let web = try await RelayTestClient.connect(path: path)
        defer { await web.close() }
        _ = await web.message()
        web.send(auth())
        #expect(await web.response(to: 1)?["ok"] == .bool(true))
        try await web.channel.setOption(ChannelOptions.autoRead, value: false).get()
        web.send(#"{"id":2,"type":"sync","lines":3000}"#)
        // About 3 MB waits for a client that reads nothing, far past 4 × 16 KiB and the grace.
        try await Task.sleep(for: .milliseconds(500))
        #expect(relay.authenticatedCount == 1)
        try await web.channel.setOption(ChannelOptions.autoRead, value: true).get()
        let snapshot = await web.messages(through: 2)
        #expect(snapshot.last?["ok"] == .bool(true))
        let lineCount = snapshot.filter { $0["type"] == .string("lines") }.reduce(0) { total, message in
            if case .array(let items)? = message["lines"] { return total + items.count }
            return total
        }
        #expect(lineCount >= 3000)
        #expect(relay.authenticatedCount == 1)

        // Live events past the limit still drop a client that stops reading.
        try await web.channel.setOption(ChannelOptions.autoRead, value: false).get()
        for i in 0..<3000 { client.info(.status, "\(text) \(i)") }
        #expect(await eventually { relay.authenticatedCount == 0 })
    }

    @Test func silentClientsAreDroppedAndLiveOnesKept() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path) { $0.pingInterval = .milliseconds(100) }
        defer { await relay.stop(reason: "done") }

        let silent = try await RelayTestClient.connect(path: path, answerPings: false)
        defer { Task { await silent.close() } }
        let live = try await RelayTestClient.connect(path: path)
        defer { Task { await live.close() } }
        #expect(await silent.waitUntilClosed(timeout: .seconds(3)))
        #expect(!live.inbox.withLockedValue { $0.closed })
    }

    // MARK: Lifecycle

    @Test func quittingTellsFrontEndsAndRemovesTheSocket() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        let (web, _) = try await RelayTestClient.attach(path: path, token: token)
        defer { await web.close() }
        await relay.stop(reason: "bye")
        let goodbye = await web.message { $0["type"] == .string("shutdown") }
        #expect(goodbye?["reason"] == .string("bye"))
        #expect(await web.closeCode() == 1001)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func staleSocketsAreReplacedAndBusyOnesRefused() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client, path: path)
        let second = RelayServer(settings: relay.settings, host: client)
        await #expect(throws: RelayError.self) { try await second.start() }
        await relay.stop(reason: "done")

        // A socket left behind by a process that died is taken over. NIO removes its socket
        // file on close, so a second name for the same socket plays the leftover.
        let leftover = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(unixDomainSocketPath: path + ".old").get()
        try FileManager.default.linkItem(atPath: path + ".old", toPath: path)
        try await leftover.close()
        #expect(FileManager.default.fileExists(atPath: path))
        let third = try await startRelay(for: client, path: path)
        await third.stop(reason: "done")

        // Anything else at the path is left alone.
        try Data("not a socket".utf8).write(to: URL(fileURLWithPath: path))
        await #expect(throws: RelayError("\(path) exists and is not a socket")) {
            try await RelayServer(settings: relay.settings, host: client).start()
        }
        let long = "/tmp/" + String(repeating: "x", count: 120) + "/r.sock"
        await #expect(throws: RelayError.self) {
            try await RelayServer(settings: RelaySettings(name: "long", socketPath: long, tokens: []), host: client).start()
        }
    }

    /// `[[relay]]` tables start with the client; /relay lists and kicks front-ends.
    @Test func configuredRelaysStartWithTheClient() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var relayConfig = RelayConfig(name: "cfg", socket: path)
        relayConfig.tokens = [RelayTokenConfig(name: "web", secret: .plain(token))]
        var off = RelayConfig(name: "off", socket: directory + "/off.sock")
        off.enabled = false
        let client = await started(server) { $0.relays = [relayConfig, off] }
        defer { await client.shutdown() }
        #expect(await eventually { client.relayServers.first?.listeners == ["unix:" + path] })
        #expect(client.relayServers.count == 1)
        #expect(client.lines(.status).contains { $0.text.contains("relay cfg: listening on unix:\(path)") })

        let (web, _) = try await RelayTestClient.attach(path: path, token: token)
        defer { await web.close() }
        let id = try #require(client.relayServers.first?.clients.first?.id)
        client.runCommandLine("/relay")
        #expect(client.lines(.status).contains { $0.text.contains("relay \u{02}cfg\u{02}: unix:\(path), 1 of 8 clients") })
        #expect(client.lines(.status).contains { $0.text.contains("\(id): test-web 1.0, token web (full), local socket") })
        client.runCommandLine("/relay kick \(id)")
        #expect(await web.closeCode() == 1000)
        #expect(await eventually { client.relayClientCount == 0 })
        client.runCommandLine("/relay kick 424242")
        #expect(client.lines(.status).contains { $0.text == "No relay client 424242" })

        await client.shutdown()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// A relay with no token gets one, made once and kept private.
    @Test func generatedTokensAreMadeOnceAndPrivate() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let statePath = directory + "/state/state.json"
        let tokenPath = directory + "/state/relay-gen.token"
        func start() async -> Client {
            let (client, _) = makeClient(port: server.port) { $0.relays = [RelayConfig(name: "gen", socket: path)] }
            client.environment.statePath = statePath
            client.start()
            _ = await eventually { client.relayServers.first?.listeners.isEmpty == false }
            return client
        }
        let client = await start()
        let mode = try FileManager.default.attributesOfItem(atPath: tokenPath)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let generated = try String(contentsOfFile: tokenPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(generated.count == 43)
        #expect(client.lines(.status).contains { $0.text.contains("no token configured, so swirc made one in \(tokenPath)") })
        let (web, _) = try await RelayTestClient.attach(path: path, token: generated)
        await web.close()
        await client.shutdown()

        let again = await start()
        #expect(again.lines(.status).contains { $0.text.contains("using the token in \(tokenPath)") })
        let (back, _) = try await RelayTestClient.attach(path: path, token: generated)
        await back.close()
        await again.shutdown()

        // A token from the environment or a command must be as long as a written one.
        var short = RelayConfig(name: "short", socket: directory + "/short.sock")
        short.tokens = [RelayTokenConfig(name: "web", secret: .command("echo short"))]
        let (shortClient, _) = makeClient(port: server.port) { $0.relays = [short] }
        shortClient.start()
        #expect(shortClient.relayServers.isEmpty)
        #expect(shortClient.lines(.status).contains { $0.text.contains("token web is shorter than 16 characters") })
        await shortClient.shutdown()
    }

    // MARK: Config

    @Test func relayConfigIsChecked() throws {
        let good = try Config.parse("""
        [[relay]]
        name = "local"
        socket = "~/.local/state/swirc/local.sock"
        max_clients = 4

        [[relay.tokens]]
        name = "web"
        token_env = "SWIRC_RELAY_WEB"

        [[relay]]
        name = "spare"
        enabled = false
        socket = "/tmp/spare.sock"
        """)
        #expect(good.relays.map(\.name) == ["local", "spare"])
        #expect(good.relays[0].maxClients == 4)
        #expect(good.relays[0].tokens == [RelayTokenConfig(name: "web", secret: .environment("SWIRC_RELAY_WEB"))])
        #expect(good.relays[1].enabled == false)
        #expect(good.relays[1].tokens.isEmpty)

        func problem(_ text: String) -> String? {
            do {
                _ = try Config.parse(text)
                return nil
            } catch {
                return "\(error)"
            }
        }
        #expect(problem("[[relay]]\nsocket = \"/tmp/a.sock\"")?.contains("name is required") == true)
        #expect(problem("[[relay]]\nname = \"a b\"\nsocket = \"/tmp/a.sock\"")?.contains("letters, digits") == true)
        #expect(problem("[[relay]]\nname = \"a\"")?.contains("set socket") == true)
        #expect(problem("[[relay]]\nname = \"a\"\nsocket = \"/tmp/a.sock\"\n[[relay]]\nname = \"A\"\nsocket = \"/tmp/b.sock\"")?.contains("more than one relay") == true)
        #expect(problem("[[relay]]\nname = \"a\"\nsocket = \"/tmp/a.sock\"\n[[relay]]\nname = \"b\"\nsocket = \"/tmp/a.sock\"")?.contains("more than one relay") == true)
        #expect(problem("[[relay]]\nname = \"a\"\nsocket = \"/tmp/a.sock\"\nlisten_on = [\"127.0.0.1:9440\"]")?.contains("unknown setting") == true)
        #expect(problem("[[relay]]\nname = \"a\"\nsocket = \"/tmp/a.sock\"\n[[relay.tokens]]\nname = \"t\"\ntoken = \"short\"")?.contains("at least 16") == true)
        #expect(problem("[[relay]]\nname = \"a\"\nsocket = \"/tmp/a.sock\"\n[[relay.tokens]]\nname = \"t\"\ntoken_env = \"X\"\nscope = \"root\"")?.contains("full, read or notify") == true)
        #expect(problem("[[relay]]\nname = \"a\"\nsocket = \"/tmp/a.sock\"\n[[relay.tokens]]\nname = \"t\"")?.contains("token, token_env or token_command") == true)

        // The sample's relay sections parse once uncommented.
        var inRelays = false
        let sample = Config.sample.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let text = String(line)
            if text.hasPrefix("# A relay lets") { inRelays = true }
            let setting = text.dropFirst(2)
            if inRelays, text.hasPrefix("# "), setting.hasPrefix("[[") || setting.contains(" = ") {
                return String(setting)
            }
            return text
        }.joined(separator: "\n")
        let parsed = try Config.parse(sample)
        #expect(parsed.relays.map(\.name) == ["local", "lan"])
        #expect(parsed.relays.map { $0.tokens.map(\.name) } == [["web"], ["ipad"]])
        #expect(parsed.relays[1].listen.map(\.description) == ["192.168.1.10:9440"])
    }
}
