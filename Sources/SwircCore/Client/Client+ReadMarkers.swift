import Foundation
import RelayProtocol

/// Read markers: each buffer remembers the newest line the user has seen, in the TUI or in a
/// relay front-end. The marker only moves forward. Unread counts and the TUI's window activity
/// follow it, so reading a buffer anywhere clears it everywhere.
extension Client {
    /// How long after a read marker moves it is saved, so reading does not write state.json
    /// for every line.
    static let readMarkerSaveDelay: Duration = .seconds(30)
    /// The most read markers state.json keeps; the oldest go first.
    static let savedReadMarkerLimit = 2000

    /// Moves the read marker of `id` forward to line `seq`, which may be a line of another
    /// buffer, since line numbers rise across all of them. Returns whether it moved.
    @discardableResult
    func markRead(_ id: BufferID, upTo seq: Int) -> Bool {
        guard let buffer = buffers[id] else { return false }
        let target = min(seq, lineSequence)
        guard target > buffer.readSeq else { return false }
        buffer.readSeq = target
        // Count what is still unread, from the newest line back to the marker.
        var unread = Relay.Unread()
        var newestRead: Line?
        var index = buffer.lines.count - 1
        while index >= 0 {
            let line = buffer.lines[index]
            if line.seq <= target {
                newestRead = line
                break
            }
            unread.add(line.level.relayLevel)
            index -= 1
        }
        buffer.unread = unread
        // `readSeq` already only moves forward. Line times need not: they come from the
        // server's clock (or a bouncer's, or a hostile tag), so the newest read line's time is
        // taken as it is, never compared with the old one, and kept from running ahead of ours.
        if let time = newestRead?.time {
            let saved = min(time, environment.now())
            buffer.readTime = saved
            readMarkers.markers[id.description] = saved
            scheduleReadMarkerSave()
        }
        emit(.bufferRead(bid: buffer.bid, read: Relay.ReadMarker(line: buffer.readSeq, time: buffer.readTime), unread: unread))
        for window in windows(containing: id) where !isVisible(window) {
            refreshActivity(window)
        }
        return true
    }

    /// Marks what the TUI shows as read: every buffer of a window in a pane that is scrolled to
    /// the bottom, while the terminal has focus. A terminal that sends no focus events counts
    /// as focused.
    func markVisibleBuffersRead() {
        guard terminalFocused else { return }
        var seen: Set<Int> = []
        for pane in panes where seen.insert(pane.windowID).inserted {
            guard let window = window(id: pane.windowID), window.scrollOffset == 0 else { continue }
            for buffer in buffers.values where buffer.readSeq < buffer.lastSeq
                && window.contains(buffer.id, displayName: buffer.name) {
                markRead(buffer.id, upTo: buffer.lastSeq)
            }
        }
    }

    /// Brings window activity up to date after panes change: a shown window has none, and a
    /// window that was just hidden gets the highest unread level among its buffers.
    func noteVisibleWindows() {
        let shown = Set(panes.map(\.windowID))
        guard shown != shownWindowIDs else { return }
        let hidden = shownWindowIDs.subtracting(shown)
        shownWindowIDs = shown
        for window in windows {
            if shown.contains(window.id) {
                window.activity = .none
            } else if hidden.contains(window.id) {
                refreshActivity(window)
            }
        }
    }

    /// Sets a window's activity from the unread lines of the buffers it shows.
    func refreshActivity(_ window: Window) {
        guard !isVisible(window) else {
            window.activity = .none
            return
        }
        var level = Activity.none
        for buffer in buffers.values where window.contains(buffer.id, displayName: buffer.name) {
            level = max(level, Activity(buffer.unread.level))
            if level == .highlight { break }
        }
        window.activity = level
    }

    // MARK: Saving

    func scheduleReadMarkerSave() {
        guard environment.statePath != nil, readMarkerSaveTask == nil else { return }
        readMarkerSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.readMarkerSaveDelay)
            guard !Task.isCancelled else { return }
            self?.saveReadMarkersNow()
        }
    }

    /// Saves read markers that moved since the last save, if any did.
    func saveReadMarkersNow() {
        guard let task = readMarkerSaveTask else { return }
        readMarkerSaveTask = nil
        task.cancel()
        guard let statePath = environment.statePath else { return }
        let path = ReadMarkerStore.path(nextTo: statePath)
        let wasWritable = readMarkers.writable
        readMarkers.save(path: path, limit: Self.savedReadMarkerLimit, now: environment.now())
        if wasWritable, !readMarkers.writable {
            error(.status, "\(path) could not be read, so read positions are not saved; move it away to start a new one")
        }
    }
}

/// Read markers kept between runs: for each buffer key (`channel:libera/#swift`), when the
/// newest line read there was sent. Line numbers restart with each run, so markers are kept by
/// time. They live in their own file next to state.json, so the automatic saves that follow
/// reading never rewrite the lists that commands manage there, and two swirc processes merge
/// their markers instead of overwriting each other's.
struct ReadMarkerStore: Equatable {
    var markers: [String: Date] = [:]
    /// False when the file exists but could not be read. Nothing is written then, so a file
    /// from a newer swirc, or one edited by hand, is not replaced.
    var writable = true

    static func path(nextTo statePath: String) -> String {
        (statePath as NSString).deletingLastPathComponent + "/read-markers.json"
    }

    /// Reads the file. Entries that are not a time are skipped, and times after `now` are
    /// brought back to `now` so that none can hold a marker in place.
    static func load(path: String, now: Date) -> ReadMarkerStore {
        guard let data = FileManager.default.contents(atPath: path) else { return ReadMarkerStore() }
        guard let entries = try? JSONDecoder().decode([String: LenientTime].self, from: data) else {
            return ReadMarkerStore(writable: false)
        }
        var markers: [String: Date] = [:]
        for (key, entry) in entries {
            guard let seconds = entry.seconds else { continue }
            markers[key] = min(Date(timeIntervalSince1970: seconds), now)
        }
        return ReadMarkerStore(markers: markers)
    }

    /// Writes the markers merged with what the file holds now, the newer time winning for each
    /// buffer, and keeps the newest `limit`.
    mutating func save(path: String, limit: Int, now: Date) {
        guard writable else { return }
        let current = Self.load(path: path, now: now)
        guard current.writable else {
            writable = false
            return
        }
        for (key, time) in current.markers where markers[key].map({ $0 < time }) ?? true {
            markers[key] = time
        }
        trim(to: limit)
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(markers.mapValues { $0.timeIntervalSince1970 }) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Keeps the newest `limit` markers.
    mutating func trim(to limit: Int) {
        guard markers.count > limit else { return }
        let kept = markers.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(limit)
        markers = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    /// A marker's time in seconds since 1970, or nil when the file holds something else there.
    private struct LenientTime: Decodable {
        let seconds: Double?

        init(from decoder: Decoder) throws {
            let value = try? decoder.singleValueContainer().decode(Double.self)
            seconds = value.flatMap { $0.isFinite ? $0 : nil }
        }
    }
}
