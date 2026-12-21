import Foundation
import IRCProtocol
import RelayProtocol

/// Core events are the relay protocol's events; the names keep SwircCore readable.
typealias CoreEvent = Relay.Event
typealias CoreSnapshot = Relay.Snapshot
typealias ListProgress = Relay.ListProgress

/// The observers of core events, and what they were last told, so that a change made anywhere
/// in the client is found by comparing instead of by hooking every place that makes one.
/// Lines, new and closed buffers and read markers go out at once; other changes go out on the
/// next flush, which follows every render request.
@MainActor
final class CoreEventHub {
    typealias Observer = @MainActor (CoreEvent) -> Void

    struct SentMembers {
        /// The channel object and its change count when the list was last sent.
        var channel: ObjectIdentifier?
        var version: Int
        /// By case-folded nick.
        var members: [String: Relay.Member]
    }

    fileprivate var observers: [(id: Int, observer: Observer)] = []
    fileprivate var nextObserverID = 1
    fileprivate var servers: [String: Relay.Server] = [:]
    fileprivate var windows: [Relay.WindowDef] = []
    /// Buffers as last sent, without their counts.
    fileprivate var buffers: [Int: Relay.Buffer] = [:]
    fileprivate var members: [Int: SentMembers] = [:]
    fileprivate var lists: [String: ListProgress] = [:]
    /// Presence as last sent, without input times.
    fileprivate var presence: Relay.Presence?
    fileprivate var flushScheduled = false
}

extension Client {
    /// Above this many member changes at once, a channel's whole list is sent instead.
    static let memberChangesBeforeReset = 32

    // MARK: Observers

    /// Starts sending core events to `observer` and returns its id. The observer starts from
    /// the current state, so it should take a `coreSnapshot()` before the next event.
    @discardableResult
    func addCoreObserver(_ observer: @escaping CoreEventHub.Observer) -> Int {
        let hub: CoreEventHub
        if let existing = eventHub {
            // Earlier observers hear about pending changes before the new one joins.
            flushCoreEvents()
            hub = existing
        } else {
            hub = CoreEventHub()
            eventHub = hub
            recordState(in: hub)
        }
        let id = hub.nextObserverID
        hub.nextObserverID += 1
        hub.observers.append((id, observer))
        return id
    }

    func removeCoreObserver(_ id: Int) {
        guard let hub = eventHub else { return }
        hub.observers.removeAll { $0.id == id }
        if hub.observers.isEmpty { eventHub = nil }
    }

    func emit(_ event: CoreEvent) {
        guard let hub = eventHub else { return }
        for entry in hub.observers { entry.observer(event) }
    }

    /// Notes what observers know now, without telling them anything.
    private func recordState(in hub: CoreEventHub) {
        for server in servers.values { hub.servers[server.name] = relayServer(server) }
        hub.windows = relayWindows()
        for buffer in buffers.values {
            hub.buffers[buffer.bid] = relayBuffer(buffer).withoutCounts
            if let sent = currentMembers(of: buffer) { hub.members[buffer.bid] = sent }
        }
        for server in servers.values { hub.lists[server.name] = listProgress(server) }
        hub.presence = relayPresence().withoutTimes
    }

    // MARK: Flushing

    /// Asks for a redraw, and for a flush of changes to relay front-ends.
    func requestRender() {
        environment.requestRender()
        scheduleCoreEventFlush()
    }

    func scheduleCoreEventFlush() {
        guard let hub = eventHub, !hub.flushScheduled else { return }
        hub.flushScheduled = true
        Task { @MainActor [weak self] in
            // Coalesce bursts, as rendering does.
            try? await Task.sleep(for: .milliseconds(10))
            self?.flushCoreEvents()
        }
    }

