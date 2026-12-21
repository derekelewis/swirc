import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOWebSocket

/// What a relay connection hands to its session.
enum RelayInbound: Sendable {
    /// One complete text message, already checked to be UTF-8.
    case message(String)
    case closed
}

/// Limits that the event-loop side of a connection enforces.
struct ConnectionLimits: Sendable {
    var maxMessageSize: Int
    var outboundLimit: Int
    /// How long a client may stay past `outboundLimit` before it is dropped. Past four times
    /// the limit it is dropped at once.
    var outboundGrace: TimeAmount
    var pingInterval: TimeAmount
    /// How long to wait for the client's close frame after sending ours.
    var closeTimeout: TimeAmount
    /// Messages handed to the session but not yet handled; past this, reading stops.
    var maxInFlight: Int
}

/// One front-end's WebSocket, as the main actor sees it. Every method may be called from any
/// thread; the work happens on the channel's event loop.
final class RelayConnection: Sendable {
    let channel: Channel
    let inbound: AsyncStream<RelayInbound>
    private let handler: NIOLoopBound<RelayFrameHandler>

    init(channel: Channel, inbound: AsyncStream<RelayInbound>, handler: NIOLoopBound<RelayFrameHandler>) {
        self.channel = channel
        self.inbound = inbound
        self.handler = handler
    }

    /// Sends one text message.
    func send(_ text: String) {
        send(ByteBuffer(string: text))
    }

    /// Sends one text message that is already encoded; several connections can share it.
    func send(_ buffer: ByteBuffer) {
        channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer), promise: nil)
    }

    /// Sends one message of a sync snapshot. Snapshot messages do not count toward the
    /// outbound limit: a big snapshot is sent once, all together, and a client that could
    /// not take it in time would get the same snapshot again on every reconnect.
    func sendSnapshot(_ text: String) {
        let handler = self.handler
        let buffer = ByteBuffer(string: text)
        handler.eventLoop.execute { handler.value.writeSnapshot(buffer) }
    }

    /// Starts the closing handshake with `code`; the connection ends shortly after.
    func close(_ code: RelayCloseCode, reason: String = "") {
        let handler = self.handler
        handler.eventLoop.execute { handler.value.startClose(code: code.rawValue, reason: reason) }
    }

    /// The session has handled one message, so reading may go on.
    func consumed() {
        let handler = self.handler
        handler.eventLoop.execute { handler.value.messageConsumed() }
    }
}

