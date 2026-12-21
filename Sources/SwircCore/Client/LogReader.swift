import Foundation

/// Where a line is in the logs: the first byte of the line in one day's file.
struct LogPosition: Hashable, Sendable {
    /// The folder with the buffer's day files.
    var folder: String
    /// The day file's name without `.log`: `YYYY-MM-DD`.
    var day: String
    var offset: Int

    /// What a front-end passes back as `before` to read on from here. It names no folder, so a
    /// front-end can only ever read the logs of the buffer it asks about.
    var cursor: String { "log:\(day):\(offset)" }

    init(folder: String, day: String, offset: Int) {
        self.folder = folder
        self.day = day
        self.offset = offset
    }

    /// Reads a cursor for the buffer whose logs are in `folder`; nil if it is not one.
    init?(cursor: String, folder: String) {
        let parts = cursor.utf8.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].elementsEqual("log".utf8), LogReader.isDay(parts[1]),
              (1...18).contains(parts[2].count), parts[2].allSatisfy({ (0x30...0x39).contains($0) }),
              let offset = Int(String(decoding: parts[2], as: UTF8.self)) else { return nil }
        self.init(folder: folder, day: String(decoding: parts[1], as: UTF8.self), offset: offset)
    }
}

/// Reads swirc's own logs back: the newest lines of a buffer's day files, and older ones a
/// page at a time. Files are read from the end in chunks, so a long day costs only what is read.
enum LogReader {
    /// One line from a log, without its newline.
    struct Entry {
        var position: LogPosition
        var bytes: [UInt8]
    }

    /// A line as `LogWriter.format` wrote it.
    struct Parsed: Equatable {
        var time: Date
        /// `message`, `action`, `notice` or `info`: every other kind is logged as `-!-`.
        var kind: LineKind
        var nick: String?
        var prefix: String
        var text: String
    }

    static let chunkSize = 64 * 1024
    /// Past this a "line" is not one swirc wrote; it is cut rather than read whole.
    static let maxLineBytes = 64 * 1024

    /// Whether `name` is `YYYY-MM-DD`.
    static func isDay<S: Collection>(_ name: S) -> Bool where S.Element == UInt8 {
        guard name.count == 10 else { return false }
        for (i, byte) in name.enumerated() {
            if i == 4 || i == 7 {
                guard byte == UInt8(ascii: "-") else { return false }
            } else {
                guard (0x30...0x39).contains(byte) else { return false }
            }
        }
        return true
    }