    /// Sends observers every change since the last flush.
    func flushCoreEvents() {
        guard let hub = eventHub else { return }
        hub.flushScheduled = false
        for name in serverOrder {
            if let server = servers[name] { noteServerChange(server) }
        }
        for name in hub.servers.keys.sorted() where servers[name] == nil {
            hub.servers[name] = nil
            hub.lists[name] = nil
            emit(.serverRemoved(name: name))
        }
        let live = Set(buffers.values.map(\.bid))
        for bid in hub.buffers.keys.sorted() where !live.contains(bid) {
            noteBufferClosed(bid)
        }
        for buffer in buffers.values.sorted(by: { $0.bid < $1.bid }) {
            noteBufferChange(buffer)
            flushMembers(of: buffer, hub: hub)
        }
        noteWindowsChange()
        for name in serverOrder {
            guard let server = servers[name] else { continue }
            let progress = listProgress(server)
            if hub.lists[name] != progress {
                hub.lists[name] = progress
                emit(.listProgress(server: name, progress))
            }
        }
        notePresenceChange()
    }

    /// Tells observers where the user is looking, if that changed. Input times alone do not
    /// count as a change; they go out with the next event.
    func notePresenceChange() {
        guard let hub = eventHub else { return }
        let presence = relayPresence()
        guard hub.presence != presence.withoutTimes else { return }
        hub.presence = presence.withoutTimes
        emit(.presence(presence))
    }

    /// Tells observers about a server if it changed.
    func noteServerChange(_ server: ServerState) {
        guard let hub = eventHub else { return }
        let current = relayServer(server)
        guard hub.servers[server.name] != current else { return }
        hub.servers[server.name] = current
        emit(.server(current))
    }

    /// Tells observers about a buffer if it is new or changed, apart from its counts, which
    /// line and read events carry.
    func noteBufferChange(_ buffer: Buffer) {
        guard let hub = eventHub else { return }
        let current = relayBuffer(buffer)
        let meta = current.withoutCounts
        guard hub.buffers[buffer.bid] != meta else { return }
        hub.buffers[buffer.bid] = meta
        emit(.buffer(current))
    }

    func noteBufferClosed(_ bid: Int) {
        guard let hub = eventHub, hub.buffers.removeValue(forKey: bid) != nil else { return }
        hub.members[bid] = nil
        emit(.bufferClosed(bid: bid))
    }

    func noteWindowsChange() {
        guard let hub = eventHub else { return }
        let current = relayWindows()
        guard hub.windows != current else { return }
        hub.windows = current
        emit(.windows(current))
    }

    private func flushMembers(of buffer: Buffer, hub: CoreEventHub) {
        guard case .channel = buffer.id else { return }
        let channel = channelState(for: buffer)
        let sent = hub.members[buffer.bid]
        if let sent, sent.channel == channel.map(ObjectIdentifier.init), sent.version == channel?.membersVersion { return }
        guard let current = currentMembers(of: buffer) else { return }
        hub.members[buffer.bid] = current
        let old = sent?.members ?? [:]
        var added: [Relay.Member] = []
        var changed: [Relay.Member] = []
        var removed: [String] = []
        for (key, member) in current.members {
            guard let before = old[key] else { added.append(member); continue }
            if before.nick != member.nick {
                // A change of case: front-ends know members by the nick as sent.
                removed.append(before.nick)
                added.append(member)
            } else if before != member {
                changed.append(member)
            }
        }
        for (key, member) in old where current.members[key] == nil { removed.append(member.nick) }
        let total = added.count + changed.count + removed.count
        guard total > 0 else { return }
        if total > Self.memberChangesBeforeReset {
            emit(.members(bid: buffer.bid, relayMembers(of: buffer)))
            return
        }
        if !removed.isEmpty { emit(.membersRemoved(bid: buffer.bid, nicks: removed.sorted())) }
        if !added.isEmpty { emit(.membersAdded(bid: buffer.bid, added.sorted { $0.nick < $1.nick })) }
        if !changed.isEmpty { emit(.membersChanged(bid: buffer.bid, changed.sorted { $0.nick < $1.nick })) }
    }

