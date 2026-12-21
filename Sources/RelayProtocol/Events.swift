import Foundation

extension Relay {
    /// A change to the state that front-ends share: servers, buffers, lines, members, read
    /// markers and window definitions. Applied in order to a `Snapshot`, events give the same
    /// state as a new snapshot taken afterwards.
    public enum Event: Equatable, Sendable {
        case server(Server)
        case serverRemoved(name: String)
        /// Every window definition, in window order.
        case windows([WindowDef])
        /// A buffer opened or changed. It carries the whole buffer.
        case buffer(Buffer)
        case bufferClosed(bid: Int)
        /// A read marker moved; `unread` holds the counts after it.
        case bufferRead(bid: Int, read: ReadMarker, unread: Unread)
        case line(Line)
        /// A channel's whole member list, after a large change.
        case members(bid: Int, [Member])
        case membersAdded(bid: Int, [Member])
        /// Nicks as they were last sent.
        case membersRemoved(bid: Int, nicks: [String])
        /// Members whose nick stayed the same while something else changed.
        case membersChanged(bid: Int, [Member])
        case listProgress(server: String, ListProgress)
        /// Whether the user is looking at swirc anywhere, after any change in focus.
        case presence(Presence)
        /// Something wants the user's attention, as a desktop notification would.
        case notification(Notification)
    }

    /// Where the user is looking: the terminal and every front-end that reported presence.
    public struct Presence: Equatable, Sendable {
        public struct Terminal: Equatable, Sendable {
            public var focused: Bool
            /// Seconds since the last key press or paste, if there was one.
            public var lastInputAgo: Int?

            public init(focused: Bool, lastInputAgo: Int?) {
                self.focused = focused
                self.lastInputAgo = lastInputAgo
            }
        }

        public struct FrontEnd: Equatable, Sendable {
            public var clientId: Int
            public var name: String?
            public var visible: Bool
            /// The bid of the buffer it shows.
            public var focused: Int?
            public var lastInputAgo: Int?

            public init(clientId: Int, name: String?, visible: Bool, focused: Int?, lastInputAgo: Int?) {
                self.clientId = clientId
                self.name = name
                self.visible = visible
                self.focused = focused
                self.lastInputAgo = lastInputAgo
            }
        }

        /// True while the terminal has focus or any front-end is visible.
        public var present: Bool
        public var tui: Terminal
        public var clients: [FrontEnd]

        public init(present: Bool, tui: Terminal, clients: [FrontEnd]) {
            self.present = present
            self.tui = tui
            self.clients = clients
        }

        /// The same presence without the input times, which change all the time, to tell
        /// whether anything worth an event changed.
        public var withoutTimes: Presence {
            var copy = self
            copy.tui.lastInputAgo = nil
            for index in copy.clients.indices { copy.clients[index].lastInputAgo = nil }
            return copy
        }
    }

    /// An alert: a highlight, a private message, or a notify-list nick coming online.
    public struct Notification: Equatable, Sendable {
        public enum Reason: String, Sendable {
            case highlight
            case `private`
            case notify
        }

        public var reason: Reason
        /// The line that caused it; absent for `notify`.
        public var line: Int?
        public var bid: Int?
        public var key: String?
        /// For `notify`: where the nick came online.
        public var server: String?
        public var nick: String?
        public var title: String
        public var body: String
        /// Whether the user was looking at swirc anywhere at the time.
        public var present: Bool
        /// Presence as it stood, with the terminal's current idle time, so a push agent can
        /// decide whether the user is around. A terminal in tmux or screen often sends no focus
        /// events and so counts as focused all the time; its idle time still tells.
        public var presence: Presence?

        public init(reason: Reason, line: Int? = nil, bid: Int? = nil, key: String? = nil, server: String? = nil,
                    nick: String? = nil, title: String, body: String, present: Bool, presence: Presence? = nil) {
            self.reason = reason
            self.line = line
            self.bid = bid
            self.key = key
            self.server = server
            self.nick = nick
            self.title = title
            self.body = body
            self.present = present
            self.presence = presence
        }
    }

    /// One channel from a server's /LIST reply.
    public struct ListEntry: Equatable, Sendable {
        public var name: String
        public var users: Int
        public var topic: String

        public init(name: String, users: Int, topic: String) {
            self.name = name
            self.users = users
            self.topic = topic
        }
    }

    /// How far a server's channel list has come.
    public struct ListProgress: Codable, Equatable, Sendable {
        public var count: Int
        public var receiving: Bool

        public init(count: Int, receiving: Bool) {
            self.count = count
            self.receiving = receiving
        }
    }

    /// Everything a front-end gets when it attaches.
    public struct Snapshot: Equatable, Sendable {
        public var servers: [Server]
        public var windows: [WindowDef]
        /// In bid order.
        public var buffers: [Buffer]
        /// Each buffer's lines, oldest first, by bid.
        public var lines: [Int: [Line]]
        /// Each channel's members, by bid.
        public var members: [Int: [Member]]
        public var lists: [String: ListProgress]
        /// Buffers whose lines do not reach back to what the front-end said it had.
        public var gaps: Set<Int>
        public var presence: Presence?

        public init(servers: [Server], windows: [WindowDef], buffers: [Buffer], lines: [Int: [Line]],
                    members: [Int: [Member]], lists: [String: ListProgress], gaps: Set<Int> = [],
                    presence: Presence? = nil) {
            self.servers = servers
            self.windows = windows
            self.buffers = buffers
            self.lines = lines
            self.members = members
            self.lists = lists
            self.gaps = gaps
            self.presence = presence
        }
    }
}
