import Foundation

/// SASL settings for a connection.
public struct SASLConfiguration: Sendable, Equatable {
    public enum Mechanism: Sendable, Equatable {
        case plain(username: String, password: String)
        /// Authenticate with the TLS client certificate (CertFP).
        case external

        public var name: String {
            switch self {
            case .plain: return "PLAIN"
            case .external: return "EXTERNAL"
            }
        }
    }

    public var mechanism: Mechanism
    /// Disconnect rather than continue unauthenticated when SASL fails or is unavailable.
    public var required: Bool

    public init(mechanism: Mechanism, required: Bool = true) {
        self.mechanism = mechanism
        self.required = required
    }
}

/// Identity and authentication used to register a connection.
public struct SessionConfiguration: Sendable, Equatable {
    public var nick: String
    public var alternateNicks: [String]
    public var user: String
    public var realname: String
    /// Server password sent with PASS.
    public var password: String?
    public var sasl: SASLConfiguration?
    /// Capabilities requested when the server offers them (`sasl` is added when SASL is configured).
    public var wantedCapabilities: [String]

    public static let defaultCapabilities = [
        "server-time", "multi-prefix", "userhost-in-names", "away-notify", "account-notify",
        "extended-join", "chghost", "setname", "invite-notify", "cap-notify", "message-tags",
        "account-tag", "extended-monitor",
    ]

    public init(
        nick: String,
        alternateNicks: [String] = [],
        user: String,
        realname: String,
        password: String? = nil,
        sasl: SASLConfiguration? = nil,
        wantedCapabilities: [String] = SessionConfiguration.defaultCapabilities
    ) {
        self.nick = nick
        self.alternateNicks = alternateNicks
        self.user = user
        self.realname = realname
        self.password = password
        self.sasl = sasl
        self.wantedCapabilities = wantedCapabilities
    }
}

/// Something the session reports to the client.
public enum SessionEvent: Sendable, Equatable {
    case capabilitiesChanged(enabled: Set<String>)
    case saslSucceeded(account: String?)
    /// Logging in failed, and the connection goes on without it. When SASL is required, `fatal` comes instead.
    case saslFailed(reason: String)
    /// Registration finished (001); `nick` is the nick the server assigned.
    case registered(nick: String)
    case isupportChanged(ISupport)
    /// End of MOTD (376 or 422): time for autojoin and perform commands.
    case motdFinished
    /// A PONG answer to one of our PINGs, carrying its token.
    case pong(token: String)
    /// The connection must be dropped and not retried (for example required SASL failed).
    case fatal(reason: String)
    /// Any message the session does not consume itself.
    case message(IRCMessage)
}

public enum SessionOutput: Sendable, Equatable {
    case send(IRCMessage)
    case event(SessionEvent)
}

/// The sans-I/O registration state machine: CAP negotiation, SASL, registration, nick fallback and PING.
///
/// Feed it every inbound message with `receive(_:)` and perform the returned outputs in order.
public struct IRCSession: Sendable {
    public enum Phase: Sendable, Equatable {
        case idle
        case registering
        case registered
    }

    enum SASLState: Sendable, Equatable {
        case notStarted
        case inProgress
        case succeeded
        case failed
    }

    public private(set) var configuration: SessionConfiguration
    public private(set) var phase: Phase = .idle
    public private(set) var nick: String
    public private(set) var isupport = ISupport()
    public private(set) var enabledCapabilities: Set<String> = []
    public private(set) var availableCapabilities: [String: String] = [:]
    public private(set) var account: String?

    private var capListBuffer: [String: String] = [:]
    private var negotiatingCapabilities = false
    private var pendingCapabilityRequests = 0
    private var saslState: SASLState = .notStarted
    private var nickAttempt = 0
    private var motdFinished = false

    public init(configuration: SessionConfiguration) {
        self.configuration = configuration
        self.nick = configuration.nick
    }

    /// Replaces the configuration used for the next `start()`.
    public mutating func reconfigure(_ configuration: SessionConfiguration) {
        self.configuration = configuration
    }

    /// Resets state for a new connection and returns the opening lines.
    public mutating func start() -> [SessionOutput] {
        phase = .registering
        nick = configuration.nick
        isupport = ISupport()
        enabledCapabilities = []
        availableCapabilities = [:]
        account = nil
        capListBuffer = [:]
        negotiatingCapabilities = true
        pendingCapabilityRequests = 0
        saslState = .notStarted
        nickAttempt = 0
        motdFinished = false

        var out: [SessionOutput] = [.send(IRCMessage("CAP", "LS", "302"))]
        if let password = configuration.password, !password.isEmpty {
            out.append(.send(IRCMessage("PASS", password)))
        }
        out.append(.send(IRCMessage("NICK", configuration.nick)))
        out.append(.send(IRCMessage("USER", configuration.user, "0", "*", configuration.realname)))
        return out
    }