    private func currentMembers(of buffer: Buffer) -> CoreEventHub.SentMembers? {
        guard case .channel = buffer.id else { return nil }
        guard let channel = channelState(for: buffer) else {
            return CoreEventHub.SentMembers(channel: nil, version: 0, members: [:])
        }
        var members: [String: Relay.Member] = [:]
        for (key, member) in channel.members { members[key] = relayMember(member) }
        return CoreEventHub.SentMembers(channel: ObjectIdentifier(channel), version: channel.membersVersion, members: members)
    }

    // MARK: Snapshot

    /// The state a front-end starts from, with at most `lines` lines per buffer. For buffers
    /// in `have`, a front-end's newest line id by bid, only newer lines come, and the buffer is
    /// marked as a gap when lines in between were dropped or would pass `lines`. Pending
    /// changes go to the observers first, so events after the snapshot are all newer than it.
    func coreSnapshot(lines limit: Int = Int.max, after have: [Int: Int] = [:]) -> CoreSnapshot {
        flushCoreEvents()
        let limit = max(0, limit)
        var lines: [Int: [Relay.Line]] = [:]
        var members: [Int: [Relay.Member]] = [:]
        var gaps: Set<Int> = []
        for buffer in buffers.values {
            let ring = buffer.lines
            var picked: [Line] = []
            if let seen = have[buffer.bid] {
                var index = ring.count - 1
                while index >= 0, ring[index].seq > seen {
                    picked.append(ring[index])
                    index -= 1
                }
                picked.reverse()
                // Lines the front-end never got were dropped to make room.
                if buffer.droppedThroughSeq > seen { gaps.insert(buffer.bid) }
                if picked.count > limit {
                    picked = Array(picked.suffix(limit))
                    gaps.insert(buffer.bid)
                }
            } else {
                picked = Array(ring.elements.suffix(limit))
            }
            lines[buffer.bid] = picked.map { relayLine($0, bid: buffer.bid) }
            if case .channel = buffer.id { members[buffer.bid] = relayMembers(of: buffer) }
        }
        var lists: [String: ListProgress] = [:]
        for server in servers.values { lists[server.name] = listProgress(server) }
        return CoreSnapshot(
            servers: serverOrder.compactMap { servers[$0].map(relayServer) },
            windows: relayWindows(),
            buffers: buffers.values.sorted { $0.bid < $1.bid }.map(relayBuffer),
            lines: lines,
            members: members,
            lists: lists,
            gaps: gaps,
            presence: relayPresence()
        )
    }

    // MARK: Conversions

    func channelState(for buffer: Buffer) -> ChannelState? {
        guard case .channel(let serverName, let name) = buffer.id else { return nil }
        return servers[serverName]?.channels[name]
    }

    func relayServer(_ server: ServerState) -> Relay.Server {
        var reconnectAt: Date?
        let status: Relay.ServerStatus
        switch server.status {
        case .disconnected: status = .disconnected
        case .connecting: status = .connecting
        case .registering: status = .registering
        case .connected: status = .connected
        case .waitingToReconnect(let at):
            status = .waiting
            reconnectAt = at
        }
        let isupport = server.isupport
        let prefix = zip(isupport.prefixModes, isupport.prefixSymbols).map { [String($0), String($1)] }
        return Relay.Server(
            name: server.name, network: isupport.network, status: status, nick: server.nick, away: server.away,
            account: server.account, secure: server.secure,
            lagMs: server.lag.map { Int($0.components.seconds) * 1000 + Int($0.components.attoseconds / 1_000_000_000_000_000) },
            userModes: server.userModes, reconnectAt: reconnectAt,
            isupport: Relay.ISupport(casemapping: isupport.casemapping.rawValue, prefix: prefix,
                                     chantypes: String(isupport.channelTypes.sorted()))
        )
    }

