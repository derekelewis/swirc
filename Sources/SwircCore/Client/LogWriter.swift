import Foundation
import IRCProtocol

/// Writes one plain-text log file per buffer per day:
/// `<directory>/<server>/<buffer>/<YYYY-MM-DD>.log`.
@MainActor
final class LogWriter {
    let directory: String
    let stripFormatting: Bool
    private var handles: [String: (handle: FileHandle, lastUsed: Date)] = [:]
    private var lastSweep = Date()
    /// Files whose failure has been reported; cleared when a write to the file works again.
    private var failedPaths: Set<String> = []
    /// Failures not yet shown to the user, oldest first.
    private var unreportedErrors: [String] = []

    init(directory: String, stripFormatting: Bool) {
        self.directory = directory
        self.stripFormatting = stripFormatting
    }

    /// The file a line for `buffer` on `date` goes to; nil for buffers that are not logged.
    func path(for buffer: BufferID, name: String, date: Date) -> String? {
        let day = Client.formatTime(date, format: "%Y-%m-%d")
        switch buffer {
        case .status:
            return "\(directory)/@status/\(day).log"
        case .server(let server):
            return "\(directory)/\(Self.component(server))/@server/\(day).log"
        case .channel(let server, let channel):
            return "\(directory)/\(Self.component(server))/\(Self.component(channel))/\(day).log"
        case .query(let server, let nick):
            return "\(directory)/\(Self.component(server))/\(Self.component(nick))/\(day).log"
        case .channelList:
            return nil
        }
    }

    /// A safe single path component: no separators, no leading dot, no control characters.
    static func component(_ name: String) -> String {
        var cleaned = String(name.lowercased().unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == "\\" || scalar.value < 0x20 || scalar.value == 0x7F { return "_" }
            return Character(scalar)
        })
        if cleaned.hasPrefix(".") { cleaned = "_" + cleaned.dropFirst() }
        if cleaned.isEmpty { cleaned = "_" }
        return String(cleaned.prefix(120))
    }

    func format(_ line: Line) -> String {
        let time = Client.formatTime(line.time, format: "%H:%M:%S")
        let text = stripFormatting ? IRCFormatting.strip(line.text) : line.text
        let nick = (line.prefix) + (line.nick ?? "")
        switch line.kind {
        case .message: return "\(time) <\(nick)> \(text)"
        case .action: return "\(time) * \(line.nick ?? "") \(text)"
        case .notice: return "\(time) -\(line.nick ?? "")- \(text)"
        default: return "\(time) -!- \(text)"
        }
    }

    func write(_ line: Line, buffer: BufferID, name: String) {
        guard let path = path(for: buffer, name: name, date: line.time) else { return }
        guard let handle = handle(for: path) else { return }
        let data = Data((format(line) + "\n").utf8)
        do {
            try handle.write(contentsOf: data)
            failedPaths.remove(path)
        } catch {
            fail(path, "Cannot write to log file \(path): \(error.localizedDescription)")
            try? handle.close()
            handles.removeValue(forKey: path)
        }
        sweep()
    }

    /// The next failure to show the user, if any. Each file is reported once until it works again.
    func nextError() -> String? {
        unreportedErrors.isEmpty ? nil : unreportedErrors.removeFirst()
    }

    private func fail(_ path: String, _ message: String) {
        guard failedPaths.insert(path).inserted else { return }
        unreportedErrors.append(message + " (swirc keeps trying and won't repeat this message)")
    }

    private func handle(for path: String) -> FileHandle? {
        if var entry = handles[path] {
            entry.lastUsed = Date()
            handles[path] = entry
            return entry.handle
        }
        let fm = FileManager.default
        let folder = (path as NSString).deletingLastPathComponent
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: path) {
                _ = fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            try handle.seekToEnd()
            handles[path] = (handle, Date())
            return handle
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