    /// The connection closed.
    public mutating func reset() {
        phase = .idle
        negotiatingCapabilities = false
    }

    public mutating func receive(_ message: IRCMessage) -> [SessionOutput] {
        switch message.command {
        case "PING":
            return [.send(IRCMessage(command: "PONG", params: message.params))]
        case "PONG":
            return [.event(.pong(token: message.params.last ?? ""))]
        case "CAP":
            return handleCap(message)
        case "AUTHENTICATE":
            return handleAuthenticate(message)
        case Numeric.loggedIn:
            account = message.param(2)
            return [.event(.message(message))]
        case Numeric.loggedOut:
            account = nil
            return [.event(.message(message))]
        case Numeric.saslSuccess, Numeric.saslAlready:
            saslState = .succeeded
            var out: [SessionOutput] = [.event(.saslSucceeded(account: account)), .event(.message(message))]
            out += endCapabilityNegotiation()
            return out
        case Numeric.saslFail, Numeric.saslTooLong, Numeric.saslAborted, Numeric.nickLocked:
            guard saslState == .inProgress else { return [.event(.message(message))] }
            saslState = .failed
            // Many servers' own text already starts with these words.
            let text = message.params.last ?? ""
            let reason = text.lowercased().hasPrefix("sasl authentication") ? text : "SASL authentication failed: \(text)"
            var out: [SessionOutput] = [.event(.message(message))]
            if configuration.sasl?.required == true {
                out.append(.send(IRCMessage("AUTHENTICATE", "*")))
                out.append(.event(.fatal(reason: reason)))
            } else {
                out.append(.event(.saslFailed(reason: reason)))
                out += endCapabilityNegotiation()
            }
            return out
        case Numeric.welcome:
            phase = .registered
            negotiatingCapabilities = false
            if let assigned = message.param(0) { nick = assigned }
            var out: [SessionOutput] = []
            if let sasl = configuration.sasl, sasl.required, saslState != .succeeded {
                out.append(.event(.fatal(reason: "The server finished registration without SASL authentication")))
            }
            out.append(.event(.registered(nick: nick)))
            out.append(.event(.message(message)))
            return out
        case Numeric.isupport:
            if message.params.count > 2 {
                isupport.apply(Array(message.params[1..<(message.params.count - 1)]))
            }
            return [.event(.isupportChanged(isupport)), .event(.message(message))]
        case Numeric.endOfMotd, Numeric.noMotd:
            var out: [SessionOutput] = [.event(.message(message))]
            if !motdFinished {
                motdFinished = true
                out.append(.event(.motdFinished))
            }
            return out
        case Numeric.nicknameInUse, Numeric.erroneousNickname, Numeric.unavailResource, Numeric.nickCollision:
            guard phase == .registering else { return [.event(.message(message))] }
            let next = nextNick()
            nick = next
            return [.event(.message(message)), .send(IRCMessage("NICK", next))]
        case "NICK":
            if let source = message.source, isupport.casemapping.equal(source.nick, nick), let newNick = message.param(0) {
                nick = newNick
            }
            return [.event(.message(message))]
        default:
            return [.event(.message(message))]
        }
    }

    // MARK: CAP

    mutating func handleCap(_ message: IRCMessage) -> [SessionOutput] {
        guard message.params.count >= 2 else { return [] }
        let subcommand = message.params[1].uppercased()
        switch subcommand {
        case "LS":
            let more = message.params.count >= 4 && message.params[2] == "*"
            let list = more ? message.params[3] : (message.param(2) ?? "")
            for (key, value) in Self.parseCapabilities(list) { capListBuffer[key] = value }
            if more { return [] }
            availableCapabilities.merge(capListBuffer) { _, new in new }
            capListBuffer = [:]
            guard negotiatingCapabilities, phase == .registering else { return [] }
            return requestCapabilities(Array(availableCapabilities.keys))
        case "ACK":
            for name in (message.params.last ?? "").split(separator: " ") {
                if name.hasPrefix("-") {
                    enabledCapabilities.remove(String(name.dropFirst()))
                } else {
                    enabledCapabilities.insert(String(name))
                }
            }
            pendingCapabilityRequests = max(0, pendingCapabilityRequests - 1)
            var out: [SessionOutput] = [.event(.capabilitiesChanged(enabled: enabledCapabilities))]
            if pendingCapabilityRequests == 0, negotiatingCapabilities {
                out += startSASLOrEnd()
            }
            return out
        case "NAK":
            pendingCapabilityRequests = max(0, pendingCapabilityRequests - 1)
            if pendingCapabilityRequests == 0, negotiatingCapabilities {
                return startSASLOrEnd()
            }
            return []
        case "NEW":
            let added = Self.parseCapabilities(message.params.last ?? "")
            availableCapabilities.merge(added) { _, new in new }
            let wanted = configuration.wantedCapabilities.filter { added[$0] != nil && !enabledCapabilities.contains($0) }
            return requestLines(wanted).map { .send($0) }
        case "DEL":
            for name in (message.params.last ?? "").split(separator: " ") {
                availableCapabilities.removeValue(forKey: String(name))
                enabledCapabilities.remove(String(name))
            }
            return [.event(.capabilitiesChanged(enabled: enabledCapabilities))]
        default:
            return []
        }
    }