    func relayBuffer(_ buffer: Buffer) -> Relay.Buffer {
        let kind: Relay.BufferKind
        switch buffer.id {
        case .status: kind = .status
        case .server: kind = .server
        case .channel: kind = .channel
        case .query: kind = .query
        case .channelList: kind = .list
        }
        var relay = Relay.Buffer(bid: buffer.bid, key: buffer.id.description, kind: kind, server: buffer.id.server,
                                 name: buffer.name, read: Relay.ReadMarker(line: buffer.readSeq, time: buffer.readTime),
                                 unread: buffer.unread, lastLine: buffer.lines.last?.seq)
        if case .channel = buffer.id {
            let channel = channelState(for: buffer)
            relay.topic = channel?.topic
            relay.topicBy = channel?.topicSetBy
            relay.topicTime = channel?.topicTime
            relay.modes = channel.map { $0.modes.isEmpty ? "" : "+" + $0.modes } ?? ""
            relay.joined = channel?.joined ?? false
        }
        return relay
    }

    func relayLine(_ line: Line, bid: Int) -> Relay.Line {
        Relay.Line(id: line.seq, bid: bid, time: line.time, kind: line.kind.relayKind, nick: line.nick,
                   prefix: line.prefix.isEmpty ? nil : line.prefix, text: line.text, highlight: line.highlight,
                   own: line.own, level: line.level.relayLevel, replayed: line.replayed)
    }

    func relayMember(_ member: Member) -> Relay.Member {
        Relay.Member(nick: member.nick, prefixes: member.prefixes, user: member.user, host: member.host,
                     account: member.account, away: member.away)
    }

    /// A channel's members in nick list order.
    func relayMembers(of buffer: Buffer) -> [Relay.Member] {
        guard let channel = channelState(for: buffer), let server = buffer.id.server.flatMap({ servers[$0] }) else { return [] }
        return channel.sortedMembers(isupport: server.isupport).map(relayMember)
    }

    /// The windows, each with every buffer it shows: those added by name, those its patterns
    /// pick, and the server buffers in the status window.
    func relayWindows() -> [Relay.WindowDef] {
        let open = buffers.values.sorted { $0.bid < $1.bid }
        return windows.enumerated().map { index, window in
            Relay.WindowDef(wid: window.id, number: index + 1, name: window.name, status: window.isStatus,
                            buffers: open.filter { window.contains($0.id, displayName: $0.name) }.map(\.bid),
                            patterns: window.patterns.map(\.description),
                            target: window.activeTarget.flatMap { buffers[$0]?.bid })
        }
    }

    func listProgress(_ server: ServerState) -> ListProgress {
        ListProgress(count: server.channelList.entries.count, receiving: server.channelList.receiving)
    }
}

extension Activity {
    var relayLevel: Relay.Level {
        switch self {
        case .none: return .none
        case .events: return .events
        case .messages: return .messages
        case .highlight: return .highlight
        }
    }

    init(_ level: Relay.Level) {
        switch level {
        case .none: self = .none
        case .events: self = .events
        case .messages: self = .messages
        case .highlight: self = .highlight
        }
    }
}

extension LineKind {
    var relayKind: Relay.LineKind {
        switch self {
        case .message: return .message
        case .action: return .action
        case .notice: return .notice
        case .join: return .join
        case .part: return .part
        case .quit: return .quit
        case .nick: return .nick
        case .kick: return .kick
        case .mode: return .mode
        case .topic: return .topic
        case .info: return .info
        case .error: return .error
        case .notify: return .notify
        case .highlightCopy: return .highlightCopy
        }
    }
}

extension BufferPattern: CustomStringConvertible {
    /// The pattern as it is written in the config: `channel:libera/#swift*`, `server:libera`, `status`.
    public var description: String {
        switch kind {
        case .status: return "status"
        case .server, .list: return "\(kind.rawValue):\(server)"
        case .any: return "*:\(server)/\(name)"
        case .channel, .query: return "\(kind.rawValue):\(server)/\(name)"
        }
    }
}
