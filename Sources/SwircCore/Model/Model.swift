import Foundation
import IRCProtocol
import RelayProtocol
import TerminalUI

/// A fixed-capacity buffer that drops its oldest elements. Storage grows as elements arrive,
/// so a window with a large `scrollback_lines` and little history costs little memory.
struct Ring<Element> {
    private var storage: [Element] = []
    /// Index of the oldest element once the storage is full.
    private var start = 0
    private(set) var capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }

    /// Adds `element` as the newest; returns the oldest element if it had to make room.
    @discardableResult
    mutating func append(_ element: Element) -> Element? {
        if storage.count < capacity {
            storage.append(element)
            return nil
        }
        let dropped = storage[start]
        storage[start] = element
        start = (start + 1) % capacity
        return dropped
    }

    mutating func removeAll() {
        storage = []
        start = 0
    }

    /// Removes the elements that match, keeping the order of the rest.
    mutating func removeAll(where shouldRemove: (Element) -> Bool) {
        let kept = elements.filter { !shouldRemove($0) }
        guard kept.count != count else { return }
        removeAll()
        for element in kept { append(element) }
    }

    /// Changes the capacity, keeping the newest elements that fit. Returns the ones dropped.
    @discardableResult
    mutating func resize(to newCapacity: Int) -> [Element] {
        let newCapacity = max(1, newCapacity)
        guard newCapacity != capacity else { return [] }
        let all = elements
        let kept = all.suffix(newCapacity)
        capacity = newCapacity
        removeAll()
        for element in kept { append(element) }
        return Array(all.prefix(all.count - kept.count))
    }

    /// Element `index` counted from the oldest.
    subscript(index: Int) -> Element {
        storage[(start + index) % storage.count]
    }

    var last: Element? { count == 0 ? nil : self[count - 1] }
    var isEmpty: Bool { count == 0 }

    var elements: [Element] { (0..<count).map { self[$0] } }
}

/// Identifies a buffer. Channel and query names are stored case-folded with the server's casemapping.
public enum BufferID: Hashable, Sendable, CustomStringConvertible {
    case status
    case server(String)
    case channel(server: String, name: String)
    case query(server: String, nick: String)
    case channelList(server: String)

    public var server: String? {
        switch self {
        case .status: return nil
        case .server(let s), .channelList(let s): return s
        case .channel(let s, _), .query(let s, _): return s
        }
    }

    public var isChannel: Bool { if case .channel = self { return true } else { return false } }
    public var isQuery: Bool { if case .query = self { return true } else { return false } }
    public var isList: Bool { if case .channelList = self { return true } else { return false } }
    /// Channels and queries accept typed text.
    public var acceptsMessages: Bool { isChannel || isQuery }

    public var description: String {
        switch self {
        case .status: return "status"
        case .server(let s): return "server:\(s)"
        case .channel(let s, let n): return "channel:\(s)/\(n)"
        case .query(let s, let n): return "query:\(s)/\(n)"
        case .channelList(let s): return "list:\(s)"
        }
    }
}

/// How much attention a window needs, in increasing order.
public enum Activity: Int, Comparable, Sendable {
    case none = 0
    /// Joins, parts, mode changes.
    case events
    /// Ordinary messages.
    case messages
    /// Mentions of your nick, highlight words and private messages.
    case highlight

    public static func < (lhs: Activity, rhs: Activity) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum LineKind: Sendable, Equatable {
    case message
    case action
    case notice
    case join, part, quit, nick, kick, mode, topic
    case info
    case error
    case notify
    /// A copy of a highlight shown in the status window.
    case highlightCopy
}

/// One line of scrollback.
final class Line {
    let seq: Int
    let time: Date
    /// `time` in the timestamp format; redone when /reload changes the format.
    var timestamp: String
    let kind: LineKind
    /// Sender nick for messages, actions and notices.
    let nick: String?
    /// Sender's channel membership symbol, if any.
    let prefix: String
    /// Text with mIRC formatting codes.
    let text: String
    let highlight: Bool
    let own: Bool
    let source: BufferID
    /// Label for merged windows (`#swift` or `libera/#swift`).
    let label: String
    /// Printed by /lastlog. Such lines live only in the window that showed them: they are not
    /// in any buffer or log, later searches skip them, and `/lastlog -clear` removes them.
    let isLastlog: Bool
    /// Marks what a /lastlog search found in this line.
    let matcher: TextMatcher?
    /// The attention the line asks for, which unread counts and window activity follow.
    let level: Activity
    /// Whether to show the source label, fixed when /lastlog copied the line from another
    /// window. Nil means the window decides.
    let labelOverride: Bool?
    /// Read back from the logs when its buffer was made, so it is shown dimmed.
    let replayed: Bool
    /// Where the line is in its buffer's logs, so history can page on from it; nil when it
    /// was not logged.
    var logPosition: LogPosition?

