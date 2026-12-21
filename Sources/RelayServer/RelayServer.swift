import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import RelayProtocol

/// What `/relay` shows about one front-end.
public struct RelayClientInfo: Sendable, Equatable {
    public var id: Int
    public var relay: String
    public var name: String?
    public var version: String?
    /// The token it logged in with; nil while it has not logged in.
    public var token: String?
    public var scope: RelayScope?
    public var peer: String
    public var since: Date
    /// True once it has synced and receives live events.
    public var live: Bool
}

/// One relay: its listener, its tokens and its front-ends. swirc runs one per `[[relay]]`
/// table, and they all share the same host.
@MainActor
public final class RelayServer {
    /// The only HTTP path that upgrades to the relay.
    public nonisolated static let path = "/relay"
    /// The WebSocket subprotocol a front-end must offer; a new major version gets a new name.
    public nonisolated static let subprotocol = "swirc.v1"
    /// Optional parts of the protocol this swirc speaks, sent in hello.
    static let features = ["history", "members", "presence", "notify"]

    public private(set) var settings: RelaySettings
    weak var host: (any RelayHost)?
    private let group: any EventLoopGroup
    /// Open listeners, each with how `/relay` shows it.
    private var listenerChannels: [(label: String, channel: any Channel)] = []
    private(set) var sessions: [RelaySession] = []
    private var subscription: Int?
    /// The listeners are open.
    private var running = false
    /// `start()` is opening them.
    private var starting = false
    /// `stop()` was called. A relay is never started again after that; a new one takes its
    /// place, so a start that `stop()` overtook closes whatever it opened.
    private var stopped = false
    /// Counts open connections against `settings.maxConnections`.
    private let gate: ConnectionGate
    private var lastGateNote: Date?
    private var refusedSinceGateNote = 0
    /// The allowed origins, read on the event loop when a front-end upgrades.
    private let origins: NIOLockedValueBox<[String]>

    private var lastFailureNote: Date?
    private var suppressedFailures = 0
    /// When recent logins failed, oldest first, for the login limit.
    private var failureTimes: [ContinuousClock.Instant] = []
    private var refusingLogins = false

    /// Client ids are unique across every relay of this swirc process.
    private static var nextClientID = 1

    public init(settings: RelaySettings, host: any RelayHost, group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.settings = settings
        self.host = host
        self.group = group
        self.origins = NIOLockedValueBox(settings.allowedOrigins)
        self.gate = ConnectionGate(limit: settings.maxConnections)
    }

    public var name: String { settings.name }

    /// Where the relay listens, such as `unix:/home/me/.local/state/swirc/local.sock` or
    /// `wss://192.168.1.10:9440`.
    public var listeners: [String] { listenerChannels.map(\.label) }

    public var clients: [RelayClientInfo] {
        sessions.filter { $0.state != .closed }.map { session in
            RelayClientInfo(id: session.id, relay: name, name: session.clientName, version: session.clientVersion,
                            token: session.tokenName, scope: session.scope, peer: session.peer,
                            since: session.connectedAt, live: session.isLive)
        }
    }

    /// Front-ends that have logged in.
    public var authenticatedCount: Int { sessions.count { $0.isAuthenticated } }

    /// Connections open now, logged in or not.
    var openConnections: Int { gate.open }

    // MARK: Starting and stopping

