import Foundation
import IRCProtocol
import RelayProtocol
import RelayServer

/// History past memory: the newest logged lines replayed into a buffer when it is made, and
/// history pages that go on into the log files once a buffer's lines in memory run out.
extension Client {
    /// The folder with a buffer's day files, if its lines are logged.
    func logFolder(for id: BufferID) -> String? {
        guard let logger else { return nil }
        if let server = id.server, let state = servers[server], !state.config.log { return nil }
        return logger.folder(for: id)
    }

    /// Reads the newest `logging.backfill_lines` lines of a new buffer's logs into it. They
    /// count as read, since they are from before, and are shown dimmed. Returns them, oldest
    /// first.
    func replayLog(into buffer: Buffer) -> [Line] {
        let count = min(config.logging.backfillLines, buffer.lines.capacity)
        guard count > 0, let folder = logFolder(for: buffer.id) else { return [] }
        let entries = LogReader.read(folder: folder, before: nil, limit: count).entries
        guard !entries.isEmpty else { return [] }
        var replayed: [Line] = []
        replayed.reserveCapacity(entries.count)
        for entry in entries {
            lineSequence += 1
            let line = logLine(entry, in: buffer, seq: lineSequence)
            if let dropped = buffer.lines.append(line) {
                buffer.droppedThroughSeq = max(buffer.droppedThroughSeq, dropped.seq)
            }
            replayed.append(line)
        }
        buffer.readSeq = lineSequence
        buffer.readTime = replayed.last?.time
        return replayed
    }

    /// A logged line as swirc would have shown it: own and highlight are worked out again
    /// against the current nick and highlight words, since the log does not say.
    func logLine(_ entry: LogReader.Entry, in buffer: Buffer, seq: Int) -> Line {
        let server = buffer.id.server.flatMap { servers[$0] }
        let prefixes = Set(server?.isupport.prefixSymbols.flatMap { String($0).utf8 } ?? Array("~&@%+".utf8))
        let parsed = LogReader.parse(entry.bytes, day: entry.position.day, prefixes: prefixes)
        let spoken = parsed.kind != .info
        let own = spoken && parsed.nick.map { nick in server?.isMe(nick) ?? false } == true
        let highlight = spoken && !own && server.map { isHighlight(parsed.text, server: $0) } == true
        var level = Self.defaultActivity(kind: parsed.kind, highlight: highlight, own: own)
        // As when it arrived: anything someone says to you in private asks for attention.
        if case .query = buffer.id, spoken, !own { level = .highlight }
        let line = Line(seq: seq, time: parsed.time, timestamp: timestamp(parsed.time), kind: parsed.kind,
                        nick: parsed.nick, prefix: parsed.prefix, text: parsed.text, highlight: highlight, own: own,
                        source: buffer.id, label: label(for: buffer.id), level: level, replayed: true)
        line.logPosition = entry.position
        return line
    }

    /// A page of history: lines in memory first, then the logs once they run out.
    func history(of buffer: Buffer, before: RelayHistoryStart?, limit: Int) -> Result<RelayHistoryPage, RelayRequestError> {
        let folder = logFolder(for: buffer.id)
        var beforeLine: Int?
        switch before {
        case .cursor(let text)?:
            guard let position = LogPosition(cursor: text, folder: folder ?? "") else {
                return .failure(.badRequest("before is not a cursor from this buffer's history"))
            }
            guard folder != nil else { return .success(RelayHistoryPage(lines: [], more: false)) }
            return .success(logPage(buffer, before: position, limit: limit, newer: []))
        case .line(let line)?:
            beforeLine = line
        case nil:
            break
        }

        // Lines are in seq order, so the page ends at the last line older than `before`.
        let ring = buffer.lines
        var end = ring.count
        if let beforeLine {
            while end > 0, ring[end - 1].seq >= beforeLine { end -= 1 }
        }
        let start = max(0, end - limit)
        let lines = (start..<end).map { relayLine(ring[$0], bid: buffer.bid) }
        if start > 0 { return .success(RelayHistoryPage(lines: lines, more: true)) }

        // Memory has nothing older. The logs go on from just before its oldest line, unless the
        // front-end's oldest line was dropped from memory: where that was in the logs is not
        // known, and lines from after it would come back out of order.
        guard let folder, beforeLine.map({ $0 > buffer.droppedThroughSeq }) ?? true,
              let boundary = logBoundary(of: buffer, folder: folder) else {
            return .success(RelayHistoryPage(lines: lines, more: false))
        }
        if lines.count < limit {
            return .success(logPage(buffer, before: boundary, limit: limit - lines.count, newer: lines))
        }
        // The page is full: the front-end goes on before the oldest line's id.
        let more = !LogReader.read(folder: folder, before: boundary, limit: 1).entries.isEmpty
        return .success(RelayHistoryPage(lines: lines, more: more))
    }

    /// Where the logs older than a buffer's lines in memory end: at its oldest logged line, or
    /// the end of the logs (nil) when nothing in memory was logged. Fails when the lines in
    /// memory are in another folder's logs (a query whose nick changed, or a new log
    /// directory), so the logs here can't go on from them.
    private func logBoundary(of buffer: Buffer, folder: String) -> LogPosition?? {
        for line in buffer.lines.elements {
            guard let position = line.logPosition else { continue }
            return position.folder == folder ? .some(position) : nil
        }
        return .some(nil)
    }

    /// Up to `limit` logged lines before `position` (or the newest), oldest first, then `newer`.
    private func logPage(_ buffer: Buffer, before position: LogPosition?, limit: Int, newer: [Relay.Line]) -> RelayHistoryPage {
        guard let folder = logFolder(for: buffer.id) else { return RelayHistoryPage(lines: newer, more: false) }
        let read = LogReader.read(folder: folder, before: position, limit: limit)
        var lines: [Relay.Line] = []
        lines.reserveCapacity(read.entries.count + newer.count)
        for entry in read.entries {
            var line = relayLine(logLine(entry, in: buffer, seq: 0), bid: buffer.bid)
            line.id = nil
            line.replayed = false
            lines.append(line)
        }
        lines += newer
        return RelayHistoryPage(lines: lines, more: read.more, cursor: read.more ? read.entries.first?.position.cursor : nil)
    }
}