    /// The days that have a log file in `folder`, oldest first.
    static func days(in folder: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return [] }
        return names.compactMap { name -> String? in
            guard name.hasSuffix(".log") else { return nil }
            let day = String(name.dropLast(4))
            return isDay(day.utf8) ? day : nil
        }.sorted()
    }

    /// Up to `limit` lines before `before`, or the newest lines when it is nil, oldest first,
    /// and whether there are older ones.
    static func read(folder: String, before: LogPosition?, limit: Int) -> (entries: [Entry], more: Bool) {
        guard limit > 0 else { return ([], false) }
        var days = days(in: folder)
        if let before { days.removeAll { $0 > before.day } }
        var newestFirst: [Entry] = []
        for index in days.indices.reversed() {
            let day = days[index]
            let end = before?.day == day ? before!.offset : Int.max
            let (lines, earlier) = readBackward(path: folder + "/" + day + ".log", end: end, count: limit - newestFirst.count)
            for line in lines {
                newestFirst.append(Entry(position: LogPosition(folder: folder, day: day, offset: line.offset), bytes: line.bytes))
            }
            if newestFirst.count >= limit {
                return (newestFirst.reversed(), earlier || index > days.startIndex)
            }
        }
        return (newestFirst.reversed(), false)
    }

    /// Up to `count` lines of a file that end at or before byte `end`, newest first, and whether
    /// the file has more before them. Empty lines are skipped.
    static func readBackward(path: String, end: Int, count: Int) -> (lines: [(offset: Int, bytes: [UInt8])], more: Bool) {
        guard count > 0, let handle = FileHandle(forReadingAtPath: path) else { return ([], false) }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return ([], false) }
        // Bytes before `start` are still unread; `pending` holds those from `start` on that are
        // not yet part of a returned line.
        var start = max(0, min(end, Int(clamping: size)))
        var pending: [UInt8] = []
        var lines: [(offset: Int, bytes: [UInt8])] = []
        while lines.count < count {
            if let line = takeLastLine(&pending, at: start) {
                if !line.bytes.isEmpty { lines.append(line) }
                continue
            }
            guard start > 0 else { break }
            let chunkStart = max(0, start - chunkSize)
            guard (try? handle.seek(toOffset: UInt64(chunkStart))) != nil,
                  let data = try? handle.read(upToCount: start - chunkStart), data.count == start - chunkStart else { break }
            pending = Array(data) + pending
            start = chunkStart
        }
        return (lines, start > 0 || pending.contains { $0 != UInt8(ascii: "\n") })
    }

    /// Takes the last whole line off `pending`, whose first byte is at file offset `start`.
    /// Nil when the line may begin before `start`, so more of the file must be read first.
    private static func takeLastLine(_ pending: inout [UInt8], at start: Int) -> (offset: Int, bytes: [UInt8])? {
        guard !pending.isEmpty else { return nil }
        var end = pending.count
        if pending[end - 1] == UInt8(ascii: "\n") { end -= 1 }
        if let newline = pending[..<end].lastIndex(of: UInt8(ascii: "\n")) {
            let line = (start + newline + 1, Array(pending[(newline + 1)..<end]))
            pending.removeSubrange((newline + 1)...)
            return line
        }
        // The file's first line, or a run of bytes too long to be one of swirc's lines.
        guard start == 0 || end >= maxLineBytes else { return nil }
        let line = (start, Array(pending[..<min(end, maxLineBytes)]))
        pending.removeAll()
        return line
    }

    // MARK: Parsing

    /// Reads a line back. The formats are `HH:MM:SS <@nick> text`, `HH:MM:SS * nick text`,
    /// `HH:MM:SS -nick- text` and `HH:MM:SS -!- text`, in local time on `day`. A line from
    /// another day than its file's starts with its date: `YYYY-MM-DD HH:MM:SS`. Anything else
    /// comes back as an info line, so a damaged or hand-edited log still reads.
    static func parse(_ bytes: [UInt8], day: String, prefixes: Set<UInt8> = Set("~&@%+".utf8),
                      calendar: Calendar = .current) -> Parsed {
        var dayBytes = Array(day.utf8)[...]
        var rest = bytes[...]
        if bytes.count >= 11, bytes[10] == UInt8(ascii: " "), isDay(bytes[0..<10]) {
            dayBytes = bytes[0..<10]
            rest = bytes[11...]
        }
        func number(_ slice: ArraySlice<UInt8>) -> Int { slice.reduce(0) { $0 * 10 + Int($1 - 0x30) } }
        var components = DateComponents()
        if isDay(dayBytes) {
            let at = dayBytes.startIndex
            components.year = number(dayBytes[at..<(at + 4)])
            components.month = number(dayBytes[(at + 5)..<(at + 7)])
            components.day = number(dayBytes[(at + 8)..<(at + 10)])
        }
        components.hour = 0
        components.minute = 0
        components.second = 0
        let at = rest.startIndex
        if rest.count >= 9, rest[at + 2] == UInt8(ascii: ":"), rest[at + 5] == UInt8(ascii: ":"), rest[at + 8] == UInt8(ascii: " "),
           [0, 1, 3, 4, 6, 7].allSatisfy({ (0x30...0x39).contains(rest[at + $0]) }) {
            components.hour = number(rest[at..<(at + 2)])
            components.minute = number(rest[(at + 3)..<(at + 5)])
            components.second = number(rest[(at + 6)..<(at + 8)])
            rest = rest[(at + 9)...]
        }
        let time = calendar.date(from: components) ?? Date(timeIntervalSince1970: 0)

        func text(_ slice: ArraySlice<UInt8>) -> String { String(decoding: slice, as: UTF8.self) }
        func nick(_ slice: ArraySlice<UInt8>) -> String? { slice.isEmpty ? nil : text(slice) }

        if rest.starts(with: "-!- ".utf8) {
            return Parsed(time: time, kind: .info, nick: nil, prefix: "", text: text(rest.dropFirst(4)))
        }
        if rest.first == UInt8(ascii: "<"), let close = find("> ", in: rest.dropFirst()) {
            var who = rest[(rest.startIndex + 1)..<close]
            var prefix = ""
            if let first = who.first, prefixes.contains(first) {
                prefix = text(who.prefix(1))
                // Nicks never start with these; with multi-prefix only the highest was logged.
                who = who.drop { prefixes.contains($0) }
            }
            return Parsed(time: time, kind: .message, nick: nick(who), prefix: prefix, text: text(rest[(close + 2)...]))
        }
        if rest.starts(with: "* ".utf8) {
            let after = rest.dropFirst(2)
            guard let space = after.firstIndex(of: UInt8(ascii: " ")) else {
                return Parsed(time: time, kind: .action, nick: nick(after), prefix: "", text: "")
            }
            return Parsed(time: time, kind: .action, nick: nick(after[..<space]), prefix: "", text: text(after[(space + 1)...]))
        }
        if rest.first == UInt8(ascii: "-"), let close = find("- ", in: rest.dropFirst()) {
            return Parsed(time: time, kind: .notice, nick: nick(rest[(rest.startIndex + 1)..<close]), prefix: "",
                          text: text(rest[(close + 2)...]))
        }
        return Parsed(time: time, kind: .info, nick: nil, prefix: "", text: text(rest))
    }

    /// Where the two-byte `marker` first starts in `bytes`.
    private static func find(_ marker: String, in bytes: ArraySlice<UInt8>) -> Int? {
        let m = Array(marker.utf8)
        var i = bytes.startIndex
        while i + 1 < bytes.endIndex {
            if bytes[i] == m[0] && bytes[i + 1] == m[1] { return i }
            i += 1
        }
        return nil
    }
}