    /// The local day the line is from, such as `Sun 21 Dec 2026`.
    private(set) lazy var day = Client.formatTime(time, format: "%a %d %b %Y")

    // Layout cache, keyed by width and whether the label is shown.
    var cachedWidth = -1
    var cachedLabeled = false
    var cachedRows: [[StyledChar]] = []

    init(seq: Int, time: Date, timestamp: String, kind: LineKind, nick: String?, prefix: String, text: String,
         highlight: Bool, own: Bool, source: BufferID, label: String, isLastlog: Bool = false,
         matcher: TextMatcher? = nil, labelOverride: Bool? = nil, level: Activity = .none, replayed: Bool = false) {
        self.seq = seq
        self.time = time
        self.timestamp = timestamp
        self.kind = kind
        self.nick = nick
        self.prefix = prefix
        self.text = text
        self.highlight = highlight
        self.own = own
        self.source = source
        self.label = label
        self.isLastlog = isLastlog
        self.matcher = matcher
        self.labelOverride = labelOverride
        self.level = level
        self.replayed = replayed
    }

    /// A copy for /lastlog output that keeps the original's time and look.
    func lastlogCopy(matcher: TextMatcher?, labelOverride: Bool?) -> Line {
        Line(seq: seq, time: time, timestamp: timestamp, kind: kind, nick: nick, prefix: prefix, text: text,
             highlight: highlight, own: own, source: source, label: label, isLastlog: true, matcher: matcher,
             labelOverride: labelOverride, replayed: replayed)
    }
}

final class Buffer {
    let id: BufferID
    /// Given at creation and kept when a query is renamed; relay front-ends know buffers by it.
    let bid: Int
    var name: String
    var lines: Ring<Line>
    /// The newest line dropped from `lines` to make room. A front-end whose newest line is
    /// older than this missed lines that are gone.
    var droppedThroughSeq = 0
    /// The read marker: lines with a higher sequence number are unread. It only moves forward.
    var readSeq: Int
    /// When the newest read line was sent. Like the marker, it lasts only while swirc runs.
    var readTime: Date?
    /// Lines after the read marker, by level.
    var unread = Relay.Unread()

    init(id: BufferID, bid: Int, name: String, capacity: Int, readSeq: Int = 0, readTime: Date? = nil) {
        self.id = id
        self.bid = bid
        self.name = name
        self.lines = Ring(capacity: capacity)
        self.readSeq = readSeq
        self.readTime = readTime
    }

    /// The sequence number of the newest line, or 0 for an empty buffer.
    var lastSeq: Int { lines.last?.seq ?? 0 }
}

/// `kind:server/name` patterns used by configured windows.
public struct BufferPattern: Sendable, Equatable {
    public enum Kind: String, Sendable { case channel, query, server, status, list, any }
    public var kind: Kind
    public var server: String
    public var name: String

    /// Parses `channel:libera/#swift`, `query:*/*`, `server:libera`, `status`, `*:libera/*`.
    public init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "status" {
            kind = .status; server = "*"; name = "*"
            return
        }
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let kindText = String(trimmed[..<colon]).lowercased()
        let rest = String(trimmed[trimmed.index(after: colon)...])
        guard let kind = kindText == "*" ? .any : Kind(rawValue: kindText), !rest.isEmpty else { return nil }
        self.kind = kind
        if kind == .server || kind == .list {
            server = rest
            name = "*"
            return
        }
        guard let slash = rest.firstIndex(of: "/") else {
            server = rest
            name = "*"
            return
        }
        server = String(rest[..<slash])
        name = String(rest[rest.index(after: slash)...])
        if server.isEmpty || name.isEmpty { return nil }
    }

