import Foundation
import IRCProtocol

/// Writes one plain-text log file per buffer per day:
/// `<directory>/<server>/<buffer>/<YYYY-MM-DD>.log`.
@MainActor
final class LogWriter {
    let directory: String
    let stripFormatting: Bool
    /// The most log files open at once. Every channel and query has its own file, and a flood
    /// of private messages from new nicks (or one nick renaming itself) would otherwise use up
    /// the process's file descriptors (256 by default on macOS), after which swirc could not
    /// even open a network connection. Past this, the least recently used file is closed; it is
    /// opened again if more lines come for it.
    let maxOpenFiles: Int
    /// Open files, with where the next line will go in each.
    private var handles: [String: (handle: FileHandle, lastUsed: Date, offset: Int)] = [:]
    /// Each buffer's folder, made once so that every line's `LogPosition` shares one string.
    private var folders: [BufferID: String] = [:]
    private var lastSweep = Date()
    /// Files whose failure has been reported; cleared when a write to the file works again.
    private var failedPaths: Set<String> = []
    /// Failures not yet shown to the user, oldest first.
    private var unreportedErrors: [String] = []

    init(directory: String, stripFormatting: Bool, maxOpenFiles: Int = 32) {
        self.directory = directory
        self.stripFormatting = stripFormatting
        self.maxOpenFiles = max(1, maxOpenFiles)
    }

    var openFileCount: Int { handles.count }

    /// The file a line for `buffer` arriving on `date` goes to; nil for buffers that are not logged.
    func path(for buffer: BufferID, name: String, date: Date) -> String? {
        folder(for: buffer).map { "\($0)/\(Self.day(date)).log" }
    }

    /// The folder with `buffer`'s day files; nil for buffers that are not logged.
    func folder(for buffer: BufferID) -> String? {
        if let folder = folders[buffer] { return folder }
        let folder: String
        switch buffer {
        case .status:
            folder = "\(directory)/@status"
        case .server(let server):
            folder = "\(directory)/\(Self.component(server))/@server"
        case .channel(let server, let channel):
            folder = "\(directory)/\(Self.component(server))/\(Self.component(channel))"
        case .query(let server, let nick):
            folder = "\(directory)/\(Self.component(server))/\(Self.component(nick))"
        case .channelList:
            return nil
        }
        // Queries from a flood of nicks come and go; past this, start over.
        if folders.count >= 4096 { folders.removeAll() }
        folders[buffer] = folder
        return folder
    }

    /// The day file of `date`, without `.log`.
    nonisolated static func day(_ date: Date) -> String {
        Client.formatTime(date, format: "%Y-%m-%d")
    }

