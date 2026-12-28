import Foundation
import LuaRuntime
import RelayServer

/// A table a script keeps with `swirc.store`.
final class ScriptStore {
    let name: String
    let path: String
    /// Returns the script's table as it is now.
    var contents: LuaFunction?
    /// The file as last read or written.
    var saved: Data

    init(name: String, path: String, saved: Data) {
        self.name = name
        self.path = path
        self.saved = saved
    }
}

extension Client {
    /// How long after a script ran its stores are saved, so that a busy channel isn't a write per line.
    static let storeSaveDelay: Duration = .seconds(5)

    // MARK: The script's own files

    /// The path of a file in the script's own folder, which only the user can read. A missing file
    /// is made, empty, so that a script can read it before it first writes it.
    func scriptFile(_ script: Script, _ name: String) throws -> String {
        let plain = name.unicodeScalars.allSatisfy { $0 != "/" && $0.value >= 0x20 && $0.value != 0x7F }
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 200, plain else {
            throw LuaError("\"\(name)\" can't be a file name: use a plain name, without folders")
        }
        guard let statePath = environment.statePath else { throw LuaError("there is no folder for files in this session") }
        let folder = "\((statePath as NSString).deletingLastPathComponent)/scripts/\(script.name)"
        let path = "\(folder)/\(name)"
        let manager = FileManager.default
        do {
            try manager.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw LuaError("can't make \(folder): \(error.localizedDescription)")
        }
        guard manager.fileExists(atPath: path)
                || manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw LuaError("can't make \(path)")
        }
        return path
    }

    // MARK: Stores

    func loadStore(_ script: Script, _ name: String) throws -> LuaValue {
        guard Script.isValidName(name) else { throw LuaError("\"\(name)\" can't be a store's name: use letters, digits, - and _") }
        let path = try scriptFile(script, name + ".json")
        guard let data = FileManager.default.contents(atPath: path) else { throw LuaError("can't read \(path)") }
        var contents = LuaValue.table(LuaTable())
        if !data.isEmpty {
            // Not overwritten: someone may want to mend it.
            guard let json = JSONValue.parse(String(decoding: data, as: UTF8.self)), let table = LuaValue(json).table else {
                throw LuaError("\(path) is damaged; mend or delete it")
            }
            contents = .table(table)
        }
        script.stores.append(ScriptStore(name: name, path: path, saved: data))
        return contents
    }

    /// Saves the script's stores in a while, unless that is already planned.
    func scheduleStoreSave(_ script: Script) {
        guard !script.stores.isEmpty, script.savingStores == nil else { return }
        script.savingStores = Task { [weak self, weak script] in
            do { try await Task.sleep(for: Self.storeSaveDelay) } catch { return } // unloaded, which saves them
            guard let script else { return }
            script.savingStores = nil
            self?.saveStores(of: script)
        }
    }

    /// Writes the stores that changed.
    func saveStores(of script: Script) {
        guard let state = script.state, !state.isClosed else { return }
        for store in script.stores {
            guard let contents = store.contents else { continue }
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(try state.call(contents, seconds: Self.scriptLoadLimit))
                guard data != store.saved else { continue }
                try data.write(to: URL(fileURLWithPath: store.path), options: .atomic)
                // An atomic write makes a new file.
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
                store.saved = data
            } catch {
                let reason = (error as? LuaError)?.message ?? error.localizedDescription
                let message = "Script \(script.name): the store \(store.name) is not saved: \(reason)"
                if script.shownErrors.insert(message).inserted { self.error(.status, message) }
            }
        }
    }

    // MARK: Past logs

    /// Hands every logged line to a script, oldest first. Days are read away from the main actor,
    /// and lines are handed over a few at a time, so typing goes on meanwhile.
    func readLogs(_ script: Script, _ arguments: ScriptArguments) throws -> LuaValue {
        let function = try arguments.function(0)
        let done = arguments[1].function
        let logs = PastLogs(directory: Config.expandPath(config.logging.directory),
                            // Folders are named after the server in lower case.
                            servers: Dictionary(serverOrder.map { (LogWriter.component($0), $0) }, uniquingKeysWith: { first, _ in first }))
        let id = scripts.nextID()
        script.timers[id] = Task { [weak self, weak script] in
            let days = await logs.days()
            for (day, files) in days {
                let lines = await logs.lines(of: files, day: day)
                var next = 0
                while next < lines.count {
                    guard let self, let script, !Task.isCancelled else { return }
                    let pause = ContinuousClock.now + .milliseconds(5)
                    while next < lines.count, ContinuousClock.now < pause {
                        // A mistake would be the same for every line.
                        guard self.callScript(script, function, [lines[next]], id: id) != nil, !Task.isCancelled else {
                            script.timers[id] = nil
                            return
                        }
                        next += 1
                    }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            guard let self, let script, !Task.isCancelled else { return }
            script.timers[id] = nil
            if let done { self.callScript(script, done) }
        }
        return .integer(Int64(id))
    }
}

/// The log files of every server, by day.
private struct PastLogs: Sendable {
    struct File: Sendable {
        var server: String
        var buffer: String
        var path: String
    }

    let directory: String
    /// Server names by the name of their folder.
    let servers: [String: String]

    @concurrent func days() async -> [(day: String, files: [File])] {
        func folders(in path: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
        }
        var days: [String: [File]] = [:]
        // The status window has copies of what other files have.
        for server in folders(in: directory) where server != "@status" {
            for buffer in folders(in: "\(directory)/\(server)") {
                let folder = "\(directory)/\(server)/\(buffer)"
                for day in LogReader.days(in: folder) {
                    days[day, default: []].append(File(server: servers[server] ?? server, buffer: buffer, path: "\(folder)/\(day).log"))
                }
            }
        }
        return days.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    @concurrent func lines(of files: [File], day: String) async -> [LuaValue] {
        var lines: [(time: Date, line: LuaValue)] = []
        for file in files {
            guard let data = FileManager.default.contents(atPath: file.path) else { continue }
            for bytes in data.split(separator: UInt8(ascii: "\n")) {
                let parsed = LogReader.parse(Array(bytes), day: day)
                let kind: String
                switch parsed.kind {
                case .message: kind = "message"
                case .action: kind = "action"
                case .notice: kind = "notice"
                default: kind = "event"
                }
                var fields: [String: LuaValue] = [
                    "server": .string(file.server), "buffer": .string(file.buffer), "kind": .string(kind),
                    "text": .string(parsed.text), "time": .integer(Int64(parsed.time.timeIntervalSince1970)),
                ]
                if let nick = parsed.nick { fields["nick"] = .string(nick) }
                lines.append((parsed.time, .table(LuaTable(fields: fields))))
            }
        }
        // Several files on one day: put together by time, and else in the order they were written.
        return lines.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element.line)
    }
}

// MARK: JSON

extension LuaValue {
    init(_ json: JSONValue) {
        switch json {
        case .null: self = .nil
        case .bool(let value): self = .boolean(value)
        case .int(let value): self = .integer(Int64(value))
        case .double(let value): self = .number(value)
        case .string(let value): self = .string(value)
        case .array(let items): self = .table(LuaTable(items: items.map { LuaValue($0) }))
        case .object(let fields): self = .table(LuaTable(fields: fields.mapValues { LuaValue($0) }))
        }
    }
}

extension LuaValue: Encodable {
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .nil: try container.encodeNil()
        case .boolean(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value):
            guard value.isFinite else { throw LuaError("it has a number that is not finite") }
            try container.encode(value)
        case .string(let value): try container.encode(value)
        case .function: throw LuaError("it has a function in it")
        case .table(let table):
            if table.items.isEmpty {
                try container.encode(table.fields)
            } else if table.fields.isEmpty {
                try container.encode(table.items)
            } else {
                throw LuaError("it has a table with both numbered items and names")
            }
        }
    }
}