    public func matches(_ id: BufferID, displayName: String) -> Bool {
        switch (kind, id) {
        case (.status, .status): return true
        case (.server, .server(let s)), (.any, .server(let s)):
            return Glob.match(server, s)
        case (.list, .channelList(let s)):
            return Glob.match(server, s)
        case (.channel, .channel(let s, _)), (.query, .query(let s, _)), (.any, .channel(let s, _)), (.any, .query(let s, _)):
            return Glob.match(server, s) && Glob.match(name, displayName)
        default:
            return false
        }
    }
}

final class Window {
    let id: Int
    var name: String?
    /// Buffers listed explicitly (an automatic window holds exactly one).
    var buffers: [BufferID]
    var patterns: [BufferPattern]
    let isStatus: Bool
    /// Where typed text goes.
    var activeTarget: BufferID?
    /// The server used for commands in windows without a channel or query target.
    var server: String?
    var lines: Ring<Line>
    /// Rows scrolled up from the bottom.
    var scrollOffset = 0
    var unseenWhileScrolled = 0
    var activity: Activity = .none
    var nicklistVisible: Bool?
    /// Text width of the last layout, used to keep a scrolled view steady.
    var layoutWidth = 80
    /// Body height of the last layout, used for page scrolling.
    var viewHeight = 20
    /// Names scrolled past at the top of the nick list.
    var nicklistOffset = 0
    /// The channel whose nick list was drawn last; another channel starts at the top.
    var nicklistChannel: BufferID?
    /// First column of the nick list in the last layout, or nil when none was drawn.
    var nicklistColumn: Int?
    /// Rows the nick list had for names in the last layout.
    var nicklistRows = 0

    init(id: Int, name: String?, buffers: [BufferID], patterns: [BufferPattern], isStatus: Bool, capacity: Int) {
        self.id = id
        self.name = name
        self.buffers = buffers
        self.patterns = patterns
        self.isStatus = isStatus
        self.lines = Ring(capacity: capacity)
        self.activeTarget = buffers.first
    }

    /// True for configured windows that can show several buffers.
    var isMerged: Bool { !patterns.isEmpty || buffers.count > 1 }

    func contains(_ id: BufferID, displayName: String) -> Bool {
        if isStatus {
            switch id {
            case .status, .server: return true
            default: break
            }
        }
        if buffers.contains(id) { return true }
        return patterns.contains { $0.matches(id, displayName: displayName) }
    }
}

/// A visible region showing one window.
struct Pane {
    var windowID: Int
}

/// A channel member.
struct Member {
    var nick: String
    /// Membership symbols, highest rank first (`@+`).
    var prefixes: String
    var user: String?
    var host: String?
    var account: String?
    var away = false
    var lastSpoke: Date?

    var highestPrefix: String { prefixes.first.map(String.init) ?? "" }
}

final class ChannelState {
    var name: String
    var topic: String?
    var topicSetBy: String?
    var topicTime: Date?
    var modes: String = ""
    var members: [String: Member] = [:]
    var joined = false
    /// NAMES replies after joining replace the member list; this tracks a refresh in progress.
    var receivingNames = false
    /// The members before that refresh.
    var membersBeforeNames: [String: Member] = [:]
    /// Set from our JOIN until the first end of NAMES.
    var syncing = false
    /// MODE was asked for since the last join.
    var modesRequested = false
    /// WHO was sent for members without a host since the last join.
    var hostsRequested = false
    private var sortedCache: [Member]?
    /// Counts member list changes, so relay front-ends hear about them. Every change to
    /// `members` calls `invalidateSort()`, which the nick list needs anyway.
    private(set) var membersVersion = 0

    init(name: String) {
        self.name = name
    }

    func invalidateSort() {
        sortedCache = nil
        membersVersion &+= 1
    }

