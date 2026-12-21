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

        public init(servers: [Server], windows: [WindowDef], buffers: [Buffer], lines: [Int: [Line]],
                    members: [Int: [Member]], lists: [String: ListProgress], gaps: Set<Int> = []) {
            self.servers = servers
            self.windows = windows
            self.buffers = buffers
            self.lines = lines
            self.members = members
            self.lists = lists
            self.gaps = gaps
        }
    }
}
