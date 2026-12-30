import Foundation
import IRCProtocol
import LuaRuntime
import TOML

/// What a script passed to one call. The messages it gets for a wrong one name what was expected.
struct ScriptArguments {
    let values: [LuaValue]

    init(_ values: [LuaValue]) { self.values = values }

    subscript(index: Int) -> LuaValue { index < values.count ? values[index] : .nil }

    /// Text, or a number as text, as Lua's own functions take it.
    func text(_ index: Int, _ what: String) throws -> String {
        switch self[index] {
        case .string(let text): return text
        case .integer(let number): return String(number)
        case .number(let number): return String(number)
        default: throw LuaError("\(what) must be text, not \(self[index].typeName)")
        }
    }

    func optionalText(_ index: Int, _ what: String) throws -> String? {
        self[index].isNil ? nil : try text(index, what)
    }

    func function(_ index: Int) throws -> LuaFunction {
        guard let function = self[index].function else { throw LuaError("a function is needed, not \(self[index].typeName)") }
        return function
    }

    /// A number swirc gave out. Scripts can change it, and 0 is never one.
    func id(_ index: Int) -> Int { self[index].double.flatMap { Int(exactly: $0) } ?? 0 }

    func seconds(_ index: Int) throws -> Double {
        // A year: Duration can't hold every number.
        guard let seconds = self[index].double, (0...31_536_000).contains(seconds) else {
            throw LuaError("the time must be a number of seconds, up to a year")
        }
        return seconds
    }
}

extension Client {
    private static let registeringOperations: Set = ["on", "filter", "command", "after", "every", "setting", "store.load", "logs"]

    /// Answers one `host(operation, ...)` of the prelude.
    func answer(_ script: Script, _ operation: String, _ arguments: ScriptArguments) throws -> LuaValue {
        // A script that unloads itself runs on to the end of the call, but nothing would take back
        // what it registers now.
        if Self.registeringOperations.contains(operation), scripts[script.name] !== script {
            throw LuaError("this script is no longer loaded")
        }
        switch operation {
        case "on":
            return register(script, .event(try scriptChoice(arguments)), try arguments.function(1))
        case "filter":
            return register(script, .filter(try scriptChoice(arguments)), try arguments.function(1))
        case "command":
            return try registerCommand(script, arguments)
        case "after", "every":
            return try startTimer(script, arguments, repeats: operation == "every")
        case "remove":
            scripts.remove(arguments.id(0), of: script)
        case "servers":
            return .table(LuaTable(items: serverOrder.map { .string($0) }))
        case "server":
            let name = try arguments.text(0, "the server name")
            return LuaValue(serverOrder.first { $0.lowercased() == name.lowercased() })
        case "users":
            let mask = try arguments.optionalText(0, "the mask")
            return .table(LuaTable(items: serverOrder.flatMap { servers[$0].map { scriptUsers($0, matching: mask) } ?? [] }))
        case "setting":
            try declareSetting(script, arguments)
        case "setting.get":
            return scriptSetting(script, try arguments.text(0, "the setting"))
        case "store.load":
            return try loadStore(script, try arguments.text(0, "the store's name"))
        case "store.watch":
            script.stores.first { $0.name == arguments[0].text }?.contents = try arguments.function(1)
        case "path":
            return .string(try scriptFile(script, try arguments.text(0, "the file name")))
        case "logs":
            return try readLogs(script, arguments)
        case "print":
            printFromScript(try arguments.text(0, "the text"), to: .status)
        case "notify":
            desktopNotify(title: try arguments.text(0, "the title"), body: try arguments.optionalText(1, "the text") ?? "")
        case "strip":
            return .string(IRCFormatting.strip(try arguments.text(0, "the text")))
        case "command.print":
            let bid = arguments.id(0)
            printFromScript(try arguments.text(1, "the text"), to: buffers.values.first { $0.bid == bid }?.id ?? .status)
        case "command.usage":
            let bid = arguments.id(0)
            guard let command = scripts.commands[try arguments.text(1, "the command")] else { break }
            error(buffers.values.first { $0.bid == bid }?.id ?? .status, "Usage: \(command.help.usage)")
        case "user.matches":
            let source = IRCSource(nick: try arguments.text(1, "the nick"), user: arguments[2].text, host: arguments[3].text)
            return .boolean(Self.mask(try arguments.text(0, "the mask"), matches: source))
        default:
            if operation.hasPrefix("server.") { return try answerServer(script, operation, arguments) }
            if operation.hasPrefix("channel.") { return try answerChannel(operation, arguments) }
            if operation.hasPrefix("user.") { return try answerUser(operation, arguments) }
            throw LuaError("swirc has no \(operation)")
        }
        return .nil
    }