/// The WebSocket end of a relay connection: reassembles text messages, answers pings, sends
/// keepalive pings, caps what may wait to be sent, and runs the closing handshake.
final class RelayFrameHandler: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = Never
    typealias OutboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private enum State { case open, closing, closed }

    private let limits: ConnectionLimits
    private let continuation: AsyncStream<RelayInbound>.Continuation
    private var context: ChannelHandlerContext?
    private var state = State.open

    private var fragments: ByteBuffer?
    private var fragmentsAreText = false

    private var missedPongs = 0
    private var keepalive: RepeatedTask?

    private var pendingBytes = 0
    /// Snapshot bytes still waiting to go out; they are not in `pendingBytes`.
    private var pendingSnapshotBytes = 0
    private var overLimitTimer: Scheduled<Void>?
    private var closeTimer: Scheduled<Void>?

    private var inFlight = 0
    private var readHeld = false

    init(limits: ConnectionLimits, continuation: AsyncStream<RelayInbound>.Continuation) {
        self.limits = limits
        self.continuation = continuation
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        keepalive = context.eventLoop.scheduleRepeatedTask(initialDelay: limits.pingInterval, delay: limits.pingInterval) { _ in
            bound.value.keepaliveTick()
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish()
        self.context = nil
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    private func finish() {
        state = .closed
        keepalive?.cancel()
        keepalive = nil
        overLimitTimer?.cancel()
        closeTimer?.cancel()
        continuation.yield(.closed)
        continuation.finish()
    }

    // MARK: Inbound

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .binary:
            guard fragments == nil else { return protocolError("a new message started before the last one ended") }
            if frame.opcode == .binary {
                return startClose(code: RelayCloseCode.unsupportedData.rawValue, reason: "binary frames are not supported")
            }
            if frame.fin {
                deliver(frame.unmaskedData)
            } else {
                fragments = frame.unmaskedData
                fragmentsAreText = true
                checkFragmentSize()
            }
        case .continuation:
            guard var buffer = fragments else { return protocolError("continuation without a message") }
            var data = frame.unmaskedData
            buffer.writeBuffer(&data)
            fragments = buffer
            guard checkFragmentSize() else { return }
            if frame.fin {
                fragments = nil
                deliver(buffer)
            }
        case .ping:
            guard state == .open else { return }
            context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        case .pong:
            missedPongs = 0
        case .connectionClose:
            if state == .open {
                // Echo the client's code, as RFC 6455 asks, then hang up.
                var data = frame.unmaskedData
                let code = data.readWebSocketErrorCode() ?? .normalClosure
                var reply = context.channel.allocator.buffer(capacity: 2)
                reply.write(webSocketErrorCode: code)
                state = .closing
                let loopBound = context.loopBound
                context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: reply)))
                    .whenComplete { _ in loopBound.value.close(promise: nil) }
            } else {
                context.close(promise: nil)
            }
        default:
            protocolError("unknown opcode")
        }
    }

    @discardableResult
    private func checkFragmentSize() -> Bool {
        guard let fragments, fragments.readableBytes > limits.maxMessageSize else { return true }
        self.fragments = nil
        startClose(code: 1009, reason: "message too large")
        return false
    }

    private func deliver(_ buffer: ByteBuffer) {
        guard state == .open else { return }
        guard buffer.readableBytes <= limits.maxMessageSize else {
            return startClose(code: 1009, reason: "message too large")
        }
        guard let text = String(validating: buffer.readableBytesView, as: UTF8.self) else {
            return startClose(code: RelayCloseCode.invalidData.rawValue, reason: "text is not UTF-8")
        }
        inFlight += 1
        continuation.yield(.message(text))
    }

    private func protocolError(_ reason: String) {
        fragments = nil
        startClose(code: 1002, reason: reason)
    }

    // MARK: Reading

    func read(context: ChannelHandlerContext) {
        // A client that sends faster than swirc handles its requests waits for TCP instead of
        // growing a queue.
        if inFlight >= limits.maxInFlight {
            readHeld = true
            return
        }
        context.read()
    }

    func messageConsumed() {
        inFlight = max(0, inFlight - 1)
        if readHeld, inFlight < limits.maxInFlight, let context {
            readHeld = false
            context.read()
        }
    }

    // MARK: Outbound

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard state == .open else {
            promise?.fail(ChannelError.ioOnClosedChannel)
            return
        }
        let frame = unwrapOutboundIn(data)
        let size = frame.length
        pendingBytes += size
        let promise = promise ?? context.eventLoop.makePromise()
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        promise.futureResult.whenComplete { _ in bound.value.wrote(size) }
        context.write(data, promise: promise)
        checkOutbound(context: context)
    }

    /// Writes a snapshot message outside the outbound limit. It is written from this handler,
    /// so `write` does not count it.
    func writeSnapshot(_ buffer: ByteBuffer) {
        guard state == .open, let context else { return }
        let frame = WebSocketFrame(fin: true, opcode: .text, data: buffer)
        let size = frame.length
        pendingSnapshotBytes += size
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        context.writeAndFlush(wrapOutboundOut(frame)).whenComplete { _ in bound.value.pendingSnapshotBytes -= size }
    }

    private func wrote(_ size: Int) {
        pendingBytes -= size
        if pendingBytes <= limits.outboundLimit {
            overLimitTimer?.cancel()
            overLimitTimer = nil
        }
    }

    private func checkOutbound(context: ChannelHandlerContext) {
        guard pendingBytes > limits.outboundLimit, state == .open else { return }
        if pendingBytes > limits.outboundLimit * 4 {
            return fellBehind()
        }
        if overLimitTimer == nil {
            let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
            overLimitTimer = context.eventLoop.scheduleTask(in: limits.outboundGrace) {
                bound.value.fellBehind()
            }
        }
    }

    private func fellBehind() {
        overLimitTimer = nil
        guard pendingBytes > limits.outboundLimit else { return }
        // Live events wait behind a snapshot still going out; the grace period starts over
        // once the snapshot is through.
        if pendingSnapshotBytes > 0, pendingBytes <= limits.outboundLimit * 4, let context {
            let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
            overLimitTimer = context.eventLoop.scheduleTask(in: limits.outboundGrace) { bound.value.fellBehind() }
            return
        }
        startClose(code: RelayCloseCode.tooSlow.rawValue, reason: "too far behind")
    }

    // MARK: Keepalive and closing

    private func keepaliveTick() {
        guard state == .open, let context else { return }
        if missedPongs >= 2 {
            // Nothing came back for two intervals: the client or its network is gone.
            state = .closed
            context.close(promise: nil)
            return
        }
        missedPongs += 1
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .ping, data: context.channel.allocator.buffer(capacity: 0))), promise: nil)
    }

    /// Sends a close frame and hangs up when the client answers or after `closeTimeout`.
    func startClose(code: UInt16, reason: String) {
        guard state == .open, let context else { return }
        state = .closing
        var data = context.channel.allocator.buffer(capacity: 2 + reason.utf8.count)
        data.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(code)))
        // Close reasons are capped at 123 bytes by the protocol.
        data.writeString(String(decoding: reason.utf8.prefix(120), as: UTF8.self))
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: data)), promise: nil)
        let loopBound = context.loopBound
        closeTimer = context.eventLoop.scheduleTask(in: limits.closeTimeout) {
            loopBound.value.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // WebSocketProtocolErrorHandler already answers protocol errors with a close frame and
        // hangs up once it is sent; anything else ends the connection here.
        guard !(error is NIOWebSocketError) else { return }
        state = .closed
        context.close(promise: nil)
    }
}

/// Answers HTTP requests that are not a WebSocket upgrade to the relay, and closes connections
/// that never finish their upgrade.
final class RelayHTTPRejectHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    static let name = "relay-reject"

    private let timeout: TimeAmount
    private let origins: NIOLockedValueBox<[String]>
    private var timer: Scheduled<Void>?
    private var responded = false

    init(timeout: TimeAmount, origins: NIOLockedValueBox<[String]>) {
        self.timeout = timeout
        self.origins = origins
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let loopBound = context.loopBound
        timer = context.eventLoop.scheduleTask(in: timeout) {
            loopBound.value.close(promise: nil)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        timer?.cancel()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let head) = unwrapInboundIn(data), !responded else { return }
        responded = true
        // A request that reaches this handler was not upgraded, so there is always a reason.
        let refusal = RelayServer.refusal(for: head, allowedOrigins: origins.withLockedValue { $0 })
            ?? (.badRequest, "swirc relay: connect with a WebSocket using the subprotocol \(RelayServer.subprotocol)")
        let status = refusal.status
        let body = refusal.text + "\n"
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        headers.add(name: "Content-Length", value: String(body.utf8.count))
        headers.add(name: "Connection", value: "close")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(string: body)))), promise: nil)
        let loopBound = context.loopBound
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            loopBound.value.close(promise: nil)
        }
    }
}
