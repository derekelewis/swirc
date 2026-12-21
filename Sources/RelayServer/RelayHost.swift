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
    /// Up to `limit` lines older than `before` (or the newest), oldest first: from memory, then
    /// from the log files once memory runs out.
    func relayHistory(bid: Int, before: RelayHistoryStart?, limit: Int) -> Result<RelayHistoryPage, RelayRequestError>
    /// Runs text as if typed in a window whose target is `bid`: window `wid` if given, else the
    /// first that shows `bid`.
    func relayInput(bid: Int, wid: Int?, text: String, literal: Bool, client: Int) -> RelayRequestError?
    /// Moves a buffer's read marker forward to `line`.
    func relayMarkRead(bid: Int, line: Int) -> RelayRequestError?
    /// A channel's members, for a front-end that synced without them.
    func relayMembers(bid: Int) -> Result<[Relay.Member], RelayRequestError>
    /// Opens a query with `nick` on `server` without moving the terminal's focus; returns its bid.
    func relayOpenQuery(server: String, nick: String) -> Result<Int, RelayRequestError>
    /// Parts a channel or closes a query.
    func relayCloseBuffer(bid: Int) -> RelayRequestError?
    /// A page of a server's channel list, filtered and sorted without touching the terminal's
    /// /LIST browser.
    func relayListQuery(_ query: RelayListQuery) -> Result<RelayListPage, RelayRequestError>
    /// Tab completion for `text` with the cursor at `cursor` (UTF-16 offset), as the terminal
    /// would complete it in a window whose target is `bid`.
    func relayComplete(bid: Int, text: String, cursor: Int) -> Result<RelayCompletion, RelayRequestError>
    /// Records what front-end `client` says about the user there. A `focused` bid swirc no
    /// longer knows counts as no buffer.
    func relayPresence(client: Int, name: String?, visible: Bool, focused: Int?, lastInputAgo: Int?) -> RelayRequestError?
    /// Front-end `client` went away.
    func relayClientLeft(_ client: Int)
    /// Shows a relay message in the status window.
    func relayNote(_ text: String, error: Bool)
    /// The set of attached front-ends changed (for the status bar).
    func relayClientsChanged()
}

/// Where a `history` page ends: before a line id, or at a cursor from the previous page.
public enum RelayHistoryStart: Sendable, Equatable {
    case line(Int)
    case cursor(String)
}

/// A `history` answer. Lines read from the logs have no id, so when the next page goes on in
/// the logs, `cursor` says where; otherwise the next page starts before the oldest line's id.
public struct RelayHistoryPage: Sendable, Equatable {
    public var lines: [Relay.Line]
    public var more: Bool
    public var cursor: String?

    public init(lines: [Relay.Line], more: Bool, cursor: String? = nil) {
        self.lines = lines
        self.more = more
        self.cursor = cursor
    }
}

/// A `list.query` request.
public struct RelayListQuery: Sendable, Equatable {
    public enum Sort: String, Sendable { case users, name }
    public var server: String
    public var filter: String
    public var minUsers: Int
    public var maxUsers: Int?
    public var sort: Sort
    public var offset: Int
    public var limit: Int

    public init(server: String, filter: String = "", minUsers: Int = 0, maxUsers: Int? = nil, sort: Sort = .users,
                offset: Int = 0, limit: Int = 100) {
        self.server = server
        self.filter = filter
        self.minUsers = minUsers
        self.maxUsers = maxUsers
        self.sort = sort
        self.offset = offset
        self.limit = limit
    }
}

/// The answer to `list.query`: how many channels match, one page of them, and whether more
/// of the list is still arriving.
public struct RelayListPage: Sendable, Equatable {
    public var total: Int
    public var entries: [Relay.ListEntry]
    public var receiving: Bool

    public init(total: Int, entries: [Relay.ListEntry], receiving: Bool) {
        self.total = total
        self.entries = entries
        self.receiving = receiving
    }
}

/// The answer to `complete`: replace UTF-16 offsets `start..<end` of the text with one of
/// `candidates`, each with any space or suffix already added.
public struct RelayCompletion: Sendable, Equatable {
    public var start: Int
    public var end: Int
    public var candidates: [String]

    public init(start: Int, end: Int, candidates: [String]) {
        self.start = start
        self.end = end
        self.candidates = candidates
    }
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

    public static func badRequest(_ message: String) -> RelayRequestError {
        RelayRequestError(code: "bad_request", message: message)
    }
}

/// What a token lets a front-end do. Each scope can do everything the ones below it can.
public enum RelayScope: String, Sendable, Comparable, CaseIterable {
    /// Alerts, read markers and buffer details, with no lines: for a push agent.
    case notify
    /// Everything there is to see, and marking buffers read; no input.
    case read
    /// Everything the person at the terminal can do.
    case full

    private var rank: Int {
        switch self {
        case .notify: return 0
        case .read: return 1
        case .full: return 2
        }
    }

    public static func < (a: RelayScope, b: RelayScope) -> Bool { a.rank < b.rank }
}

/// A TCP address a relay listens on, such as `127.0.0.1:9440` or `[::1]:9440`.
public struct RelayAddress: Sendable, Hashable, CustomStringConvertible {
    /// An IP address; `localhost` is read as 127.0.0.1.
    public var host: String
    public var port: Int