    /// Opens the relay's listeners. If any cannot open, none stay open. A relay that was
    /// stopped, even before or while starting, does not start.
    public func start() async throws(RelayError) {
        guard !running, !starting else { return }
        guard !stopped else { throw RelayError("relay \(name) was stopped before it started") }
        starting = true
        defer { starting = false }
        guard settings.socketPath != nil || !settings.listen.isEmpty else {
            throw RelayError("relay \(name) has nothing to listen on: set socket or listen")
        }
        var tlsContext: NIOSSLContext?
        if let files = settings.tls, !settings.listen.isEmpty {
            tlsContext = try Self.makeTLSContext(files, relay: name)
        }
        if let address = settings.listen.first(where: { !$0.isLoopback }), tlsContext == nil {
            throw RelayError("relay \(name): \(address) is not a loopback address, so it needs tls_certificate and tls_key")
        }
        var opened: [(label: String, channel: any Channel)] = []
        do throws(RelayError) {
            if let path = settings.socketPath {
                opened.append((label: "unix:" + path, channel: try await openSocket(at: path)))
                if stopped { throw RelayError("relay \(name) was stopped while starting") }
            }
            for address in settings.listen {
                let channel = try await openTCP(address, tls: tlsContext)
                opened.append((label: (tlsContext == nil ? "ws://" : "wss://") + address.description, channel: channel))
                if stopped { throw RelayError("relay \(name) was stopped while starting") }
            }
        } catch {
            // Closing a Unix listener also removes its socket file.
            for listener in opened { try? await listener.channel.close() }
            throw error
        }
        listenerChannels = opened
        running = true
    }