    /// A safe single path component: no separators, no leading dot, no control characters.
    static func component(_ name: String) -> String {
        var cleaned = String(name.lowercased().unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == "\\" || scalar.value < 0x20 || (0x7F..<0xA0).contains(scalar.value) { return "_" }
            return Character(scalar)
        })
        if cleaned.hasPrefix(".") { cleaned = "_" + cleaned.dropFirst() }
        if cleaned.isEmpty { cleaned = "_" }
        return String(cleaned.prefix(120))
    }

    /// The line as written to the file for `day`. A line from another day is written with its
    /// date, so that it reads back with the right time.
    func format(_ line: Line, day: String? = nil) -> String {
        let sameDay = day.map { Self.day(line.time) == $0 } ?? true
        let time = Client.formatTime(line.time, format: sameDay ? "%H:%M:%S" : "%Y-%m-%d %H:%M:%S")
        let text = stripFormatting ? IRCFormatting.strip(line.text) : line.text
        let nick = (line.prefix) + (line.nick ?? "")
        let formatted: String
        switch line.kind {
        case .message: formatted = "\(time) <\(nick)> \(text)"
        case .action: formatted = "\(time) * \(line.nick ?? "") \(text)"
        case .notice: formatted = "\(time) -\(line.nick ?? "")- \(text)"
        default: formatted = "\(time) -!- \(text)"
        }
        return Self.terminalSafe(formatted, keepFormatting: !stripFormatting)
    }

    /// mIRC formatting codes, which terminals ignore.
    nonisolated static let formattingCodes: Set<UInt32> = [0x02, 0x03, 0x04, 0x0F, 0x11, 0x16, 0x1D, 0x1E, 0x1F]

    /// Makes a log line safe to print in a terminal. Anyone on IRC can put escape sequences in a
    /// message, and `cat`, `tail` or `grep` on a log would hand them to the terminal, which could
    /// retitle the window, fake screen content or write the clipboard. Control characters become
    /// visible symbols instead (ESC is written as ␛, C1 controls as �, a tab as a space). mIRC
    /// formatting codes stay when formatting is kept.
    nonisolated static func terminalSafe(_ text: String, keepFormatting: Bool) -> String {
        func unsafe(_ scalar: Unicode.Scalar) -> Bool {
            let v = scalar.value
            guard v < 0x20 || (0x7F..<0xA0).contains(v) else { return false }
            return !(keepFormatting && formattingCodes.contains(v))
        }
        guard text.unicodeScalars.contains(where: unsafe) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            guard unsafe(scalar) else {
                out.append(scalar)
                continue
            }
            switch scalar.value {
            case 0x09: out.append(" ")
            case 0..<0x20: out.append(Unicode.Scalar(0x2400 + scalar.value)!) // ␀ … ␟
            case 0x7F: out.append("\u{2421}") // ␡
            default: out.append("\u{FFFD}")
            }
        }
        return String(out)
    }

    /// Appends a line to the file of the day it arrived, `arrived`. Returns where it went, so
    /// that history can page into the logs from it; nil if it was not written.
    ///
    /// The day the line arrived, not the one its time says: a bouncer's backlog, a server clock
    /// that is off around midnight, or a time tag far in the future would otherwise add lines
    /// to an earlier or later file than the lines before them. With every file in arrival order,
    /// reading the files backwards gives lines in the order swirc got them, so history pages
    /// neither repeat nor skip lines that are still in memory.
    @discardableResult
    func write(_ line: Line, buffer: BufferID, name: String, arrived: Date = Date()) -> LogPosition? {
        guard let folder = folder(for: buffer) else { return nil }
        let day = Self.day(arrived)
        let path = "\(folder)/\(day).log"
        guard let (handle, offset) = handle(for: path) else { return nil }
        let data = Data((format(line, day: day) + "\n").utf8)
        defer { sweep() }
        do {
            try handle.write(contentsOf: data)
            failedPaths.remove(path)
            handles[path]?.offset = offset + data.count
            return LogPosition(folder: folder, day: day, offset: offset)
        } catch {
            fail(path, "Cannot write to log file \(path): \(error.localizedDescription)")
            try? handle.close()
            handles.removeValue(forKey: path)
            return nil
        }
    }

    /// The next failure to show the user, if any. Each file is reported once until it works again.
    func nextError() -> String? {
        unreportedErrors.isEmpty ? nil : unreportedErrors.removeFirst()
    }

    private func fail(_ path: String, _ message: String) {
        guard failedPaths.insert(path).inserted else { return }
        unreportedErrors.append(message + " (swirc keeps trying and won't repeat this message)")
    }

    /// The open file for `path` and the offset the next line will have.
    private func handle(for path: String) -> (FileHandle, Int)? {
        if var entry = handles[path] {
            entry.lastUsed = Date()
            handles[path] = entry
            return (entry.handle, entry.offset)
        }
        if handles.count >= maxOpenFiles, let oldest = handles.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
            try? oldest.value.handle.close()
            handles.removeValue(forKey: oldest.key)
        }
        let fm = FileManager.default
        let folder = (path as NSString).deletingLastPathComponent
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: path) {
                _ = fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            let end = Int(clamping: try handle.seekToEnd())
            handles[path] = (handle, Date(), end)
            return (handle, end)
        } catch {
            fail(path, "Cannot open log file \(path): \(error.localizedDescription)")
            return nil
        }
    }

    /// Closes files idle for five minutes.
    private func sweep() {
        let now = Date()
        guard now.timeIntervalSince(lastSweep) > 60 else { return }
        lastSweep = now
        for (path, entry) in handles where now.timeIntervalSince(entry.lastUsed) > 300 {
            try? entry.handle.close()
            handles.removeValue(forKey: path)
        }
    }

    func closeAll() {
        for entry in handles.values { try? entry.handle.close() }
        handles.removeAll()
    }
}
