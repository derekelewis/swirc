import Foundation

/// The objects a relay front-end sees: servers, buffers, lines, members and window
/// definitions. They mirror swirc's own model, minus what only matters for drawing a terminal.
/// See docs/relay-protocol.md for the wire format.
public enum Relay {}

extension Relay {
    /// How much attention something asks for, in increasing order.
    public enum Level: String, Codable, Sendable, Comparable, CaseIterable {
        case none
        /// Joins, parts, mode changes.
        case events
        /// Ordinary messages.
        case messages
        /// Mentions, highlight words, private messages and notify alerts.
        case highlight

        private var rank: Int {
            switch self {
            case .none: return 0
            case .events: return 1
            case .messages: return 2
            case .highlight: return 3
            }
        }

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rank < rhs.rank }
    }

    /// The ISUPPORT values a front-end needs to sort nick lists and recognize channel names.
    public struct ISupport: Codable, Equatable, Sendable {
        public var casemapping: String
        /// Membership modes and their symbols, highest rank first: `[["o", "@"], ["v", "+"]]`.
        public var prefix: [[String]]
        public var chantypes: String

        public init(casemapping: String, prefix: [[String]], chantypes: String) {
            self.casemapping = casemapping
            self.prefix = prefix
            self.chantypes = chantypes
        }
    }

    public enum ServerStatus: String, Codable, Sendable {
        case disconnected, connecting, registering, connected
        /// Waiting to reconnect; the server's `reconnectAt` says when.
        case waiting
    }

    public struct Server: Codable, Equatable, Sendable {
        /// The config name, such as `libera`. Stable across restarts.
        public var name: String
        /// The ISUPPORT NETWORK name, when the server sent one.
        public var network: String?
        public var status: ServerStatus
        public var nick: String
        public var away: Bool
        public var account: String?
        public var secure: Bool
        public var lagMs: Int?
        public var userModes: String
        public var reconnectAt: Date?
        public var isupport: ISupport

        public init(name: String, network: String?, status: ServerStatus, nick: String, away: Bool, account: String?,
                    secure: Bool, lagMs: Int?, userModes: String, reconnectAt: Date?, isupport: ISupport) {
            self.name = name
            self.network = network
            self.status = status
            self.nick = nick
            self.away = away
            self.account = account
            self.secure = secure
            self.lagMs = lagMs
            self.userModes = userModes
            self.reconnectAt = reconnectAt
            self.isupport = isupport
        }
    }

    public enum BufferKind: String, Codable, Sendable {
        case status, server, channel, query, list
    }

    /// The newest line the user has seen in a buffer. It only moves forward.
    public struct ReadMarker: Codable, Equatable, Sendable {
        /// A line id: every line of the buffer with a higher id is unread. It can name a line of
        /// another buffer, since ids rise across all buffers.
        public var line: Int
        /// When the newest read line of this buffer was sent; nil before any was read.
        public var time: Date?

        public init(line: Int, time: Date?) {
            self.line = line
            self.time = time
        }
    }

    /// Unread lines after the read marker, by level. Own lines never count.
    public struct Unread: Codable, Equatable, Sendable {
        public var events: Int
        public var messages: Int
        public var highlights: Int

        public init(events: Int = 0, messages: Int = 0, highlights: Int = 0) {
            self.events = events
            self.messages = messages
            self.highlights = highlights
        }

        /// Counts one more line of `level`.
        public mutating func add(_ level: Level) {
            switch level {
            case .none: break
            case .events: events += 1
            case .messages: messages += 1
            case .highlight: highlights += 1
            }
        }

        /// The highest level with an unread line.
        public var level: Level {
            if highlights > 0 { return .highlight }
            if messages > 0 { return .messages }
            if events > 0 { return .events }
            return .none
        }
    }

    public struct Buffer: Codable, Equatable, Sendable {
        /// Given when the buffer is created; a query keeps it when the nick changes. One run.
        public var bid: Int
        /// The case-folded identity, such as `channel:libera/#swift`. Stable across restarts.
        public var key: String
        public var kind: BufferKind
        public var server: String?
        public var name: String
        // Channels only.
        public var topic: String?
        public var topicBy: String?
        public var topicTime: Date?
        public var modes: String?
        public var joined: Bool?
        public var read: ReadMarker
        public var unread: Unread
        /// The id of the buffer's newest line, if it has any.
        public var lastLine: Int?

        public init(bid: Int, key: String, kind: BufferKind, server: String?, name: String, topic: String? = nil,
                    topicBy: String? = nil, topicTime: Date? = nil, modes: String? = nil, joined: Bool? = nil,
                    read: ReadMarker, unread: Unread = Unread(), lastLine: Int? = nil) {
            self.bid = bid
            self.key = key
            self.kind = kind
            self.server = server
            self.name = name
            self.topic = topic
            self.topicBy = topicBy
            self.topicTime = topicTime
            self.modes = modes
            self.joined = joined
            self.read = read
            self.unread = unread
            self.lastLine = lastLine
        }

        /// The same buffer without the fields that change with every line and read marker move,
        /// to tell whether anything else changed.
        public var withoutCounts: Buffer {
            var copy = self
            copy.read = ReadMarker(line: 0, time: nil)
            copy.unread = Unread()
            copy.lastLine = nil
            return copy
        }
    }

    public enum LineKind: String, Codable, Sendable {
        case message, action, notice, join, part, quit, nick, kick, mode, topic, info, error, notify
        /// A copy of a highlight, shown in the status buffer.
        case highlightCopy = "highlight-copy"
    }

    public struct Line: Codable, Equatable, Sendable {
        /// swirc's global line sequence, rising across all buffers in arrival order. One run.
        /// Nil for a line a history request read from the log files (`"source":"log"`).
        public var id: Int?
        public var bid: Int
        public var time: Date
        public var kind: LineKind
        public var nick: String?
        /// The sender's channel membership symbol, if any.
        public var prefix: String?
        /// The text with IRC formatting codes. It comes from strangers: show it as text only.
        public var text: String
        public var highlight: Bool
        public var own: Bool
        /// The attention the line asks for; own lines are always `none`.
        public var level: Level
        /// Read back from the logs when the buffer was made; front-ends show it dimmed.
        public var replayed: Bool

        public init(id: Int?, bid: Int, time: Date, kind: LineKind, nick: String?, prefix: String?, text: String,
                    highlight: Bool, own: Bool, level: Level, replayed: Bool = false) {
            self.id = id
            self.bid = bid
            self.time = time
            self.kind = kind
            self.nick = nick
            self.prefix = prefix
            self.text = text
            self.highlight = highlight
            self.own = own
            self.level = level
            self.replayed = replayed
        }
    }

    public struct Member: Codable, Equatable, Sendable {
        public var nick: String
        /// Membership symbols, highest rank first (`@+`).
        public var prefixes: String
        public var user: String?
        public var host: String?
        public var account: String?
        public var away: Bool

        public init(nick: String, prefixes: String, user: String?, host: String?, account: String?, away: Bool) {
            self.nick = nick
            self.prefixes = prefixes
            self.user = user
            self.host = host
            self.account = account
            self.away = away
        }
    }

    /// One of the TUI's windows, which a front-end can offer as a ready-made group of buffers.
    public struct WindowDef: Codable, Equatable, Sendable {
        public var wid: Int
        /// The window's position, the one Alt-number jumps to in the TUI.
        public var number: Int
        public var name: String?
        /// The status window, which shows the status and server buffers.
        public var status: Bool
        /// Buffers listed by id.
        public var buffers: [Int]
        /// Patterns such as `channel:libera/#swift*` that pick up matching buffers.
        public var patterns: [String]
        /// The buffer typed text goes to in the TUI.
        public var target: Int?

        public init(wid: Int, number: Int, name: String?, status: Bool, buffers: [Int], patterns: [String], target: Int?) {
            self.wid = wid
            self.number = number
            self.name = name
            self.status = status
            self.buffers = buffers
            self.patterns = patterns
            self.target = target
        }
    }
}
