import Foundation
import IRCProtocol
import NIOCore
import NIOPosix
import NIOSSL
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Everything needed to reach and register with one server.
public struct ConnectionSettings: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var useTLS: Bool
    public var verifyCertificate: Bool
    /// PEM file with the client certificate for CertFP / SASL EXTERNAL.
    public var clientCertificatePath: String?
    /// PEM file with the private key; defaults to the certificate file.
    public var clientKeyPath: String?
    public var session: SessionConfiguration

    public var reconnect = true
    public var connectTimeout: Duration = .seconds(30)
    public var registrationTimeout: Duration = .seconds(90)
    /// How often to send a lag-measuring PING once registered.
    public var pingInterval: Duration = .seconds(60)
    /// A PING unanswered for this long, or this long without any data, marks the link dead.
    public var pingTimeout: Duration = .seconds(150)
    /// Lines that may be sent at once before the flood limiter paces output.
    public var floodBurst = 5
    /// Pace of the flood limiter after the burst.
    public var floodInterval: Duration = .milliseconds(2200)
    public var maximumReconnectDelay: Duration = .seconds(300)

    public init(host: String, port: Int, useTLS: Bool, verifyCertificate: Bool = true,
                clientCertificatePath: String? = nil, clientKeyPath: String? = nil,
                session: SessionConfiguration) {
        self.host = host
        self.port = port
        self.useTLS = useTLS
        self.verifyCertificate = verifyCertificate
        self.clientCertificatePath = clientCertificatePath
        self.clientKeyPath = clientKeyPath
        self.session = session
    }
}

/// What a connection reports to its owner, in order.
public enum ConnectionEvent: Sendable, Equatable {
    case connecting(attempt: Int)
    /// The TCP (and TLS, when enabled) connection is up; registration starts.
    case connected(secure: Bool)
    case session(SessionEvent)
    /// Round-trip time of the last lag PING.
    case lag(Duration)
    /// The connection ended. `reconnectIn` is set when another attempt is scheduled.
    case disconnected(reason: String, reconnectIn: Duration?)
}

/// One server connection with automatic reconnect, keepalive and flood control.
///
/// All methods are non-blocking and thread-safe; commands are processed in the order they are made.
public final class ServerConnection: Sendable {
    enum Command: Sendable {
        case connect
        case disconnect(quitMessage: String?)
        case send(IRCMessage)
        case update(ConnectionSettings)
        case shutdown
    }

    /// Connection events. The stream finishes after `shutdown()`.
    public let events: AsyncStream<ConnectionEvent>
    private let commands: AsyncStream<Command>.Continuation

    public init(settings: ConnectionSettings, eventLoopGroup: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        let (events, eventContinuation) = AsyncStream.makeStream(of: ConnectionEvent.self, bufferingPolicy: .unbounded)
        let (commandStream, commandContinuation) = AsyncStream.makeStream(of: Command.self, bufferingPolicy: .unbounded)
        self.events = events
        self.commands = commandContinuation
        let worker = ConnectionWorker(settings: settings, group: eventLoopGroup, events: eventContinuation)
        Task { await worker.run(commandStream) }
    }

    /// Connects, and keeps reconnecting with backoff until `disconnect` is called. While it
    /// waits to reconnect, this tries again at once.
    public func connect() { commands.yield(.connect) }

    /// Sends QUIT (when connected), closes the connection and stops reconnecting.
    public func disconnect(quitMessage: String? = nil) { commands.yield(.disconnect(quitMessage: quitMessage)) }

    /// Queues a message. PONG and QUIT skip the flood limiter.
    public func send(_ message: IRCMessage) { commands.yield(.send(message)) }

    /// Settings used from the next connection attempt on.
    public func update(settings: ConnectionSettings) { commands.yield(.update(settings)) }

    /// Closes everything and finishes `events`.
    public func shutdown() {
        commands.yield(.shutdown)
        commands.finish()
    }
}

// MARK: - Worker

