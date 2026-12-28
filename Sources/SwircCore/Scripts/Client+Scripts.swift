import Foundation
import IRCProtocol
import LuaRuntime

/// Loads scripts, runs their code and shows their mistakes. `Client+ScriptAPI.swift` answers what
/// they ask for, and docs/scripting.md describes it for people who write them.
extension Client {
    /// How long a script may compute, in seconds of processor time: when it loads, which may read
    /// a lot of data, and when it handles something, which holds up typing.
    nonisolated static let scriptLoadLimit = 30.0
    nonisolated static let scriptCallLimit = 2.0
    /// How deep scripts may set off each other's handlers and commands.
    static let scriptMaxDepth = 10

    /// `scripts` next to the config file.
    var scriptFolder: String? {
        environment.configPath.map { (Config.expandPath($0) as NSString).deletingLastPathComponent + "/scripts" }
    }

    // MARK: Loading

    /// Loads the scripts named under `[scripts]`.
    func loadConfiguredScripts() {
        for name in config.scripts.load { reportingScriptErrors(to: .status) { try loadScript(name) } }
    }

    /// Runs `body` and shows what it throws in `buffer`. Returns whether it threw nothing.
    @discardableResult
    func reportingScriptErrors(to buffer: BufferID, _ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            self.error(buffer, "\(error)")
            return false
        }
    }

    func readScript(_ name: String) throws -> String {
        guard Script.isValidName(name) else {
            throw LuaError("\"\(name)\" is not a script name: use the name of a file in the scripts folder without .lua, made of letters, digits, - and _")
        }
        // One that reloads itself at the top would never finish.
        guard !scripts.loading.contains(name) else { throw LuaError("\(name) is still loading") }
        guard let scriptFolder else { throw LuaError("There is no config folder to load scripts from") }
        let path = "\(scriptFolder)/\(name).lua"
        guard let data = FileManager.default.contents(atPath: path) else { throw LuaError("Can't read the script \(path)") }
        guard let source = String(data: data, encoding: .utf8) else { throw LuaError("\(path) is not valid UTF-8") }
        return source
    }

    func loadScript(_ name: String) throws {
        let source = try readScript(name)
        guard scripts[name] == nil else { throw LuaError("\(name) is already loaded; /script reload \(name) loads it again") }
        let script = Script(name: name)
        let state = try LuaState { [weak self, unowned script] operation, arguments in
            guard let self else { return .nil }
            return try self.answer(script, operation, ScriptArguments(arguments))
        }
        script.state = state
        scripts.loaded.append(script)
        scripts.loading.insert(name)
        defer { scripts.loading.remove(name) }
        do {
            try state.run(scriptPrelude, name: "=swirc", [.string(name), .string(scriptFolder ?? "")], seconds: Self.scriptLoadLimit)
            try state.run(source, name: name + ".lua", seconds: Self.scriptLoadLimit)
        } catch {
            unloadScript(script)
            throw LuaError("Script \(name) not loaded: \(error)")
        }
        // It may have unloaded itself.
        guard scripts[name] === script else { return }
        scheduleStoreSave(script)
        let declared = Set(config.scriptSettings.filter { $0.script == name }.map(\.name))
        for key in config.scripts.values[name]?.keys ?? [] where !declared.contains(key) {
            error(.status, "scripts.\(name).\(key): the script has no such setting")
        }
        for server in servers.values { requestMissingHosts(server) }
    }

    /// Takes a script and everything it registered out of swirc.
    func unloadScript(_ script: Script) {
        saveStores(of: script)
        script.savingStores?.cancel()
        for timer in script.timers.values { timer.cancel() }
        script.timers.removeAll()
        scripts.handlers.removeAll { $0.script === script }
        for (name, command) in scripts.commands where command.script === script { scripts.commands[name] = nil }
        scripts.loaded.removeAll { $0 === script }
        // This also closes the files the script left open.
        script.state?.close()
    }

    func unloadAllScripts() {
        for script in scripts.loaded.reversed() { unloadScript(script) }
    }

    /// Follows a changed `scripts.load`. Returns what changed, for the user.
    func applyScripts(_ new: ScriptsConfig, replacing old: ScriptsConfig) -> [String] {
        var changes: [String] = []
        for name in old.load where !new.load.contains(name) {
            guard let script = scripts[name] else { continue }
            unloadScript(script)
            changes.append("Unloaded script \(name)")
        }
        for name in new.load where !old.load.contains(name) && scripts[name] == nil {
            if reportingScriptErrors(to: .status, { try loadScript(name) }) { changes.append("Loaded script \(name)") }
        }
        if new.values != old.values { changes.append("Script settings updated") }
        return changes
    }

    // MARK: Running

    /// Calls a function of a script. A mistake is shown, in `buffer` if one is given and else once
    /// in the status window, and gives nil. `id` is what the function was registered as: one that
    /// ran for too long is not called again.
    @discardableResult
    func callScript(_ script: Script, _ function: LuaFunction, _ arguments: [LuaValue] = [], id: Int? = nil,
                    errorsTo buffer: BufferID? = nil) -> LuaValue? {
        guard let state = script.state, !state.isClosed else { return nil }
        do {
            guard scripts.depth < Self.scriptMaxDepth else { throw LuaError("scripts set each other off more than \(Self.scriptMaxDepth) deep") }
            scripts.depth += 1
            defer { scripts.depth -= 1 }
            let result = try state.call(function, arguments, seconds: Self.scriptCallLimit)
            scheduleStoreSave(script)
            return result
        } catch {
            var message = "Script \(script.name): \(error)"
            if (error as? LuaError)?.timedOut == true, let id {
                scripts.remove(id, of: script)
                message += "; that part of it is now off (/script reload \(script.name) starts it again)"
            }
            if let buffer {
                self.error(buffer, message)
            } else if script.shownErrors.insert(message).inserted {
                self.error(.status, message)
            }
            return nil
        }
    }

    /// Tells the scripts that listen for `event`. `fields` are only made when one does.
    func tellScripts(_ event: ScriptEvent, _ server: ServerState, time: Date?, _ fields: @autoclosure () -> [String: LuaValue] = [:]) {
        let handlers = scripts.handlers(.event(event))
        guard !handlers.isEmpty else { return }
        let table = LuaValue.table(LuaTable(fields: scriptEvent(server, time: time, fields())))
        for handler in handlers where scripts.handlers.contains(where: { $0.id == handler.id }) {
            callScript(handler.script, handler.function, [table], id: handler.id)
        }
    }

    /// Tells scripts that a connection they heard of ended.
    func tellScriptsDisconnected(_ server: ServerState, reason: String) {
        guard server.scriptsToldConnected else { return }
        server.scriptsToldConnected = false
        tellScripts(.disconnect, server, time: nil, ["text": .string(reason)])
    }

    /// Runs `text` through the filters of a kind, each getting what the one before made of it.
    /// Nil when one dropped it.
    func filterThroughScripts(_ filter: ScriptFilter, _ text: String, _ server: ServerState, time: Date?,
                              _ fields: @autoclosure () -> [String: LuaValue]) -> String? {
        let handlers = scripts.handlers(.filter(filter))
        guard !handlers.isEmpty else { return text }
        var fields = scriptEvent(server, time: time, fields())
        var text = text
        for handler in handlers {
            fields["text"] = .string(text)
            switch callScript(handler.script, handler.function, [.table(LuaTable(fields: fields))], id: handler.id) {
            case .boolean(false)?: return nil
            // One message is one line.
            case .string(let changed)?: text = String(changed.map { $0.isNewline || $0 == "\0" ? " " : $0 })
            // It failed, which was shown, or it set `text` to something else.
            default: break
            }
        }
        return text
    }

    private func scriptEvent(_ server: ServerState, time: Date?, _ fields: [String: LuaValue]) -> [String: LuaValue] {
        var fields = fields
        fields["server"] = .string(server.name)
        fields["time"] = Self.scriptTime(time ?? environment.now())
        return fields
    }

    /// Seconds since 1970, as Lua's `os.time` counts.
    static func scriptTime(_ date: Date) -> LuaValue {
        .integer(Int64(exactly: date.timeIntervalSince1970.rounded(.down)) ?? 0)
    }

    /// Runs a script's command. Returns false when there is none by that name.
    func runScriptCommand(_ name: String, arguments: String, words: [String], server: ServerState?) -> Bool {
        guard let command = scripts.commands[name] else { return false }
        let out = outputBuffer
        var fields: [String: LuaValue] = [
            "name": .string(name),
            "text": .string(arguments),
            "args": .table(LuaTable(items: words.map { .string($0) })),
            // What it prints goes where it was typed, also after it has waited for something.
            "out": .integer(Int64(buffers[out]?.bid ?? 0)),
            "server": LuaValue(server?.name),
        ]
        if let server, let target = currentTarget, target.server == server.name, let buffer = buffers[target] {
            if target.isChannel { fields["channel"] = scriptChannel(server, buffer.name) }
            if target.isQuery { fields["user"] = scriptUser(server, IRCSource(nick: buffer.name)) }
        }
        callScript(command.script, command.function, [.table(LuaTable(fields: fields))], id: command.id, errorsTo: out)
        return true
    }

    // MARK: /script

    /// `/script list|load|unload|reload`.
    func commandScript(_ words: [String]) {
        let out = outputBuffer
        let names = Array(words.dropFirst())
        switch words.first?.lowercased() {
        case nil, "list":
            listScripts()
        case "load" where !names.isEmpty:
            for name in names {
                if reportingScriptErrors(to: out, { try loadScript(name) }) { info(out, "Loaded \(name)") }
            }
        case "unload" where !names.isEmpty:
            for name in names {
                guard let script = scripts[name] else { error(out, "No script \(name) is loaded"); continue }
                unloadScript(script)
                info(out, "Unloaded \(name)")
            }
        case "reload":
            for name in names.isEmpty ? scripts.loaded.map(\.name) : names {
                let reloaded = reportingScriptErrors(to: out) {
                    // One that can't be read keeps running.
                    _ = try readScript(name)
                    if let script = scripts[name] { unloadScript(script) }
                    try loadScript(name)
                }
                if reloaded { info(out, "Reloaded \(name)") }
            }
        default:
            error(out, "Usage: /script list, or /script load|unload|reload <name>")
        }
    }

    private func listScripts() {
        let out = outputBuffer
        for script in scripts.loaded {
            let commands = scripts.commands.filter { $0.value.script === script }.keys.sorted().map { "/" + $0 }
            info(out, script.name + (commands.isEmpty ? "" : ": " + commands.joined(separator: ", ")))
        }
        let others = scriptsInFolder().filter { scripts[$0] == nil }
        if !others.isEmpty { info(out, "Not loaded: " + others.joined(separator: ", ")) }
        if scripts.loaded.isEmpty, others.isEmpty { info(out, "No scripts in \(scriptFolder ?? "the config folder")") }
    }

    func scriptsInFolder() -> [String] {
        let files = scriptFolder.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0) } ?? []
        return files.filter { $0.hasSuffix(".lua") }.map { String($0.dropLast(4)) }.filter(Script.isValidName).sorted()
    }

    /// Completes `/script`, then the names each of its commands can take.
    func scriptCandidates(for word: String, line: String) -> [String] {
        let words = line.split(separator: " ").map { $0.lowercased() }
        let choices: [String]
        if words.count <= 2 {
            choices = ["list", "load", "reload", "unload"]
        } else {
            choices = words[1] == "load" ? scriptsInFolder().filter { scripts[$0] == nil } : scripts.loaded.map(\.name).sorted()
        }
        return choices.filter { $0.lowercased().hasPrefix(word.lowercased()) }
    }
}