    func sortedMembers(isupport: ISupport) -> [Member] {
        if let sortedCache { return sortedCache }
        let casemapping = isupport.casemapping
        let sorted = members.values.sorted { a, b in
            let ra = a.prefixes.first.flatMap { isupport.rank(ofSymbol: $0) } ?? Int.max
            let rb = b.prefixes.first.flatMap { isupport.rank(ofSymbol: $0) } ?? Int.max
            if ra != rb { return ra < rb }
            return casemapping.fold(a.nick) < casemapping.fold(b.nick)
        }
        sortedCache = sorted
        return sorted
    }
}

struct ListEntry {
    var name: String
    var users: Int
    var topic: String
    var searchText: String
}

/// A filter and order over a server's channel list.
struct ListQuery: Equatable {
    var filter = ""
    var minUsers = 0
    var maxUsers: Int?
    var sort: ChannelListState.Sort = .users
}

/// The channel list of one server, and the TUI's /LIST browser over it. Relay front-ends
/// query the entries with `indices(matching:)`, which leaves the browser as it is.
final class ChannelListState {
    enum Sort: String { case users, name }
    var entries: [ListEntry] = []
    var receiving = false
    // The TUI browser's own state.
    var sort: Sort = .users
    /// The browser's own input line. What is typed there is the filter, and it stays with the list
    /// when the user goes to another window.
    var editor = LineEditor() {
        didSet {
            guard editor.characters != oldValue.characters else { return }
            selected = 0
            scroll = 0
            dirty = true
        }
    }
    var filter: String {
        get { editor.text }
        set { editor.setText(newValue) }
    }
    var minUsers = 0
    var maxUsers: Int?
    var selected = 0
    var scroll = 0
    private(set) var view: [Int] = []
    private var dirty = true

    func markDirty() { dirty = true }

    /// A list being fetched in the background: replies collect here and replace `entries` when
    /// the list ends, so the TUI browser keeps showing the old list and its position meanwhile.
    private(set) var incoming: [ListEntry]?

    func reset() {
        entries.removeAll()
        incoming = nil
        selected = 0
        scroll = 0
        dirty = true
    }

    /// Starts a fetch that replaces the list only once it is complete.
    func beginBackgroundFetch() {
        incoming = []
        receiving = true
    }

    /// The server started sending its list (RPL_LISTSTART).
    func listStarted() {
        if incoming != nil { incoming = [] } else { reset() }
        receiving = true
    }

    /// The list is complete (RPL_LISTEND), or the connection ended.
    func listEnded() {
        if let incoming {
            entries = incoming
            self.incoming = nil
        }
        receiving = false
        dirty = true
    }

    /// The connection ended: a background fetch is dropped, and a list shown as it arrived stays.
    func cancelFetch() {
        incoming = nil
        receiving = false
        dirty = true
    }

    func add(name: String, users: Int, topic: String) {
        let plain = IRCFormatting.strip(topic)
        let entry = ListEntry(name: name, users: users, topic: topic, searchText: (name + " " + plain).lowercased())
        if incoming != nil {
            incoming?.append(entry)
            return
        }
        entries.append(entry)
        dirty = true
    }

    /// The TUI browser's filter and order.
    var browserQuery: ListQuery { ListQuery(filter: filter, minUsers: minUsers, maxUsers: maxUsers, sort: sort) }

    /// Indices into `entries` that match `query`, in its order. Changes nothing.
    func indices(matching query: ListQuery) -> [Int] {
        let needle = query.filter.lowercased()
        var indices = entries.indices.filter { i in
            let e = entries[i]
            if e.users < query.minUsers { return false }
            if let maxUsers = query.maxUsers, e.users > maxUsers { return false }
            return needle.isEmpty || e.searchText.contains(needle)
        }
        switch query.sort {
        case .users:
            indices.sort { entries[$0].users != entries[$1].users ? entries[$0].users > entries[$1].users : entries[$0].name.lowercased() < entries[$1].name.lowercased() }
        case .name:
            indices.sort { entries[$0].name.lowercased() < entries[$1].name.lowercased() }
        }
        return indices
    }

    /// Indices into `entries` after the TUI browser's filtering and sorting.
    func visibleEntries() -> [Int] {
        guard dirty else { return view }
        view = indices(matching: browserQuery)
        dirty = false
        selected = min(selected, max(0, view.count - 1))
        return view
    }
}
