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
        if let time = newestRead?.time, time > (buffer.readTime ?? .distantPast) {
            buffer.readTime = time
            state.readMarkers[id.description] = time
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
        guard environment.statePath != nil, stateSaveTask == nil else { return }
        stateSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.readMarkerSaveDelay)
            guard !Task.isCancelled else { return }
            self?.saveReadMarkersNow()
        }
    }

    /// Saves read markers that moved since the last save, if any did.
    func saveReadMarkersNow() {
        guard let task = stateSaveTask else { return }
        stateSaveTask = nil
        task.cancel()
        saveState()
    }
}

extension PersistentState {
    /// Keeps the newest `limit` read markers.
    mutating func trimReadMarkers(to limit: Int) {
        guard readMarkers.count > limit else { return }
        let kept = readMarkers.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(limit)
        readMarkers = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}