    // MARK: Handlers

    private func scriptChoice<Choice: RawRepresentable & CaseIterable>(_ arguments: ScriptArguments) throws -> Choice
    where Choice.RawValue == String {
        let name = try arguments.text(0, "the name")
        guard let choice = Choice(rawValue: name) else {
            throw LuaError("there is no \"\(name)\"; use one of \(Choice.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return choice
    }

    private func register(_ script: Script, _ kind: Scripts.Handler.Kind, _ function: LuaFunction) -> LuaValue {
        let id = scripts.nextID()
        scripts.handlers.append(Scripts.Handler(id: id, kind: kind, script: script, function: function))
        return .integer(Int64(id))
    }

    private func registerCommand(_ script: Script, _ arguments: ScriptArguments) throws -> LuaValue {
        let name = Aliases.normalizedName(try arguments.text(0, "the command's name"))
        // The same names an alias can have.
        guard Aliases.problem(withName: name) == nil else { throw LuaError("\"\(name)\" can't be a command's name") }
        guard !Self.builtinCommandNames.contains(name) else { throw LuaError("/\(name) is one of swirc's own commands") }
        if let other = scripts.commands[name], other.script !== script {
            throw LuaError("/\(name) is already a command of the script \(other.script.name)")
        }
        let usage = try arguments.optionalText(1, "usage").map { " " + $0 } ?? ""
        let help = CommandHelp(names: [name], usage: "/\(name)\(usage)", summary: try arguments.optionalText(2, "help") ?? "From the script \(script.name)")
        let id = scripts.nextID()
        scripts.commands[name] = Scripts.Command(id: id, script: script, help: help, function: try arguments.function(3))
        return .integer(Int64(id))
    }

    private func startTimer(_ script: Script, _ arguments: ScriptArguments, repeats: Bool) throws -> LuaValue {
        // Often enough for anything, and it leaves time for the rest of swirc.
        let delay = Duration.seconds(max(repeats ? 0.1 : 0, try arguments.seconds(0)))
        let function = try arguments.function(1)
        let id = scripts.nextID()
        script.timers[id] = Task { [weak self, weak script] in
            repeat {
                do { try await Task.sleep(for: delay) } catch { return } // removed, or the script is gone
                guard let self, let script, !Task.isCancelled else { return }
                if !repeats { script.timers[id] = nil }
                self.callScript(script, function, id: id)
            } while repeats && !Task.isCancelled
        }
        return .integer(Int64(id))
    }

    // MARK: Settings

    private func declareSetting(_ script: Script, _ arguments: ScriptArguments) throws {
        let name = try arguments.text(0, "the setting's name")
        guard Script.isValidName(name) else { throw LuaError("\"\(name)\" can't be a setting's name: use letters, digits, - and _") }
        let kind: Setting.Kind
        let value: TOMLValue
        switch arguments[1] {
        case .boolean(let on): (kind, value) = (.onOff, .boolean(on))
        case .integer(let number): (kind, value) = (.number, .integer(number))
        case .string(let text): (kind, value) = (.text, .string(text))
        case .table(let table) where table.fields.isEmpty && table.items.allSatisfy { $0.text != nil }:
            (kind, value) = (.list, .array(table.items.map { .string($0.text ?? "") }))
        default:
            throw LuaError("the default of \(name) must be text, a whole number, true or false, or a list of text")
        }
        let setting = ScriptSetting(script: script.name, name: name, kind: kind, defaultValue: value,
                                    help: try arguments.optionalText(2, "the help"))
        config.declare(setting)
        if let written = config.scripts.values[script.name]?[name], !setting.accepts(written) {
            error(.status, "scripts.\(script.name).\(name): expected a value like \(value.source), got \(written.source); using the default")
        }
    }

    private func scriptSetting(_ script: Script, _ name: String) -> LuaValue {
        guard let setting = config.scriptSettings.first(where: { $0.script == script.name && $0.name == name }) else { return .nil }
        switch config.value(of: setting) {
        case .boolean(let on): return .boolean(on)
        case .integer(let number): return .integer(number)
        case .string(let text): return .string(text)
        case .array(let items):
            return .table(LuaTable(items: items.map { item in
                if case .string(let text) = item { return .string(text) } else { return .nil }
            }))
        default: return .nil
        }
    }

    // MARK: Servers

    private func scriptServer(_ arguments: ScriptArguments) throws -> ServerState {
        let name = try arguments.text(0, "the server")
        guard let server = servers[name] else { throw LuaError("the server \(name) is gone") }
        return server
    }

    /// The server, when something can be sent to it.
    private func connectedServer(_ arguments: ScriptArguments) throws -> ServerState {
        let server = try scriptServer(arguments)
        guard server.status == .connected else { throw LuaError("not connected to \(server.name)") }
        return server
    }

    private func answerServer(_ script: Script, _ operation: String, _ arguments: ScriptArguments) throws -> LuaValue {
        switch operation {
        case "server.get":
            guard let server = servers[try arguments.text(0, "the server")] else {
                return arguments[1].text == "connected" ? .boolean(false) : .nil
            }
            switch arguments[1].text {
            case "nick": return .string(server.nick)
            case "me": return scriptUser(server, IRCSource(nick: server.nick))
            case "connected": return .boolean(server.isConnected)
            case "network": return .string(server.networkName)
            case "account": return LuaValue(server.account)
            default: return .nil
            }
        case "server.channels":
            let server = try scriptServer(arguments)
            return .table(LuaTable(items: server.channels.values.filter(\.joined).map { scriptChannel(server, $0.name) }))
        case "server.channel":
            let server = try scriptServer(arguments)
            guard let channel = server.channel(try arguments.text(1, "the channel")), channel.joined else { return .nil }
            return scriptChannel(server, channel.name)
        case "server.users":
            let server = try scriptServer(arguments)
            return .table(LuaTable(items: scriptUsers(server, matching: try arguments.optionalText(1, "the mask"))))
        case "server.user":
            let server = try scriptServer(arguments)
            let nick = try arguments.text(1, "the nick")
            let key = server.fold(nick)
            guard server.isMe(nick) || server.channels.values.contains(where: { $0.members[key] != nil }) else { return .nil }
            return scriptUser(server, IRCSource(nick: nick))
        case "server.join":
            let server = try connectedServer(arguments)
            let name = try arguments.text(1, "the channel")
            let channel = server.isupport.isChannel(name) ? name : "#" + name
            let key = try arguments.optionalText(2, "the key").flatMap { $0.isEmpty ? nil : $0 }
            send(server, key.map { IRCMessage("JOIN", channel, $0) } ?? IRCMessage("JOIN", channel))
        case "server.run":
            let server = try scriptServer(arguments)
            try runFromScript(try arguments.text(1, "the command"), in: .server(server.name), server: server)
        case "server.send":
            let server = try connectedServer(arguments)
            let words = try (1..<max(2, arguments.values.count)).map { try arguments.text($0, "each part of the line") }
            send(server, IRCMessage(command: words[0], params: Array(words.dropFirst())))
        case "server.print":
            printFromScript(try arguments.text(1, "the text"), to: .server(try scriptServer(arguments).name))
        case "server.whois":
            let server = try connectedServer(arguments)
            sendScriptWhois(try arguments.text(1, "the nick"), server, script, try arguments.function(2))
        default:
            throw LuaError("swirc has no \(operation)")
        }
        return .nil
    }

    // MARK: Channels

    private func answerChannel(_ operation: String, _ arguments: ScriptArguments) throws -> LuaValue {
        let key = try arguments.text(1, "the channel")
        if operation == "channel.get" {
            guard let server = servers[try arguments.text(0, "the server")] else { return .nil }
            let channel = server.channel(key)
            switch arguments[2].text {
            case "joined": return .boolean(channel?.joined == true)
            case "topic": return LuaValue(channel?.topic)
            case "modes": return LuaValue(channel?.modes)
            case "key": return LuaValue(server.channelKey(key) ?? server.formerKeys[server.fold(key)])
            case "me": return scriptUser(server, IRCSource(nick: server.nick), in: channel)
            default: return .nil
            }
        }
        let server = try scriptServer(arguments)
        let id = channelID(server, key)
        switch operation {
        case "channel.print":
            printFromScript(try arguments.text(2, "the text"), to: buffers[id] != nil ? id : .server(server.name))
            return .nil
        case "channel.users":
            let mask = try arguments.optionalText(2, "the mask")
            guard let channel = server.channel(key) else { return .table(LuaTable()) }
            return .table(LuaTable(items: channel.members.values.compactMap { member in
                scriptUser(server, member, in: channel, matching: mask)
            }))
        case "channel.user":
            guard let channel = server.channel(key),
                  let member = channel.members[server.fold(try arguments.text(2, "the nick"))] else { return .nil }
            return scriptUser(server, member, in: channel, matching: nil) ?? .nil
        case "channel.run":
            guard buffers[id] != nil else { throw LuaError("\(key) is closed") }
            try runFromScript(try arguments.text(2, "the command"), in: id, server: server)
            return .nil
        default:
            break
        }

        // The rest needs us in the channel.
        if let problem = sendProblem(id) { throw LuaError(buffers[id] == nil ? "you are not on \(key)" : problem) }
        let name = buffers[id]?.name ?? key
        switch operation {
        case "channel.say", "channel.action", "channel.notice":
            for line in Self.scriptLines(try arguments.text(2, "the text")) {
                say(line, to: id, action: operation == "channel.action", notice: operation == "channel.notice", filtered: false)
            }
        case "channel.op", "channel.deop", "channel.voice", "channel.devoice":
            guard let nicks = arguments[2].table?.items.compactMap(\.text), !nicks.isEmpty else {
                throw LuaError("name a user or a nick")
            }
            changeMembership(server, name, String(operation.dropFirst("channel.".count)), nicks)
        case "channel.kick":
            let nick = try arguments.text(2, "who to kick")
            send(server, IRCMessage("KICK", name, nick, try arguments.optionalText(3, "the reason") ?? nick))
        case "channel.part":
            let reason = try arguments.optionalText(2, "the reason")
            send(server, reason.map { IRCMessage("PART", name, $0) } ?? IRCMessage("PART", name))
        default:
            throw LuaError("swirc has no \(operation)")
        }
        return .nil
    }

    // MARK: Users

    private func answerUser(_ operation: String, _ arguments: ScriptArguments) throws -> LuaValue {
        let nick = try arguments.text(1, "the nick")
        switch operation {
        case "user.channels":
            let server = try scriptServer(arguments)
            let key = server.fold(nick)
            return .table(LuaTable(items: server.channels.values.filter { $0.members[key] != nil }.map { scriptChannel(server, $0.name) }))
        case "user.print":
            let server = try scriptServer(arguments)
            let query = queryID(server, nick)
            printFromScript(try arguments.text(2, "the text"), to: buffers[query] != nil ? query : .server(server.name))
        case "user.say", "user.notice":
            let server = try connectedServer(arguments)
            let notice = operation == "user.notice"
            for line in Self.scriptLines(try arguments.text(2, "the text")) {
                let query = queryID(server, nick)
                if buffers[query] != nil {
                    say(line, to: query, notice: notice, filtered: false)
                } else {
                    sendWithoutWindow(line, to: nick, server, notice: notice, output: .server(server.name))
                }
            }
        default:
            throw LuaError("swirc has no \(operation)")
        }
        return .nil
    }

    // MARK: What scripts get

    func scriptChannel(_ server: ServerState, _ name: String) -> LuaValue {
        .table(LuaTable(fields: ["server": .string(server.name), "key": .string(server.fold(name)), "name": .string(name)]))
    }

    /// Who `source` is as far as swirc knows: from `channel`, or else from any channel they are in.
    func scriptUser(_ server: ServerState, _ source: IRCSource, in channel: ChannelState? = nil) -> LuaValue {
        guard !scripts.loaded.isEmpty else { return .nil }
        let key = server.fold(source.nick)
        let here = channel?.members[key]
        var user = here ?? Member(nick: source.nick, prefixes: "")
        if user.host == nil {
            let elsewhere = server.channels.values.compactMap { $0.members[key] }
            if let known = elsewhere.first(where: { $0.host != nil }) ?? elsewhere.first {
                user = known
                // Rank is for one channel.
                user.prefixes = here?.prefixes ?? ""
            }
        }
        user.nick = source.nick
        user.user = source.user ?? user.user
        user.host = source.host ?? user.host
        return scriptUser(server, user, in: channel, matching: nil) ?? .nil
    }

    /// A member as a script sees them, or nil when `mask` doesn't match.
    private func scriptUser(_ server: ServerState, _ member: Member, in channel: ChannelState?, matching mask: String?) -> LuaValue? {
        let me = server.isMe(member.nick)
        let user = member.user ?? (me ? server.ownUser : nil)
        let host = member.host ?? (me ? server.ownHost : nil)
        if let mask, !Self.mask(mask, matches: IRCSource(nick: member.nick, user: user, host: host)) { return nil }
        var fields: [String: LuaValue] = [
            "server": .string(server.name), "id": .string(server.fold(member.nick)), "nick": .string(member.nick),
            "me": .boolean(me), "away": .boolean(me ? server.away : member.away),
            "op": .boolean(member.prefixes.contains { "~&@".contains($0) }),
            "voice": .boolean(member.prefixes.contains("+")), "prefix": .string(member.highestPrefix),
        ]
        if let user { fields["user"] = .string(user) }
        if let host { fields["host"] = .string(host) }
        if let account = member.account ?? (me ? server.account : nil) { fields["account"] = .string(account) }
        return .table(LuaTable(fields: fields))
    }

    /// Everyone in our channels on a server, once each.
    private func scriptUsers(_ server: ServerState, matching mask: String?) -> [LuaValue] {
        var users: [String: Member] = [:]
        for channel in server.channels.values {
            for (key, member) in channel.members where users[key]?.host == nil {
                users[key] = member
                users[key]?.prefixes = ""
            }
        }
        return users.values.compactMap { scriptUser(server, $0, in: nil, matching: mask) }
    }

    // MARK: What scripts do

    static func scriptLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map(String.init)
    }

    private func printFromScript(_ text: String, to id: BufferID) {
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) { info(id, String(line)) }
    }

    /// Runs a command as if it was typed in `target`.
    private func runFromScript(_ line: String, in target: BufferID, server: ServerState) throws {
        guard line.hasPrefix("/"), !line.contains(where: \.isNewline) else {
            throw LuaError("run takes one command, such as \"/mode +i\"")
        }
        let outer = commandContext
        commandContext = CommandContext(origin: outer?.origin ?? .terminal, target: target)
        defer { commandContext = outer }
        runCommandLine(line, server: server)
    }
}