    private func openSocket(at path: String) async throws(RelayError) -> any Channel {
        try await Self.prepareSocket(at: path, group: group)
        let channel: any Channel
        do {
            channel = try await makeBootstrap(tls: nil).bind(unixDomainSocketPath: path).get()
        } catch {
            throw RelayError("relay \(name): cannot listen on \(path): \(error)")
        }
        // Only the user may connect. The directory is already private; this covers a socket
        // directory someone chose to share.
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            try? await channel.close()
            throw RelayError("relay \(name): cannot make \(path) private: \(error.localizedDescription)")
        }
        return channel
    }

    private func openTCP(_ address: RelayAddress, tls: NIOSSLContext?) async throws(RelayError) -> any Channel {
        do {
            return try await makeBootstrap(tls: tls)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .bind(host: address.host, port: address.port).get()
        } catch {
            throw RelayError("relay \(name): cannot listen on \(address): \(error)")
        }
    }

    /// The TLS context for the relay's TCP listeners, from PEM files.
    static func makeTLSContext(_ files: RelaySettings.TLSFiles, relay: String) throws(RelayError) -> NIOSSLContext {
        let chain: [NIOSSLCertificate]
        do {
            chain = try NIOSSLCertificate.fromPEMFile(files.certificate)
        } catch {
            throw RelayError("relay \(relay): cannot read the certificate \(files.certificate): \(error)")
        }
        guard !chain.isEmpty else { throw RelayError("relay \(relay): no certificate in \(files.certificate)") }
        let key: NIOSSLPrivateKey
        do {
            key = try NIOSSLPrivateKey(file: files.key, format: .pem)
        } catch {
            throw RelayError("relay \(relay): cannot read the key \(files.key): \(error)")
        }
        var configuration = TLSConfiguration.makeServerConfiguration(certificateChain: chain.map { .certificate($0) },
                                                                    privateKey: .privateKey(key))
        configuration.minimumTLSVersion = .tlsv12
        do {
            return try NIOSSLContext(configuration: configuration)
        } catch {
            throw RelayError("relay \(relay): the certificate and key do not work together: \(error)")
        }
    }

    /// Tells every front-end why the relay is going away, closes them and the listeners, and
    /// removes the socket file.
    public func stop(reason: String) async {
        stopped = true
        // A start in progress sees `stopped` and closes what it opened; wait for that, so the
        // socket and ports are free when this returns.
        while starting { try? await Task.sleep(for: .milliseconds(10)) }
        guard running else { return }
        running = false
        let goodbye = ByteBuffer(string: Wire.shutdown(reason: reason))
        for session in sessions where session.isAuthenticated {
            session.connection.send(goodbye)
        }
        for session in sessions { session.close(.goingAway, reason: reason) }
        unsubscribe()
        for listener in listenerChannels { try? await listener.channel.close() }
        listenerChannels = []
        if let path = settings.socketPath { Self.removeSocket(at: path) }
        // Give the close frames a moment to go out.
        let deadline = ContinuousClock.now + .seconds(1)
        while !sessions.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Takes new tokens, limits and origins without closing the listeners. Front-ends whose
    /// token was removed or changed are disconnected, and so are those whose token's scope
    /// changed, so that they log in again with what they may now do. Listener changes need
    /// `stop` and a new relay instead.
    public func update(_ new: RelaySettings) {
        let old = settings
        settings = new
        origins.withLockedValue { $0 = new.allowedOrigins }
        gate.setLimit(new.maxConnections)
        for session in sessions where session.isAuthenticated {
            guard let tokenName = session.tokenName,
                  let before = old.tokens.first(where: { $0.name == tokenName }) else { continue }
            guard let after = new.tokens.first(where: { $0.name == tokenName }), after.value == before.value else {
                session.close(.wrongToken, reason: "token \(tokenName) was removed or changed")
                continue
            }
            if after.scope != session.scope {
                session.close(.forbidden, reason: "token \(tokenName) now has scope \(after.scope.rawValue)")
            }
        }
    }

    /// Disconnects one front-end; returns false if this relay has no client with that id.
    @discardableResult
    public func kick(_ id: Int) -> Bool {
        guard let session = sessions.first(where: { $0.id == id && $0.state != .closed }) else { return false }
        session.close(.normal, reason: "disconnected by the user")
        return true
    }

    // MARK: Listener

    private func makeBootstrap(tls: NIOSSLContext?) -> ServerBootstrap {
        let limits = ConnectionLimits(
            maxMessageSize: settings.maxMessageSize,
            outboundLimit: settings.outboundLimit,
            outboundGrace: TimeAmount(settings.outboundGrace),
            pingInterval: TimeAmount(settings.pingInterval),
            closeTimeout: TimeAmount(settings.closeTimeout),
            maxInFlight: 16
        )
        let upgradeTimeout = TimeAmount(settings.authTimeout)
        let maxFrameSize = settings.maxMessageSize
        let owner = WeakServer(self)
        let origins = self.origins
        let gate = self.gate
        return ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 32)
            .childChannelInitializer { channel in
                guard gate.admit() else {
                    Task { @MainActor in owner.server?.connectionRefused() }
                    return channel.eventLoop.makeFailedFuture(RelayError("too many connections"))
                }
                channel.closeFuture.whenComplete { _ in gate.release() }
                let upgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: maxFrameSize,
                    automaticErrorHandling: true,
                    shouldUpgrade: { channel, head in
                        let allowed = origins.withLockedValue { $0 }
                        return channel.eventLoop.makeSucceededFuture(RelayServer.upgradeHeaders(for: head, allowedOrigins: allowed))
                    },
                    upgradePipelineHandler: { channel, _ in
                        channel.eventLoop.makeCompletedFuture {
                            let (stream, continuation) = AsyncStream.makeStream(of: RelayInbound.self)
                            let handler = RelayFrameHandler(limits: limits, continuation: continuation)
                            try channel.pipeline.syncOperations.addHandler(handler)
                            let connection = RelayConnection(channel: channel, inbound: stream,
                                                             handler: NIOLoopBound(handler, eventLoop: channel.eventLoop))
                            Task { @MainActor in
                                if let server = owner.server { server.accept(connection) } else { connection.close(.goingAway) }
                            }
                        }
                    }
                )
                return channel.eventLoop.makeCompletedFuture {
                    if let tls {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls))
                    }
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withServerUpgrade: (upgraders: [upgrader], completionHandler: { context in
                            // The upgrade succeeded: plain HTTP answers are no longer wanted.
                            context.pipeline.syncOperations.removeHandler(name: RelayHTTPRejectHandler.name, promise: nil)
                        })
                    )
                    try channel.pipeline.syncOperations.addHandler(
                        RelayHTTPRejectHandler(timeout: upgradeTimeout, origins: origins),
                        name: RelayHTTPRejectHandler.name
                    )
                }
            }
    }

    /// The headers that accept an upgrade, or nil to refuse it.
    nonisolated static func upgradeHeaders(for head: HTTPRequestHead, allowedOrigins: [String]) -> HTTPHeaders? {
        guard refusal(for: head, allowedOrigins: allowedOrigins) == nil else { return nil }
        return HTTPHeaders([("Sec-WebSocket-Protocol", subprotocol)])
    }

    /// Why an upgrade request is refused, as an HTTP status and text, or nil to accept it.
    nonisolated static func refusal(for head: HTTPRequestHead, allowedOrigins: [String]) -> (status: HTTPResponseStatus, text: String)? {
        let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
        guard path == Self.path else { return (.notFound, "swirc relay: not found") }
        // A web page the user happens to visit must not reach the relay; a program that is not
        // a browser sends no Origin.
        if let origin = head.headers["origin"].first {
            guard allowedOrigins.contains(RelaySettings.normalizedOrigin(origin)) else {
                return (.forbidden, "swirc relay: origin \(origin) is not in allowed_origins")
            }
        }
        let offered = head.headers[canonicalForm: "sec-websocket-protocol"].map { $0.trimmingCharacters(in: .whitespaces) }
        guard offered.contains(subprotocol) else {
            return (.badRequest, "swirc relay: connect with a WebSocket using the subprotocol \(subprotocol)")
        }
        return nil
    }

    /// Checks the socket path, creates its directory and removes a stale socket left by a
    /// swirc that did not exit cleanly. A socket some other process still listens on is an error.
    static func prepareSocket(at path: String, group: any EventLoopGroup) async throws(RelayError) {
        #if canImport(Darwin)
        let maxLength = 103
        #else
        let maxLength = 107
        #endif
        guard path.utf8.count <= maxLength else {
            throw RelayError("relay socket path is \(path.utf8.count) bytes, more than the \(maxLength) this system allows: \(path)")
        }
        let manager = FileManager.default
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try manager.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        } catch {
            throw RelayError("cannot create \(directory): \(error.localizedDescription)")
        }
        guard let attributes = try? manager.attributesOfItem(atPath: path) else { return }
        guard attributes[.type] as? FileAttributeType == .typeSocket else {
            throw RelayError("\(path) exists and is not a socket")
        }
        if let channel = try? await ClientBootstrap(group: group).connect(unixDomainSocketPath: path).get() {
            try? await channel.close()
            throw RelayError("another program is listening on \(path) (is swirc already running?)")
        }
        removeSocket(at: path)
    }

    static func removeSocket(at path: String) {
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeSocket else { return }
        try? manager.removeItem(atPath: path)
    }

    /// Notes, at most once a minute, that new connections were closed at the door.
    private func connectionRefused() {
        refusedSinceGateNote += 1
        let now = Date()
        if let last = lastGateNote, now.timeIntervalSince(last) < 60 { return }
        let count = refusedSinceGateNote == 1 ? "a connection" : "\(refusedSinceGateNote) connections"
        host?.relayNote("relay \(name): refused \(count): \(settings.maxConnections) are open already, most of them not logged in", error: true)
        lastGateNote = now
        refusedSinceGateNote = 0
    }

    // MARK: Sessions

    private func accept(_ connection: RelayConnection) {
        guard running, host != nil else { return connection.close(.goingAway) }
        // Connections that have not logged in yet are capped too, so idle sockets cannot pile up.
        guard sessions.count(where: { $0.state == .awaitingAuth }) < max(4, settings.maxClients) else {
            return connection.close(.tooManyClients, reason: "too many clients")
        }
        let session = RelaySession(id: Self.nextClientID, connection: connection, server: self,
                                   peer: Self.describePeer(connection.channel.remoteAddress), now: Date())
        Self.nextClientID += 1
        sessions.append(session)
        Task { @MainActor in await session.run() }
    }

    nonisolated static func describePeer(_ address: SocketAddress?) -> String {
        switch address {
        case .unixDomainSocket?, nil: return "local socket"
        case .v4(let v4)?: return "\(v4.host):\(address?.port ?? 0)"
        case .v6(let v6)?: return "[\(v6.host)]:\(address?.port ?? 0)"
        }
    }

    func sessionAuthenticated(_ session: RelaySession) {
        let client = [session.clientName, session.clientVersion].compactMap { $0 }.joined(separator: " ")
        host?.relayNote("relay \(name): client \(session.id)\(client.isEmpty ? "" : " (\(client))") logged in with token \(session.tokenName ?? "?")", error: false)
        host?.relayClientsChanged()
    }

    /// A logged-in session is closing.
    func sessionLeft(_ session: RelaySession) {
        if !sessions.contains(where: \.isLive) { unsubscribe() }
        host?.relayClientsChanged()
    }

    /// A session's connection is gone.
    func sessionEnded(_ session: RelaySession) {
        sessions.removeAll { $0 === session }
        if !sessions.contains(where: \.isLive) { unsubscribe() }
        host?.relayClientsChanged()
    }

    /// True while too many logins failed recently: then every login is refused, right token
    /// or not, until the oldest failure is `loginFailureWindow` old. Front-ends retry with
    /// backoff, so a real one gets back in soon after.
    func loginsSuspended() -> Bool {
        let cutoff = ContinuousClock.now - settings.loginFailureWindow
        failureTimes.removeAll { $0 < cutoff }
        if failureTimes.count < settings.loginFailureLimit { refusingLogins = false }
        return failureTimes.count >= settings.loginFailureLimit
    }

    func loginFailed(_ session: RelaySession, reason: String) {
        // A tunnel makes every remote client look local, so failures are counted per relay.
        failureTimes.append(.now)
        if loginsSuspended(), !refusingLogins {
            refusingLogins = true
            host?.relayNote("relay \(name): \(failureTimes.count) failed logins within \(settings.loginFailureWindow.components.seconds) seconds; refusing logins for a while", error: true)
        }
        let now = Date()
        if let last = lastFailureNote, now.timeIntervalSince(last) < 10 {
            suppressedFailures += 1
            return
        }
        let more = suppressedFailures > 0 ? " (and \(suppressedFailures) more since the last note)" : ""
        host?.relayNote("relay \(name): login failed from \(session.peer): \(reason)\(more)", error: true)
        lastFailureNote = now
        suppressedFailures = 0
    }

    func loginRefused(_ session: RelaySession) {
        host?.relayNote("relay \(name): refused client \(session.id) from \(session.peer): already \(settings.maxClients) clients (max_clients)", error: true)
    }

    // MARK: Events

    func subscribeIfNeeded() {
        guard subscription == nil, let host else { return }
        subscription = host.relaySubscribe { [weak self] event in self?.broadcast(event) }
    }

    private func unsubscribe() {
        guard let subscription else { return }
        host?.relayUnsubscribe(subscription)
        self.subscription = nil
    }

    /// Sends an event to every live front-end, encoding it once for each way of showing text.
    func broadcast(_ event: Relay.Event) {
        var encoded: [TextForms: ByteBuffer?] = [:]
        for session in sessions where session.isLive && session.mayReceive(event) {
            let buffer: ByteBuffer?
            if let cached = encoded[session.forms] {
                buffer = cached
            } else {
                buffer = Wire.event(event, forms: session.forms).map { ByteBuffer(string: $0) }
                encoded[session.forms] = buffer
            }
            if let buffer { session.send(buffer) }
        }
    }
}

/// Lets listener callbacks reach their relay without keeping it alive.
@MainActor
private final class WeakServer {
    weak var server: RelayServer?
    init(_ server: RelayServer) { self.server = server }
}

/// Counts a relay's open connections, from accept to close, on the event loops.
final class ConnectionGate: Sendable {
    private struct State {
        var open = 0
        var limit: Int
    }

    private let state: NIOLockedValueBox<State>

    init(limit: Int) {
        state = NIOLockedValueBox(State(limit: limit))
    }

    func setLimit(_ limit: Int) {
        state.withLockedValue { $0.limit = limit }
    }

    /// Takes a place for a new connection; false when the relay is full.
    func admit() -> Bool {
        state.withLockedValue { state in
            guard state.open < state.limit else { return false }
            state.open += 1
            return true
        }
    }

    func release() {
        state.withLockedValue { $0.open = max(0, $0.open - 1) }
    }

    var open: Int { state.withLockedValue { $0.open } }
}
