import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import RelayServer

/// A WebSocket client for relay tests: it connects over a Unix socket, collects every frame,
/// and can send frames a well-behaved front-end never would.
struct RelayTestClient: Sendable {
    struct Inbox {
        var frames: [WebSocketFrame] = []
        var cursor = 0
        var closed = false
    }

    let channel: any Channel
    let inbox: NIOLockedValueBox<Inbox>

    struct UpgradeFailed: Error {}

    /// Where a test front-end connects.
    enum Endpoint: Sendable {
        case unix(String)
        case tcp(host: String, port: Int)
        /// TLS with no certificate checks: the tests use a self-signed certificate.
        case tls(host: String, port: Int)
    }

    /// Connects and upgrades. `answerPings` false plays a client whose network went away.
    static func connect(path: String, subprotocol: String = "swirc.v1", answerPings: Bool = true) async throws -> RelayTestClient {
        try await connect(to: .unix(path), subprotocol: subprotocol, answerPings: answerPings)
    }

    static func connect(to endpoint: Endpoint, subprotocol: String = "swirc.v1", origin: String? = nil,
                        answerPings: Bool = true) async throws -> RelayTestClient {
        let inbox = NIOLockedValueBox(Inbox())
        let upgraded = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        var tlsContext: NIOSSLContext?
        if case .tls = endpoint {
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.certificateVerification = .none
            tlsContext = try NIOSSLContext(configuration: configuration)
        }
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { [tlsContext] channel in
                let upgrader = NIOWebSocketClientUpgrader(maxFrameSize: 1 << 24, automaticErrorHandling: false) { channel, _ in
                    channel.eventLoop.makeCompletedFuture {
                        channel.pipeline.syncOperations.removeHandler(name: "upgrade-watcher", promise: nil)
                        try channel.pipeline.syncOperations.addHandler(FrameCollector(inbox: inbox, answerPings: answerPings))
                        upgraded.succeed()
                    }
                }
                return channel.eventLoop.makeCompletedFuture {
                    if let tlsContext {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: tlsContext, serverHostname: nil))
                    }
                    // The relay sends hello right after its 101 answer, often in the same read;
                    // NIO's default drops bytes that follow the response.
                    try channel.pipeline.syncOperations.addHTTPClientHandlers(
                        leftOverBytesStrategy: .forwardBytes,
                        withClientUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
                    )
                    try channel.pipeline.syncOperations.addHandler(UpgradeFailureWatcher(promise: upgraded), name: "upgrade-watcher")
                }
            }
        let channel: any Channel
        switch endpoint {
        case .unix(let path): channel = try await bootstrap.connect(unixDomainSocketPath: path).get()
        case .tcp(let host, let port), .tls(let host, let port): channel = try await bootstrap.connect(host: host, port: port).get()
        }
        var headers = HTTPHeaders([("Host", "localhost"), ("Content-Length", "0")])
        if !subprotocol.isEmpty { headers.add(name: "Sec-WebSocket-Protocol", value: subprotocol) }
        if let origin { headers.add(name: "Origin", value: origin) }
        channel.write(HTTPClientRequestPart.head(HTTPRequestHead(version: .http1_1, method: .GET, uri: "/relay", headers: headers)), promise: nil)
        channel.writeAndFlush(HTTPClientRequestPart.end(nil), promise: nil)
        let timeout = channel.eventLoop.scheduleTask(in: .seconds(5)) { upgraded.fail(UpgradeFailed()) }
        defer { timeout.cancel() }
        do {
            try await upgraded.futureResult.get()
        } catch {
            try? await channel.close()
            throw error
        }
        return RelayTestClient(channel: channel, inbox: inbox)
    }

    /// Connects, reads hello, logs in and syncs. Returns the client and the hello message.
    static func attach(path: String, token: String, sync: String = #"{"id":2,"type":"sync"}"#) async throws -> (RelayTestClient, JSONValue) {
        try await attach(to: .unix(path), token: token, sync: sync)
    }

    static func attach(to endpoint: Endpoint, token: String, sync: String = #"{"id":2,"type":"sync"}"#) async throws -> (RelayTestClient, JSONValue) {
        let client = try await connect(to: endpoint)
        guard let hello = await client.message() else { throw UpgradeFailed() }
        client.send(#"{"id":1,"type":"auth","token":"\#(token)","client":{"name":"test-web","version":"1.0"}}"#)
        guard await client.response(to: 1)?["ok"] == .bool(true) else { throw UpgradeFailed() }
        client.send(sync)
        guard await client.response(to: 2)?["ok"] == .bool(true) else { throw UpgradeFailed() }
        return (client, hello)
    }

    func send(_ text: String) {
        send(WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(string: text)))
    }

    func send(_ frame: WebSocketFrame) {
        channel.writeAndFlush(frame, promise: nil)
    }

    func close() async {
        try? await channel.close()
    }

    /// The next frame, or nil once the connection is closed and every frame was read.
    func nextFrame(timeout: Duration = .seconds(5)) async -> WebSocketFrame? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let next: (frame: WebSocketFrame?, done: Bool) = inbox.withLockedValue { inbox in
                if inbox.cursor < inbox.frames.count {
                    inbox.cursor += 1
                    return (inbox.frames[inbox.cursor - 1], false)
                }
                return (nil, inbox.closed)
            }
            if let frame = next.frame { return frame }
            if next.done { return nil }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    /// The next text message, parsed; nil at a close frame, the end or the timeout.
    func message(timeout: Duration = .seconds(5)) async -> JSONValue? {
        await text(timeout: timeout).flatMap(JSONValue.parse)
    }

    /// The next text message as it was sent; nil at a close frame, the end or the timeout.
    func text(timeout: Duration = .seconds(5)) async -> String? {
        while let frame = await nextFrame(timeout: timeout) {
            switch frame.opcode {
            case .text:
                return String(buffer: frame.unmaskedData)
            case .connectionClose:
                // Left for closeCode() to read.
                inbox.withLockedValue { $0.cursor -= 1 }
                return nil
            default:
                continue
            }
        }
        return nil
    }

    /// Reads messages until one matches, and returns it.
    func message(where predicate: @Sendable (JSONValue) -> Bool, timeout: Duration = .seconds(5)) async -> JSONValue? {
        while let message = await message(timeout: timeout) {
            if predicate(message) { return message }
        }
        return nil
    }

    /// Every message up to and including the response to request `id`.
    func messages(through id: Int) async -> [JSONValue] {
        var seen: [JSONValue] = []
        while let message = await message() {
            seen.append(message)
            if message["re"] == .int(id) { break }
        }
        return seen
    }

    func response(to id: Int) async -> JSONValue? {
        await message { $0["re"] == .int(id) }
    }

    /// Reads until the server's close frame and returns its code; nil if the connection ended
    /// without one.
    func closeCode(timeout: Duration = .seconds(5)) async -> UInt16? {
        while let frame = await nextFrame(timeout: timeout) {
            guard frame.opcode == .connectionClose else { continue }
            var data = frame.unmaskedData
            return data.readInteger(as: UInt16.self)
        }
        return nil
    }

    /// Waits for the connection to end.
    func waitUntilClosed(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if inbox.withLockedValue({ $0.closed }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

private final class FrameCollector: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    let inbox: NIOLockedValueBox<RelayTestClient.Inbox>
    let answerPings: Bool

    init(inbox: NIOLockedValueBox<RelayTestClient.Inbox>, answerPings: Bool) {
        self.inbox = inbox
        self.answerPings = answerPings
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if frame.opcode == .ping, answerPings {
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        }
        inbox.withLockedValue { $0.frames.append(frame) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        inbox.withLockedValue { $0.closed = true }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Fails the upgrade when the server answers with anything but 101.
private final class UpgradeFailureWatcher: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart

    let promise: EventLoopPromise<Void>

    init(promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head(let head) = unwrapInboundIn(data) {
            promise.fail(HTTPStatusError(status: head.status))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
        context.close(promise: nil)
    }
}

struct HTTPStatusError: Error, Equatable {
    let status: HTTPResponseStatus
}

/// Sends raw bytes over a Unix socket and returns everything the other side sends back
/// before it hangs up.
func rawExchange(path: String, _ request: String) async throws -> String {
    let received = NIOLockedValueBox(ByteBuffer())
    let closed = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(RawCollector(received: received, closed: closed))
            }
        }
        .connect(unixDomainSocketPath: path).get()
    try await channel.writeAndFlush(ByteBuffer(string: request))
    let timeout = channel.eventLoop.scheduleTask(in: .seconds(5)) { channel.close(promise: nil) }
    try? await closed.futureResult.get()
    timeout.cancel()
    return String(buffer: received.withLockedValue { $0 })
}

private final class RawCollector: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    let received: NIOLockedValueBox<ByteBuffer>
    let closed: EventLoopPromise<Void>

    init(received: NIOLockedValueBox<ByteBuffer>, closed: EventLoopPromise<Void>) {
        self.received = received
        self.closed = closed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        _ = received.withLockedValue { $0.writeBuffer(&buffer) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        closed.succeed()
        context.fireChannelInactive()
    }
}
