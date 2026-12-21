import Foundation
import RelayProtocol

/// The core a relay serves: swirc's Client. Every relay shares one host, so all front-ends see
/// the same buffers and read markers. Everything here runs on the main actor, where swirc's
/// state lives, so a snapshot and the events after it can never interleave.
@MainActor
public protocol RelayHost: AnyObject {
    /// Changes every time swirc starts; buffer and line ids are only valid within one run.
    var relayRunID: String { get }
    var relaySoftwareVersion: String { get }
    /// The newest line id swirc has given out.
    var relayLastLine: Int { get }

    /// Starts sending events to `observer`; returns an id for `relayUnsubscribe`.
    func relaySubscribe(_ observer: @escaping @MainActor (Relay.Event) -> Void) -> Int
    func relayUnsubscribe(_ id: Int)
    /// The shared state, with at most `lines` lines per buffer, or only the lines after
    /// `after[bid]` for buffers the front-end already has.
    func relaySnapshot(lines: Int, after: [Int: Int]) -> Relay.Snapshot
    /// Up to `limit` lines older than `before` (or the newest), oldest first, and whether the
    /// buffer holds older ones. Nil when there is no such buffer.
    func relayHistory(bid: Int, before: Int?, limit: Int) -> (lines: [Relay.Line], more: Bool)?
    /// Runs text as if typed in a window whose target is `bid`.
    func relayInput(bid: Int, text: String, literal: Bool, client: Int) -> RelayRequestError?
    /// Moves a buffer's read marker forward to `line`.
    func relayMarkRead(bid: Int, line: Int) -> RelayRequestError?
    /// Shows a relay message in the status window.
    func relayNote(_ text: String, error: Bool)
    /// The set of attached front-ends changed (for the status bar).
    func relayClientsChanged()
}

/// A request that failed, sent back to the front-end as `{"code": …, "message": …}`.
public struct RelayRequestError: Error, Equatable, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public static func noSuchBuffer(_ bid: Int) -> RelayRequestError {
        RelayRequestError(code: "no_such_buffer", message: "No buffer \(bid)")
    }

    static func badRequest(_ message: String) -> RelayRequestError {
        RelayRequestError(code: "bad_request", message: message)
    }
}

/// One relay's settings, from a `[[relay]]` table.
public struct RelaySettings: Sendable, Equatable {
    public struct Token: Sendable, Equatable {
        public var name: String
        public var value: String
        public var scope: String

        public init(name: String, value: String, scope: String = "full") {
            self.name = name
            self.value = value
            self.scope = scope
        }
    }

    public var name: String
    /// The Unix socket path, already expanded.
    public var socketPath: String?
    public var tokens: [Token]
    public var maxClients: Int
    /// Lines per buffer sent on attach unless the front-end asks for another number.
    public var syncLines: Int
    public var authTimeout: Duration
    public var pingInterval: Duration
    /// Bytes waiting to go to one client before it is dropped with 4008.
    public var outboundLimit: Int
    /// The largest message a front-end may send.
    public var maxMessageSize: Int
    /// How long a client may stay past `outboundLimit` before it is dropped.
    public var outboundGrace: Duration = .seconds(5)
    /// How long a closing client gets to answer the close frame.
    public var closeTimeout: Duration = .seconds(2)

    public init(name: String, socketPath: String?, tokens: [Token], maxClients: Int = 8, syncLines: Int = 100,
                authTimeout: Duration = .seconds(10), pingInterval: Duration = .seconds(30),
                outboundLimit: Int = 4 << 20, maxMessageSize: Int = 64 << 10) {
        self.name = name
        self.socketPath = socketPath
        self.tokens = tokens
        self.maxClients = maxClients
        self.syncLines = syncLines
        self.authTimeout = authTimeout
        self.pingInterval = pingInterval
        self.outboundLimit = outboundLimit
        self.maxMessageSize = maxMessageSize
    }
}

/// WebSocket close codes the relay uses.
public enum RelayCloseCode: UInt16, Sendable {
    case normal = 1000
    case goingAway = 1001
    case unsupportedData = 1003
    case invalidData = 1007
    case wrongToken = 4001
    case authTimeout = 4002
    case forbidden = 4003
    case tooSlow = 4008
    case tooManyClients = 4009
    case malformed = 4400
}