    static func parseCapabilities(_ list: String) -> [String: String] {
        var result: [String: String] = [:]
        for token in list.split(separator: " ") {
            if let eq = token.firstIndex(of: "=") {
                result[String(token[..<eq])] = String(token[token.index(after: eq)...])
            } else {
                result[String(token)] = ""
            }
        }
        return result
    }

    mutating func requestCapabilities(_ available: [String]) -> [SessionOutput] {
        let offered = Set(available)
        var wanted = configuration.wantedCapabilities.filter { offered.contains($0) }
        if let sasl = configuration.sasl {
            if let mechanisms = availableCapabilities["sasl"] {
                let supported = mechanisms.isEmpty
                    || mechanisms.uppercased().split(separator: ",").contains(Substring(sasl.mechanism.name))
                if supported {
                    wanted.append("sasl")
                } else if sasl.required {
                    return [.event(.fatal(reason: "The server does not offer SASL \(sasl.mechanism.name) (offers \(mechanisms))"))]
                }
            } else if sasl.required {
                return [.event(.fatal(reason: "The server does not support SASL"))]
            }
        }
        let lines = requestLines(wanted)
        if lines.isEmpty { return endCapabilityNegotiation() }
        pendingCapabilityRequests = lines.count
        return lines.map { .send($0) }
    }

    /// `CAP REQ` lines, each kept well under the 512-byte limit.
    func requestLines(_ capabilities: [String]) -> [IRCMessage] {
        var lines: [IRCMessage] = []
        var current: [String] = []
        var length = 0
        for cap in capabilities {
            if length + cap.utf8.count + 1 > 400, !current.isEmpty {
                lines.append(IRCMessage("CAP", "REQ", current.joined(separator: " ")))
                current = []
                length = 0
            }
            current.append(cap)
            length += cap.utf8.count + 1
        }
        if !current.isEmpty { lines.append(IRCMessage("CAP", "REQ", current.joined(separator: " "))) }
        return lines
    }

    mutating func startSASLOrEnd() -> [SessionOutput] {
        if let sasl = configuration.sasl, saslState == .notStarted {
            if enabledCapabilities.contains("sasl") {
                saslState = .inProgress
                return [.send(IRCMessage("AUTHENTICATE", sasl.mechanism.name))]
            }
            if sasl.required {
                return [.event(.fatal(reason: "The server refused the sasl capability"))]
            }
        }
        return endCapabilityNegotiation()
    }

    mutating func endCapabilityNegotiation() -> [SessionOutput] {
        guard negotiatingCapabilities else { return [] }
        negotiatingCapabilities = false
        return [.send(IRCMessage("CAP", "END"))]
    }

    // MARK: SASL

    mutating func handleAuthenticate(_ message: IRCMessage) -> [SessionOutput] {
        guard saslState == .inProgress, let sasl = configuration.sasl, message.param(0) == "+" else { return [] }
        switch sasl.mechanism {
        case .external:
            return [.send(IRCMessage("AUTHENTICATE", "+"))]
        case .plain(let username, let password):
            let payload = Data("\(username)\u{0}\(username)\u{0}\(password)".utf8).base64EncodedString()
            return Self.authenticateChunks(payload).map { .send(IRCMessage("AUTHENTICATE", $0)) }
        }
    }

    /// Splits a base64 payload into 400-byte AUTHENTICATE chunks, ending with `+` when needed.
    public static func authenticateChunks(_ payload: String) -> [String] {
        if payload.isEmpty { return ["+"] }
        var chunks: [String] = []
        var rest = Substring(payload)
        while !rest.isEmpty {
            chunks.append(String(rest.prefix(400)))
            rest = rest.dropFirst(400)
        }
        if chunks.last?.count == 400 { chunks.append("+") }
        return chunks
    }

    // MARK: Nick fallback

    mutating func nextNick() -> String {
        nickAttempt += 1
        let alternates = configuration.alternateNicks
        var candidate: String
        if nickAttempt <= alternates.count {
            candidate = alternates[nickAttempt - 1]
        } else {
            let n = nickAttempt - alternates.count
            if n <= 3 {
                candidate = configuration.nick + String(repeating: "_", count: n)
            } else {
                candidate = String(configuration.nick.prefix(5)) + String(Int.random(in: 1000...9999))
            }
        }
        if let limit = isupport.nickLength, limit > 0, candidate.count > limit {
            candidate = String(candidate.prefix(limit))
        }
        return candidate
    }
}
