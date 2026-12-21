import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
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
    static let features = ["history"]

    public let settings: RelaySettings
    weak var host: (any RelayHost)?
    private let group: any EventLoopGroup
    private var listener: (any Channel)?
    private(set) var sessions: [RelaySession] = []
    private var subscription: Int?
    private var running = false

    private var lastFailureNote: Date?
    private var suppressedFailures = 0

    /// Client ids are unique across every relay of this swirc process.
    private static var nextClientID = 1

    public init(settings: RelaySettings, host: any RelayHost, group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton) {
        self.settings = settings
        self.host = host
        self.group = group
    }

    public var name: String { settings.name }

    /// Where the relay listens, such as `unix:/home/me/.local/state/swirc/local.sock`.
    public var listeners: [String] {
        guard listener != nil, let path = settings.socketPath else { return [] }
        return ["unix:" + path]
    }

    public var clients: [RelayClientInfo] {
        sessions.filter { $0.state != .closed }.map { session in
            RelayClientInfo(id: session.id, relay: name, name: session.clientName, version: session.clientVersion,
                            token: session.tokenName, peer: session.peer, since: session.connectedAt, live: session.isLive)
        }
    }

    /// Front-ends that have logged in.
    public var authenticatedCount: Int { sessions.count { $0.isAuthenticated } }

    // MARK: Starting and stopping

    /// Opens the relay's listener.
    public func start() async throws(RelayError) {
        guard !running else { return }
        guard let path = settings.socketPath else { throw RelayError("relay \(name) has no socket to listen on") }
        try await Self.prepareSocket(at: path, group: group)
        let channel: any Channel
        do {
            channel = try await makeBootstrap().bind(unixDomainSocketPath: path).get()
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
        listener = channel
        running = true
    }

    /// Tells every front-end that swirc is going away, closes them and the listener, and
    /// removes the socket file.
    public func stop(reason: String) async {
        guard running else { return }
        running = false
        let goodbye = ByteBuffer(string: Wire.shutdown(reason: reason))
        for session in sessions where session.isAuthenticated {
            session.connection.send(goodbye)
        }
        for session in sessions { session.close(.goingAway, reason: "swirc is quitting") }
        unsubscribe()
        if let listener {
            try? await listener.close()
            self.listener = nil
        }
        if let path = settings.socketPath { Self.removeSocket(at: path) }
        // Give the close frames a moment to go out.
        let deadline = ContinuousClock.now + .seconds(1)
        while !sessions.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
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

    private func makeBootstrap() -> ServerBootstrap {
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
        return ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 32)
            .childChannelInitializer { channel in
                let upgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: maxFrameSize,
                    automaticErrorHandling: true,
                    shouldUpgrade: { channel, head in
                        channel.eventLoop.makeSucceededFuture(RelayServer.upgradeHeaders(for: head))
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
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withServerUpgrade: (upgraders: [upgrader], completionHandler: { context in
                            // The upgrade succeeded: plain HTTP answers are no longer wanted.
                            context.pipeline.syncOperations.removeHandler(name: RelayHTTPRejectHandler.name, promise: nil)
                        })
                    )
                    try channel.pipeline.syncOperations.addHandler(RelayHTTPRejectHandler(timeout: upgradeTimeout),
                                                                   name: RelayHTTPRejectHandler.name)
                }
            }
    }

    /// The headers that accept an upgrade, or nil to refuse it.
    nonisolated static func upgradeHeaders(for head: HTTPRequestHead) -> HTTPHeaders? {
        let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
        guard path == Self.path else { return nil }
        let offered = head.headers[canonicalForm: "sec-websocket-protocol"].map { $0.trimmingCharacters(in: .whitespaces) }
        guard offered.contains(subprotocol) else { return nil }
        return HTTPHeaders([("Sec-WebSocket-Protocol", subprotocol)])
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

    func loginFailed(_ session: RelaySession, reason: String) {
        // A tunnel makes every remote client look local, so failures are counted per relay.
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
        for session in sessions where session.isLive {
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