    public init?(parsing text: String) {
        let host: Substring
        let port: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":") else { return nil }
            host = text[text.index(after: text.startIndex)..<close]
            port = text[text.index(close, offsetBy: 2)...]
            guard host.contains(":") else { return nil }
        } else {
            guard let colon = text.lastIndex(of: ":") else { return nil }
            host = text[..<colon]
            port = text[text.index(after: colon)...]
            guard !host.contains(":") else { return nil }
        }
        guard let number = Int(port), (1...65535).contains(number), port.allSatisfy(\.isASCII) else { return nil }
        let name = host == "localhost" ? "127.0.0.1" : String(host)
        guard Self.isIPv4(name) || Self.isIPv6(name) else { return nil }
        self.host = name
        self.port = number
    }

    /// True for 127.0.0.0/8 and ::1, where a plain listener is allowed.
    public var isLoopback: Bool {
        if Self.isIPv4(host) { return host.hasPrefix("127.") }
        return Self.ipv6Groups(host) == [0, 0, 0, 0, 0, 0, 0, 1]
    }

    /// 0.0.0.0 or ::, which listen on every address.
    public var isWildcard: Bool {
        host == "0.0.0.0" || Self.ipv6Groups(host) == [0, 0, 0, 0, 0, 0, 0, 0]
    }

    /// True if both cannot listen at once: the same address and port, or a wildcard address
    /// on the same port as any other.
    public func clashes(with other: RelayAddress) -> Bool {
        port == other.port && (self == other || isWildcard || other.isWildcard)
    }

    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy { $0.isASCII && $0.isNumber } && Int(part)! <= 255
                && (part.count == 1 || part.first != "0")
        }
    }

    static func isIPv6(_ text: String) -> Bool { ipv6Groups(text) != nil }

    /// The eight 16-bit groups of an IPv6 address, or nil if it is not one. No zone ids and no
    /// embedded IPv4.
    static func ipv6Groups(_ text: String) -> [Int]? {
        func groups(_ part: Substring) -> [Int]? {
            if part.isEmpty { return [] }
            var result: [Int] = []
            for group in part.split(separator: ":", omittingEmptySubsequences: false) {
                guard (1...4).contains(group.count), group.allSatisfy(\.isHexDigit), group.allSatisfy(\.isASCII),
                      let value = Int(group, radix: 16) else { return nil }
                result.append(value)
            }
            return result
        }
        let halves = text.components(separatedBy: "::")
        switch halves.count {
        case 1:
            guard let all = groups(Substring(text)), all.count == 8 else { return nil }
            return all
        case 2:
            guard let head = groups(Substring(halves[0])), let tail = groups(Substring(halves[1])),
                  head.count + tail.count <= 7 else { return nil }
            return head + Array(repeating: 0, count: 8 - head.count - tail.count) + tail
        default:
            return nil
        }
    }
}

/// One relay's settings, from a `[[relay]]` table.
public struct RelaySettings: Sendable, Equatable {
    public struct Token: Sendable, Equatable {
        public var name: String
        public var value: String
        public var scope: RelayScope

        public init(name: String, value: String, scope: RelayScope = .full) {
            self.name = name
            self.value = value
            self.scope = scope
        }
    }

    /// The certificate and key for TCP listeners, as PEM files.
    public struct TLSFiles: Sendable, Equatable {
        public var certificate: String
        public var key: String

        public init(certificate: String, key: String) {
            self.certificate = certificate
            self.key = key
        }
    }

    public var name: String
    /// The Unix socket path, already expanded.
    public var socketPath: String?
    /// TCP addresses.
    public var listen: [RelayAddress]
    /// Used on every TCP listener when set. A non-loopback address needs it.
    public var tls: TLSFiles?
    /// Browser origins, such as `https://irc.example.net`, allowed to connect. A connection that
    /// sends no Origin header is always allowed. Lowercase, without a trailing slash.
    public var allowedOrigins: [String]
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
    /// Failed logins in `loginFailureWindow` after which the relay refuses every login until
    /// the oldest of them is that old. A tunnel makes every remote client look the same, so
    /// the count is for the whole relay.
    public var loginFailureLimit = 10
    public var loginFailureWindow: Duration = .seconds(60)

    /// Connections the relay keeps open at once, counting ones that have not upgraded or
    /// logged in yet: room for `maxClients` front-ends, as many logging in (at least 4), and
    /// a few more. Past it new connections are closed at once, so that nobody who can reach a
    /// listener can use up swirc's file descriptors.
    public var maxConnections: Int { 2 * max(4, maxClients) + 4 }

    public init(name: String, socketPath: String?, listen: [RelayAddress] = [], tls: TLSFiles? = nil,
                allowedOrigins: [String] = [], tokens: [Token], maxClients: Int = 8, syncLines: Int = 100,
                authTimeout: Duration = .seconds(10), pingInterval: Duration = .seconds(30),
                outboundLimit: Int = 4 << 20, maxMessageSize: Int = 64 << 10) {
        self.name = name
        self.socketPath = socketPath
        self.listen = listen
        self.tls = tls
        self.allowedOrigins = allowedOrigins.map(RelaySettings.normalizedOrigin)
        self.tokens = tokens
        self.maxClients = maxClients
        self.syncLines = syncLines
        self.authTimeout = authTimeout
        self.pingInterval = pingInterval
        self.outboundLimit = outboundLimit
        self.maxMessageSize = maxMessageSize
    }

    /// An origin as browsers send it: lowercase, no trailing slash.
    public static func normalizedOrigin(_ origin: String) -> String {
        var text = origin.trimmingCharacters(in: .whitespaces).lowercased()
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// True if the listeners differ, which takes a restart of the relay.
    public func needsRestart(for other: RelaySettings) -> Bool {
        socketPath != other.socketPath || listen != other.listen || tls != other.tls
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