actor ConnectionWorker {
    private var settings: ConnectionSettings
    private let group: any EventLoopGroup
    private let events: AsyncStream<ConnectionEvent>.Continuation
    private var session: IRCSession
    private let clock = ContinuousClock()

    private var wantConnected = false
    private var loopTask: Task<Void, Never>?
    private var failures = 0
    /// The wait before the next attempt; `connect` cancels it to try at once.
    private var reconnectWait: Task<Void, Never>?

    // Per-connection state.
    private var channel: (any Channel)?
    private var writer: NIOAsyncChannelOutboundWriter<IRCMessage>?
    private var priorityQueue: [IRCMessage] = []
    private var normalQueue: [IRCMessage] = []
    private var pumpTask: Task<Void, Never>?
    private var tokens: Double = 0
    private var lastRefill: ContinuousClock.Instant
    private var connectedAt: ContinuousClock.Instant
    private var lastReceived: ContinuousClock.Instant
    private var lastPingSent: ContinuousClock.Instant
    /// When the lag PING that is waiting for its PONG was sent.
    private var outstandingPing: ContinuousClock.Instant?
    /// The name the server gave itself in 001, used as the lag PING token.
    private var serverName: String?
    private var registered = false
    private var closeReason: String?
    /// SASL was required and failed: the connection is closing, and nothing more is read from it.
    private var loginFailed = false

    init(settings: ConnectionSettings, group: any EventLoopGroup, events: AsyncStream<ConnectionEvent>.Continuation) {
        self.settings = settings
        self.group = group
        self.events = events
        self.session = IRCSession(configuration: settings.session)
        let now = ContinuousClock.now
        self.lastRefill = now
        self.connectedAt = now
        self.lastReceived = now
        self.lastPingSent = now
    }

    func run(_ commands: AsyncStream<ServerConnection.Command>) async {
        for await command in commands {
            switch command {
            case .connect:
                if let task = loopTask {
                    if task.isCancelled {
                        await task.value
                    } else {
                        wantConnected = true
                        // Waiting to reconnect: try now, and start the backoff over.
                        if let reconnectWait {
                            failures = 0
                            reconnectWait.cancel()
                        }
                        continue
                    }
                }
                wantConnected = true
                failures = 0
                loopTask = Task { await self.connectionLoop() }

            case .disconnect(let quitMessage):
                wantConnected = false
                if let writer, let channel {
                    priorityQueue.removeAll()
                    normalQueue.removeAll()
                    let quit = quitMessage.map { IRCMessage("QUIT", $0) } ?? IRCMessage("QUIT")
                    try? await writer.write(quit)
                    // Give the server a moment to close the link itself, then close it.
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        channel.close(promise: nil)
                    }
                } else {
                    loopTask?.cancel()
                    channel?.close(promise: nil)
                }

            case .send(let message):
                enqueue(message, priority: Self.bypassesFloodControl(message) || !registered)

            case .update(let newSettings):
                settings = newSettings
                session.reconfigure(newSettings.session)

            case .shutdown:
                wantConnected = false
                loopTask?.cancel()
                channel?.close(promise: nil)
                await loopTask?.value
                events.finish()
                return
            }
        }
    }

    static func bypassesFloodControl(_ message: IRCMessage) -> Bool {
        ["PONG", "QUIT", "PING"].contains(message.command)
    }

    // MARK: Connection loop

    private func connectionLoop() async {
        var attempt = 0
        while wantConnected, !Task.isCancelled {
            attempt += 1
            events.yield(.connecting(attempt: attempt))
            closeReason = nil
            loginFailed = false
            registered = false

            var reason: String
            do {
                try await runConnection()
                reason = closeReason ?? "Connection closed by the server"
            } catch {
                reason = closeReason ?? Self.describe(error)
            }
            let wasRegistered = registered
            teardown()

            if wasRegistered { failures = 0 }
            failures += 1

            guard wantConnected, settings.reconnect, !Task.isCancelled else {
                wantConnected = false
                events.yield(.disconnected(reason: reason, reconnectIn: nil))
                break
            }
            let delay = backoff()
            events.yield(.disconnected(reason: reason, reconnectIn: delay))
            let wait = Task<Void, Never> { try? await Task.sleep(for: delay) }
            reconnectWait = wait
            await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
            reconnectWait = nil
            if Task.isCancelled {
                events.yield(.disconnected(reason: "Reconnect cancelled", reconnectIn: nil))
                break
            }
        }
        loopTask = nil
    }

    private func backoff() -> Duration {
        let exponent = min(failures, 9)
        let base = Double(1 << exponent) // 2, 4, 8, ... seconds
        let maximum = Double(settings.maximumReconnectDelay.components.seconds)
        let jittered = min(base, maximum) * Double.random(in: 0.85...1.15)
        return .milliseconds(Int(jittered * 1000))
    }

    private func runConnection() async throws {
        let sslContext = settings.useTLS ? try makeSSLContext() : nil
        let host = settings.host
        let serverHostname = Self.isIPAddress(host) ? nil : host
        let timeout = TimeAmount.nanoseconds(Int64(settings.connectTimeout.components.seconds) * 1_000_000_000)

        let asyncChannel = try await ClientBootstrap(group: group)
            .connectTimeout(timeout)
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .connect(host: host, port: settings.port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let tls = try NIOSSLClientHandler(context: sslContext, serverHostname: serverHostname)
                        try channel.pipeline.syncOperations.addHandler(tls)
                    }
                    try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(IRCLineDecoder()))
                    try channel.pipeline.syncOperations.addHandler(MessageToByteHandler(IRCLineEncoder()))
                    return try NIOAsyncChannel<IRCMessage, IRCMessage>(wrappingChannelSynchronously: channel)
                }
            }

        guard wantConnected, !Task.isCancelled else {
            // Disconnected while connecting. executeThenClose finishes the writer; dropping
            // it unfinished is a precondition failure in NIO, which crashed swirc.
            closeReason = "Disconnected"
            try? await asyncChannel.executeThenClose { _, _ in }
            return
        }

        try await asyncChannel.executeThenClose { inbound, outbound in
            self.established(channel: asyncChannel.channel, writer: outbound)
            let keepalive = Task { await self.keepaliveLoop() }
            defer { keepalive.cancel() }
            for try await message in inbound {
                self.receive(message)
            }
        }
    }

    private func established(channel: any Channel, writer: NIOAsyncChannelOutboundWriter<IRCMessage>) {
        let now = clock.now
        self.channel = channel
        self.writer = writer
        connectedAt = now
        lastReceived = now
        lastPingSent = now
        lastRefill = now
        tokens = Double(settings.floodBurst)
        outstandingPing = nil
        serverName = nil
        events.yield(.connected(secure: settings.useTLS))
        perform(session.start())
    }

    private func teardown() {
        session.reset()
        channel = nil
        writer = nil
        pumpTask?.cancel()
        pumpTask = nil
        priorityQueue.removeAll()
        normalQueue.removeAll()
        outstandingPing = nil
    }

    private func close(reason: String) {
        if closeReason == nil { closeReason = reason }
        channel?.close(promise: nil)
    }

    // MARK: Inbound

    private func receive(_ message: IRCMessage) {
        guard !loginFailed else { return }
        lastReceived = clock.now
        if message.command == Numeric.welcome, let source = message.source, source.user == nil, source.host == nil {
            serverName = source.nick
        }
        perform(session.receive(message))
    }

    private func perform(_ outputs: [SessionOutput]) {
        for output in outputs {
            switch output {
            case .send(let message):
                enqueue(message, priority: true)
            case .event(let event):
                switch event {
                case .pong:
                    // Any PONG answers it: some servers reply to a PING that carries their own
                    // name with our nick instead of the token.
                    if let sentAt = outstandingPing {
                        outstandingPing = nil
                        events.yield(.lag(clock.now - sentAt))
                    }
                    continue
                case .registered:
                    registered = true
                case .loginRequired(let reason):
                    // Never go on without the login: what follows, such as being registered,
                    // is dropped. The next attempt comes after the usual backoff.
                    loginFailed = true
                    events.yield(.session(event))
                    close(reason: reason)
                    return
                default:
                    break
                }
                events.yield(.session(event))
            }
        }
    }

    // MARK: Keepalive

    private func keepaliveLoop() async {
        while !Task.isCancelled {
            // Check at least as often as PINGs are due, so a short interval is honoured.
            let tick = max(.milliseconds(50), min(.seconds(5), settings.pingInterval))
            do { try await Task.sleep(for: tick) } catch { return }
            keepaliveTick()
        }
    }

    /// The token of a lag PING: the server's own name, or the host we dialled before 001.
    ///
    /// irssi and WeeChat do the same, so the PING says nothing about which client sent it.
    /// Only one lag PING is outstanding at a time, so its PONG needs no unique token.
    static func pingToken(serverName: String?, host: String) -> String {
        if let serverName, !serverName.isEmpty, !serverName.contains(" ") { return serverName }
        return host
    }

    private func keepaliveTick() {
        guard channel != nil else { return }
        let now = clock.now
        if !registered, now - connectedAt > settings.registrationTimeout {
            close(reason: "Registration timed out")
            return
        }
        if let sentAt = outstandingPing, now - sentAt > settings.pingTimeout {
            close(reason: "Ping timeout (\(settings.pingTimeout.components.seconds) seconds)")
            return
        }
        if now - lastReceived > settings.pingTimeout {
            close(reason: "No data from the server for \(settings.pingTimeout.components.seconds) seconds")
            return
        }
        if registered, outstandingPing == nil, now - lastPingSent >= settings.pingInterval {
            let token = Self.pingToken(serverName: serverName, host: settings.host)
            outstandingPing = now
            lastPingSent = now
            enqueue(IRCMessage("PING", token), priority: true)
        }
    }

    // MARK: Outbound with flood control

    private func enqueue(_ message: IRCMessage, priority: Bool) {
        guard writer != nil else { return }
        if priority { priorityQueue.append(message) } else { normalQueue.append(message) }
        if pumpTask == nil {
            pumpTask = Task { await self.pump() }
        }
    }

    private func pump() async {
        while let writer, !Task.isCancelled {
            if !priorityQueue.isEmpty {
                let message = priorityQueue.removeFirst()
                await write(message, using: writer)
                continue
            }
            guard !normalQueue.isEmpty else { break }
            refillTokens()
            if tokens >= 1 {
                tokens -= 1
                let message = normalQueue.removeFirst()
                await write(message, using: writer)
                continue
            }
            // Wake up regularly so priority lines are never stuck behind the limiter.
            let interval = Double(settings.floodInterval.components.attoseconds) / 1e18
                + Double(settings.floodInterval.components.seconds)
            let wait = max(0.01, min(0.1, (1 - tokens) * interval))
            try? await Task.sleep(for: .milliseconds(Int(wait * 1000)))
        }
        pumpTask = nil
    }

    private func refillTokens() {
        let now = clock.now
        let elapsed = now - lastRefill
        let interval = settings.floodInterval
        let gained = elapsed / interval
        if gained > 0 {
            tokens = min(Double(settings.floodBurst), tokens + gained)
            lastRefill = now
        }
    }

    private func write(_ message: IRCMessage, using writer: NIOAsyncChannelOutboundWriter<IRCMessage>) async {
        do {
            try await writer.write(message)
        } catch {
            close(reason: "Write failed: \(Self.describe(error))")
        }
    }

    // MARK: Helpers

    private func makeSSLContext() throws -> NIOSSLContext {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.certificateVerification = settings.verifyCertificate ? .fullVerification : .none
        if let certificatePath = settings.clientCertificatePath {
            let path = NSString(string: certificatePath).expandingTildeInPath
            let keyPath = NSString(string: settings.clientKeyPath ?? certificatePath).expandingTildeInPath
            configuration.certificateChain = try NIOSSLCertificate.fromPEMFile(path).map { .certificate($0) }
            configuration.privateKey = .privateKey(try NIOSSLPrivateKey(file: keyPath, format: .pem))
        }
        return try NIOSSLContext(configuration: configuration)
    }

    static func isIPAddress(_ host: String) -> Bool {
        (try? SocketAddress(ipAddress: host, port: 0)) != nil
    }

    /// Whether TLS failed because the server's certificate was refused. On macOS a wrong host name
    /// looks like any other refusal, and BoringSSL gives its reason only in the text of the error.
    private static func isUntrustedCertificate(_ error: any Error) -> Bool {
        if let error = error as? NIOSSLExtraError { return error == .failedToValidateHostname }
        switch error as? NIOSSLError {
        case .unableToValidateCertificate: return true
        case .handshakeFailed(.sslError(let stack)):
            return stack.contains { $0.description.contains("CERTIFICATE_VERIFY_FAILED") }
        default: return false
        }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? ChannelError {
            switch error {
            case .connectTimeout: return "Connection timed out"
            case .eof, .ioOnClosedChannel, .alreadyClosed, .outputClosed: return "Connection closed"
            default: return "\(error)"
            }
        }
        if let error = error as? NIOConnectionError {
            if let first = error.connectionErrors.first {
                return "Could not connect to \(error.host):\(error.port): \(describe(first.error))"
            }
            if let dns = error.dnsAAAAError ?? error.dnsAError {
                return "Could not resolve \(error.host): \(dns)"
            }
            return "Could not connect to \(error.host):\(error.port)"
        }
        if let error = error as? IOError {
            // NIO's own description has stray parentheses and names the system call. strerror
            // returns a C string that is copied before anything else can run on this thread.
            return unsafe String(cString: strerror(error.errnoCode))
        }
        if isUntrustedCertificate(error) {
            return "The server's certificate could not be verified. It may be self-signed, expired or for another "
                + "host name. If you trust this server anyway, set tls_verify = false for it"
        }
        if let error = error as? NIOSSLError {
            return "TLS error: \(error)"
        }
        return "\(error)"
    }
}
