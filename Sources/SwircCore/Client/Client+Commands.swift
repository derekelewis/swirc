import Foundation
import IRCProtocol

struct CommandHelp {
    let names: [String]
    let usage: String
    let summary: String
}

extension Client {
    static let commandHelp: [CommandHelp] = [
        CommandHelp(names: ["help"], usage: "/help [command]", summary: "List commands, or explain one"),
        CommandHelp(names: ["connect"], usage: "/connect [name | host [port] [-tls|-notls]]", summary: "Connect to a configured server or a new host"),
        CommandHelp(names: ["disconnect"], usage: "/disconnect [server] [message]", summary: "Quit a server and stop reconnecting"),
        CommandHelp(names: ["reconnect"], usage: "/reconnect [server]", summary: "Reconnect to a server"),
        CommandHelp(names: ["server"], usage: "/server add|modify|remove|list", summary: "Set up servers (see /help server); /server <host> is /connect"),
        CommandHelp(names: ["servers"], usage: "/servers", summary: "Show servers and their state"),
        CommandHelp(names: ["join", "j"], usage: "/join [-here] #channel[,#other] [key]", summary: "Join channels; -here shows them in this window"),
        CommandHelp(names: ["part", "leave"], usage: "/part [#channel] [reason]", summary: "Leave a channel"),
        CommandHelp(names: ["cycle"], usage: "/cycle [#channel]", summary: "Leave and rejoin a channel"),
        CommandHelp(names: ["msg", "m"], usage: "/msg <nick|#channel> <text>", summary: "Send a message"),
        CommandHelp(names: ["query", "q"], usage: "/query <nick> [text]", summary: "Open a private conversation window"),
        CommandHelp(names: ["me"], usage: "/me <action>", summary: "Send an action"),
        CommandHelp(names: ["notice"], usage: "/notice <target> <text>", summary: "Send a notice"),
        CommandHelp(names: ["ctcp"], usage: "/ctcp <target> <command> [args]", summary: "Send a CTCP request"),
        CommandHelp(names: ["say"], usage: "/say <text>", summary: "Send text to the current window, even if it starts with /"),
        CommandHelp(names: ["nick"], usage: "/nick <newnick>", summary: "Change your nick"),
        CommandHelp(names: ["topic", "t"], usage: "/topic [#channel] [text]", summary: "Show or set the topic"),
        CommandHelp(names: ["names"], usage: "/names [#channel]", summary: "List users in a channel"),
        CommandHelp(names: ["whois", "wi"], usage: "/whois <nick>", summary: "Show information about a user"),
        CommandHelp(names: ["whowas"], usage: "/whowas <nick>", summary: "Show information about a nick that left"),
        CommandHelp(names: ["who"], usage: "/who <mask>", summary: "List users matching a mask"),
        CommandHelp(names: ["mode"], usage: "/mode [target] <modes> [args]", summary: "Show or change modes"),
        CommandHelp(names: ["op", "deop", "voice", "devoice"], usage: "/op <nicks...>", summary: "Give or take channel operator or voice"),
        CommandHelp(names: ["kick", "k"], usage: "/kick <nick> [reason]", summary: "Kick a user from the channel"),
        CommandHelp(names: ["ban", "unban"], usage: "/ban <nick|mask>", summary: "Ban or unban a mask (a nick bans *!*@host)"),
        CommandHelp(names: ["kickban", "kb"], usage: "/kickban <nick> [reason]", summary: "Ban a user's host and kick them"),
        CommandHelp(names: ["invite"], usage: "/invite <nick> [#channel]", summary: "Invite a user"),
        CommandHelp(names: ["away"], usage: "/away [message]", summary: "Set or clear away (no message clears it)"),
        CommandHelp(names: ["back"], usage: "/back", summary: "Clear away"),
        CommandHelp(names: ["list"], usage: "/list [-min N] [-max N] [-sort users|name] [-cached] [filter]", summary: "Browse the server's channel list"),
        CommandHelp(names: ["window", "win", "w"], usage: "/window new|close|add|remove|name|list|goto|move|show|hide|only|next|prev|nicklist|target", summary: "Manage windows (see /help window)"),
        CommandHelp(names: ["close", "wc"], usage: "/close", summary: "Close the window (parts a channel, closes a query; a merged window keeps them)"),
        CommandHelp(names: ["clear"], usage: "/clear", summary: "Clear the window's scrollback"),
        CommandHelp(names: ["lastlog"], usage: "/lastlog [options] <text> [count]", summary: "Show the lines in this window that contain text (see /help lastlog)"),
        CommandHelp(names: ["notify"], usage: "/notify [add|del] [nick...]", summary: "Show or change the global notify list"),
        CommandHelp(names: ["ignore", "unignore"], usage: "/ignore [mask]", summary: "Ignore messages from a nick or nick!user@host mask"),
        CommandHelp(names: ["quote", "raw"], usage: "/quote <line>", summary: "Send a raw protocol line"),
        CommandHelp(names: ["echo"], usage: "/echo <text>", summary: "Print text in the current window"),
        CommandHelp(names: ["alias"], usage: "/alias [name [command]]", summary: "List aliases or define one (see /help alias)"),
        CommandHelp(names: ["unalias"], usage: "/unalias <name...>", summary: "Remove aliases"),
        CommandHelp(names: ["set"], usage: "/set [setting [value]]", summary: "Show or change settings (see /help set)"),
        CommandHelp(names: ["save"], usage: "/save", summary: "Write what /set and /server changed to config.toml"),
        CommandHelp(names: ["script"], usage: "/script [list|load|unload|reload] [name]", summary: "Show or manage Lua scripts (see /help script)"),
        CommandHelp(names: ["reload"], usage: "/reload", summary: "Read config.toml again and apply the changes (see /help reload)"),
        CommandHelp(names: ["relay"], usage: "/relay [kick <client id>]", summary: "Show relays and the front-ends attached to them, or disconnect one"),
        CommandHelp(names: ["quit", "exit"], usage: "/quit [message]", summary: "Quit all servers and exit"),
    ]

    static var commandNames: [String] { commandHelp.flatMap(\.names).sorted() }

    /// Where command output goes: the target, or the server or status buffer when there is none.
    var outputBuffer: BufferID {
        if let target = currentTarget, !target.isList { return target }
        if commandContext == nil, focusedWindow.isStatus { return .status }
        if let server = currentServer { return .server(server.name) }
        return .status
    }

    // MARK: Input

    /// Handles a submitted input line: a command, or text for the current window.
    func submit(_ line: String) {
        runningTerminalInput = true
        defer { runningTerminalInput = false }
        if case .channelList? = currentTarget, !line.hasPrefix("/") {
            joinSelectedListEntry()
            return
        }
        if line.isEmpty { return }
        if line.hasPrefix("//") {
            sendText(String(line.dropFirst()))
        } else if line.hasPrefix("/") {
            runCommandLine(line)
        } else {
            sendText(line)
        }
    }

    /// Sends text to the focused window's target.
    func sendText(_ text: String, action: Bool = false) {
        guard let target = currentTarget, target.acceptsMessages else {
            error(outputBuffer, "This window has no channel or query. Use /join, /query or /msg.")
            return
        }
        say(text, to: target, action: action)
    }

    /// Why messages cannot go to `target` now, or nil when they can.
    func sendProblem(_ target: BufferID) -> String? {
        guard let serverName = target.server, let server = servers[serverName], let buffer = buffers[target] else {
            return "That channel or query is closed"
        }
        guard server.status == .connected else { return "Not connected to \(server.name)" }
        if case .channel = target, server.channel(buffer.name)?.joined != true {
            return "You are not on \(buffer.name)"
        }
        return nil
    }

    /// Sends text to a channel or query and shows it. `filtered` is false for text that scripts
    /// send, which skips their "send" filters.
    func say(_ text: String, to target: BufferID, action: Bool = false, notice: Bool = false, filtered: Bool = true) {
        guard let serverName = target.server, let server = servers[serverName], let buffer = buffers[target] else { return }
        if let problem = sendProblem(target) {
            error(target, problem)
            return
        }
        guard let text = filtered ? filterSent(text, to: buffer.name, server, action: action) : text else { return }
        var prefix = ""
        if case .channel = target, let member = server.channel(buffer.name)?.members[server.fold(server.nick)] {
            prefix = member.highestPrefix
        }
        let overhead = action ? 9 : 0
        for chunk in MessageSplitter.split(text, maxBytes: server.messageBudget(target: buffer.name) - overhead) {
            let payload = action ? CTCPMessage(command: "ACTION", argument: chunk).encoded : chunk
            send(server, IRCMessage(notice ? "NOTICE" : "PRIVMSG", buffer.name, payload))
            addLine(target, kind: action ? .action : (notice ? .notice : .message), nick: server.nick, prefix: prefix,
                    text: Self.hidingPassword(in: chunk, to: buffer.name), own: true)
        }
    }

    /// What scripts' "send" filters make of text the user sends, or nil when one drops it.
    func filterSent(_ text: String, to target: String, _ server: ServerState, action: Bool = false) -> String? {
        filterThroughScripts(.send, text, server, time: nil, [
            server.isupport.isChannel(target) ? "channel" : "user":
                server.isupport.isChannel(target) ? scriptChannel(server, target) : scriptUser(server, IRCSource(nick: target)),
            "action": action ? .boolean(true) : .nil,
        ])
    }

    /// Sends text to someone without a window of their own, and shows it in `output`.
    func sendWithoutWindow(_ text: String, to target: String, _ server: ServerState, notice: Bool = false, output: BufferID) {
        for chunk in MessageSplitter.split(text, maxBytes: server.messageBudget(target: target)) {
            guard send(server, IRCMessage(notice ? "NOTICE" : "PRIVMSG", target, chunk)) else { return }
            let shown = Self.hidingPassword(in: chunk, to: target)
            addLine(output, kind: .info, text: notice ? "→ -\(target)- \(shown)" : "→ *\(target)* \(shown)")
        }
    }

    /// Gives or takes operator status or voice (`op`, `deop`, `voice`, `devoice`), several nicks to a line.
    func changeMembership(_ server: ServerState, _ channel: String, _ change: String, _ nicks: [String]) {
        let sign = change.hasPrefix("de") ? "-" : "+"
        let letter = change.hasSuffix("op") ? "o" : "v"
        let perLine = Int(server.isupport.tokens["MODES"] ?? "") ?? 3
        var remaining = nicks[...]
        while !remaining.isEmpty {
            let batch = remaining.prefix(max(1, perLine))
            remaining = remaining.dropFirst(batch.count)
            send(server, IRCMessage(command: "MODE", params: [channel, sign + String(repeating: letter, count: batch.count)] + batch))
        }
    }

    /// NickServ commands that take a password, on the services networks commonly run.
    private nonisolated static let passwordCommands: Set<String> = [
        "IDENTIFY", "ID", "LOGIN", "REGISTER", "GHOST", "RECOVER", "RELEASE", "REGAIN", "GROUP", "DROP", "SETPASS",
    ]

    /// What to show and log for `text` sent to `target`: a NickServ command that takes a
    /// password keeps its name and loses the rest, and anything else stays as it is.
    nonisolated static func hidingPassword(in text: String, to target: String) -> String {
        // Services also answer to NickServ@<their server>.
        guard target.prefix(while: { $0 != "@" }).lowercased() == "nickserv" else { return text }
        let words = text.split(separator: " ", maxSplits: 2)
        guard let command = words.first?.uppercased(), words.count > 1 else { return text }
        if passwordCommands.contains(command) { return "\(words[0]) ***" }
        if command == "SET", words.count > 2, ["PASSWORD", "PASS"].contains(words[1].uppercased()) {
            return "\(words[0]) \(words[1]) ***"
        }
        return text
    }

    // MARK: Commands

    func runCommand(_ line: String, server explicitServer: ServerState? = nil) {
        var body = Substring(line.dropFirst())
        let name = body.prefix { $0 != " " }.lowercased()
        body = body.dropFirst(name.count)
        let args = String(body.drop { $0 == " " })
        let words = args.split(separator: " ").map(String.init)
        if Self.terminalOnlyCommands.contains(name), refuseIfTerminalOnly(name) { return }
        let server = explicitServer ?? currentServer
        let out = outputBuffer

        func needServer() -> ServerState? {
            guard let server else {
                error(out, "No server. Use /connect first.")
                return nil
            }
            return server
        }
        func needChannel(_ given: String? = nil) -> (ServerState, String)? {
            guard let server = needServer() else { return nil }
            if let given, server.isupport.isChannel(given) { return (server, given) }
            if case .channel? = currentTarget, let target = currentTarget, target.server == server.name, let name = buffers[target]?.name {
                return (server, name)
            }
            error(out, "Not in a channel window; name the channel.")
            return nil
        }

        switch name {
        case "help":
            showHelp(words.first)
        case "connect":
            commandConnect(words)
        case "server":
            commandServer(words, args)
        case "disconnect":
            if let first = words.first, let named = servers[first] {
                disconnect(named, message: words.count > 1 ? words.dropFirst().joined(separator: " ") : nil)
            } else if let server = needServer() {
                disconnect(server, message: args.isEmpty ? nil : args)
            }
        case "reconnect":
            let target = words.first.flatMap { servers[$0] } ?? server
            guard let target else { error(out, "No server to reconnect"); return }
            if target.connection != nil, target.status == .connected || target.status == .registering {
                target.connection?.disconnect(quitMessage: "Reconnecting")
            }
            connect(target)
        case "servers":
            listServers()
        case "join", "j":
            let here = words.first?.lowercased() == "-here"
            let joinWords = here ? Array(words.dropFirst()) : words
            guard let server = needServer(), let first = joinWords.first else { error(out, "Usage: /join [-here] #channel [key]"); return }
            if here, contextWindow.isStatus {
                error(out, "The status window's contents are fixed; /join -here works in other windows (make one with /window new).")
                return
            }
            var names = first.split(separator: ",").map { n -> String in
                let s = String(n)
                return server.isupport.isChannel(s) ? s : "#" + s
            }
            var keys = joinWords.count > 1 ? joinWords[1].split(separator: ",").map(String.init) : []
            if here {
                // Channels already joined move into this window now; the rest when their JOIN arrives.
                let window = contextWindow
                var claimed: BufferID?
                for (i, n) in names.enumerated().reversed() {
                    let id = channelID(server, n)
                    if let channel = server.channel(n), channel.joined, buffers[id] != nil {
                        showChannel(id, name: channel.name, server: server, in: window)
                        claimed = id // the first one named, since this runs backwards
                        names.remove(at: i)
                        if i < keys.count { keys.remove(at: i) }
                    } else {
                        pendingJoinHere[id] = (window.id, focus: !isFrontEndCommand)
                    }
                }
                // The TUI goes to what it joined; a front-end's -here leaves its focus alone.
                if let claimed, !isFrontEndCommand {
                    window.activeTarget = claimed
                    focus(window)
                }
                if names.isEmpty { return }
            } else {
                // A plain /join cancels an earlier -here that never got its JOIN.
                for n in names { pendingJoinHere.removeValue(forKey: channelID(server, n)) }
            }
            if names.count == 1, let channel = server.channel(names[0]), channel.joined,
               let window = windows(containing: channelID(server, names[0])).first {
                // Joined already: the TUI goes there; a front-end has nothing to do.
                if !isFrontEndCommand {
                    window.activeTarget = channelID(server, names[0])
                    focus(window)
                }
                return
            }
            // The TUI's focus follows its own /join, never a front-end's.
            if isFrontEndCommand {
                forgetPendingJoinFocus(server, names)
            } else {
                pendingJoinFocus = (server.name, Set(names.map { server.fold($0) }))
            }
            send(server, keys.isEmpty ? IRCMessage("JOIN", names.joined(separator: ","))
                                      : IRCMessage("JOIN", names.joined(separator: ","), keys.joined(separator: ",")))
        case "part", "leave":
            if case .query? = currentTarget, words.first.map({ server?.isupport.isChannel($0) != true }) ?? true {
                if isFrontEndCommand, let target = currentTarget {
                    closeBuffer(target)
                } else {
                    closeWindowCommand(focusedWindow)
                }
                return
            }
            guard let (server, channel) = needChannel(words.first) else { return }
            let reason = words.first.map { server.isupport.isChannel($0) } == true ? words.dropFirst().joined(separator: " ") : args
            send(server, reason.isEmpty ? IRCMessage("PART", channel) : IRCMessage("PART", channel, reason))
        case "cycle":
            guard let (server, channel) = needChannel(words.first) else { return }
            if isFrontEndCommand { forgetPendingJoinFocus(server, [channel]) }
            let key = server.channelKey(channel)
            if server.channel(channel)?.joined == true, server.status == .connected {
                server.cycling.insert(server.fold(channel))
            }
            send(server, IRCMessage("PART", channel, "Cycling"))
            send(server, key.map { IRCMessage("JOIN", channel, $0) } ?? IRCMessage("JOIN", channel))
        case "msg", "m":
            guard let server = needServer(), words.count >= 2 else { error(out, "Usage: /msg <target> <text>"); return }
            let target = words[0]
            let text = String(args.dropFirst(target.count).drop { $0 == " " })
            let id = server.isupport.isChannel(target) ? channelID(server, target) : queryID(server, target)
            if buffers[id] != nil {
                say(text, to: id)
            } else {
                guard let text = filterSent(text, to: target, server) else { return }
                sendWithoutWindow(text, to: target, server, output: out)
            }
        case "query", "q":
            guard let server = needServer(), let nick = words.first else { error(out, "Usage: /query <nick> [text]"); return }
            let id = queryID(server, nick)
            ensureBuffer(id, name: nick)
            if !isFrontEndCommand, let window = windows(containing: id).first {
                window.activeTarget = id
                focus(window)
            }
            if words.count > 1 { say(words.dropFirst().joined(separator: " "), to: id) }
        case "me":
            guard !args.isEmpty else { error(out, "Usage: /me <action>"); return }
            sendText(args, action: true)
        case "say":
            sendText(args)
        case "notice":
            guard let server = needServer(), words.count >= 2 else { error(out, "Usage: /notice <target> <text>"); return }
            let text = String(args.dropFirst(words[0].count).drop { $0 == " " })
            guard send(server, IRCMessage("NOTICE", words[0], text)) else { return }
            addLine(out, kind: .info, text: "→ -\(words[0])- \(Self.hidingPassword(in: text, to: words[0]))")
        case "ctcp":
            guard let server = needServer(), words.count >= 2 else { error(out, "Usage: /ctcp <target> <command> [args]"); return }
            let argument = words.count > 2 ? words.dropFirst(2).joined(separator: " ") : nil
            guard send(server, IRCMessage("PRIVMSG", words[0], CTCPMessage(command: words[1], argument: argument).encoded)) else { return }
            info(out, "CTCP \(words[1].uppercased()) sent to \(words[0])")
        case "nick":
            guard let server = needServer(), let nick = words.first else { error(out, "Usage: /nick <newnick>"); return }
            send(server, IRCMessage("NICK", nick))
        case "topic", "t":
            let explicit = words.first.flatMap { w in server?.isupport.isChannel(w) == true ? w : nil }
            guard let (server, channel) = needChannel(explicit) else { return }
            let text = explicit != nil ? words.dropFirst().joined(separator: " ") : args
            if text.isEmpty {
                send(server, IRCMessage("TOPIC", channel))
            } else {
                send(server, IRCMessage("TOPIC", channel, text))
            }
        case "names":
            guard let (server, channel) = needChannel(words.first) else { return }
            server.printNames.insert(server.fold(channel))
            send(server, IRCMessage("NAMES", channel))
        case "whois", "wi":
            guard let server = needServer() else { return }
            let nick = words.first ?? (currentTarget?.isQuery == true ? buffers[currentTarget!]?.name : nil)
            guard let nick else { error(out, "Usage: /whois <nick>"); return }
            send(server, IRCMessage("WHOIS", nick, nick))
        case "whowas":
            guard let server = needServer(), let nick = words.first else { error(out, "Usage: /whowas <nick>"); return }
            send(server, IRCMessage("WHOWAS", nick))
        case "who":
            guard let server = needServer(), let mask = words.first else { error(out, "Usage: /who <mask>"); return }
            send(server, IRCMessage("WHO", mask))
        case "mode":
            guard let server = needServer() else { return }
            if words.isEmpty {
                guard let (server, channel) = needChannel() else { return }
                send(server, IRCMessage("MODE", channel))
            } else if words[0].hasPrefix("+") || words[0].hasPrefix("-") {
                guard let (server, channel) = needChannel() else { return }
                send(server, IRCMessage(command: "MODE", params: [channel] + words))
            } else {
                send(server, IRCMessage(command: "MODE", params: words))
            }
        case "op", "deop", "voice", "devoice":
            guard let (server, channel) = needChannel(), !words.isEmpty else { error(out, "Usage: /\(name) <nicks...>"); return }
            changeMembership(server, channel, name, words)
        case "kick", "k":
            guard let (server, channel) = needChannel(), let nick = words.first else { error(out, "Usage: /kick <nick> [reason]"); return }
            let reason = words.dropFirst().joined(separator: " ")
            send(server, IRCMessage("KICK", channel, nick, reason.isEmpty ? nick : reason))
        case "ban", "unban":
            guard let (server, channel) = needChannel(), let target = words.first else { error(out, "Usage: /\(name) <nick|mask>"); return }
            let mask = banMask(for: target, server: server, channel: channel)
            send(server, IRCMessage("MODE", channel, name == "ban" ? "+b" : "-b", mask))
        case "kickban", "kb":
            guard let (server, channel) = needChannel(), let nick = words.first else { error(out, "Usage: /kickban <nick> [reason]"); return }
            send(server, IRCMessage("MODE", channel, "+b", banMask(for: nick, server: server, channel: channel)))
            let reason = words.dropFirst().joined(separator: " ")
            send(server, IRCMessage("KICK", channel, nick, reason.isEmpty ? nick : reason))
        case "invite":
            guard let server = needServer(), let nick = words.first else { error(out, "Usage: /invite <nick> [#channel]"); return }
            let channel = words.count > 1 ? words[1] : (needChannel()?.1 ?? "")
            guard !channel.isEmpty else { return }
            send(server, IRCMessage("INVITE", nick, channel))
        case "away":
            guard !servers.isEmpty else { return }
            setAway(args.isEmpty ? nil : args)
        case "back":
            setAway(nil)
        case "list":
            commandList(words)
        case "window", "win", "w":
            commandWindow(words)
        case "close", "wc":
            closeWindowCommand(contextWindow)
        case "clear":
            focusedWindow.lines.removeAll()
            focusedWindow.scrollOffset = 0
        case "lastlog":
            commandLastlog(args)
        case "notify":
            commandNotify(words)
        case "ignore":
            if let mask = words.first {
                if !state.ignores.contains(mask) { state.ignores.append(mask) }
                saveState()
                info(out, "Ignoring \(mask)")
            } else {
                info(out, state.ignores.isEmpty ? "The ignore list is empty." : "Ignoring: \(state.ignores.joined(separator: ", "))")
            }
        case "unignore":
            guard let mask = words.first else { error(out, "Usage: /unignore <mask>"); return }
            state.ignores.removeAll { $0 == mask }
            saveState()
            info(out, "No longer ignoring \(mask)")
        case "quote", "raw":
            guard let server = needServer(), let message = IRCMessage(parsing: args) else { error(out, "Usage: /quote <line>"); return }
            send(server, message)
        case "echo":
            info(out, args)
        case "alias":
            commandAlias(args)
        case "unalias":
            removeAliases(words)
        case "set":
            commandSet(args)
        case "save":
            commandSave()
        case "reload":
            commandReload()
        case "script":
            commandScript(words)
        case "relay":
            commandRelay(words)
        case "quit", "exit":
            quitMessage = args.isEmpty ? nil : args
            environment.quit(0)
        default:
            if runScriptCommand(name, arguments: args, words: words, server: server) { return }
            error(out, "Unknown command /\(name). Type /help for a list.")
        }
    }

    /// Sets or clears away on every server. One that is not connected gets it when it connects.
    func setAway(_ message: String?) {
        for server in servers.values {
            if server.status == .connected {
                send(server, message.map { IRCMessage("AWAY", $0) } ?? IRCMessage("AWAY"))
            } else {
                server.awayMessage = message
            }
        }
    }

    func banMask(for target: String, server: ServerState, channel: String) -> String {
        if target.contains("!") || target.contains("@") { return target }
        if let member = server.channel(channel)?.members[server.fold(target)], let host = member.host {
            return "*!*@\(host)"
        }
        return "\(target)!*@*"
    }

    func showHelp(_ topic: String?) {
        let out = outputBuffer
        if let topic = topic?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
            let alias = aliases[topic]
            if let alias {
                info(out, "/\(topic) is an alias for: \(alias)")
            }
            guard let entry = Self.commandHelp.first(where: { $0.names.contains(topic) }) ?? scripts.commands[topic]?.help else {
                if alias == nil { error(out, "No help for \(topic)") }
                return
            }
            info(out, "\u{02}\(entry.usage)\u{02} — \(entry.summary)")
            if entry.names.count > 1 { info(out, "Aliases: " + entry.names.map { "/" + $0 }.joined(separator: ", ")) }
            if topic == "window" || topic == "win" || topic == "w" {
                for line in [
                    "/window new [name]      create an empty window",
                    "/window close           close this window; a merged window's channels and queries stay and get their own windows back",
                    "/window add <pattern>   show buffers matching a pattern here (channel:server/#name, query:server/nick, server:name, status; * and ? glob)",
                    "/window remove <pattern>",
                    "/window name <name>     rename the window",
                    "/window list            list windows and what they show",
                    "/window goto <n|name>   switch to a window",
                    "/window move <n>        move this window to position n",
                    "/window show <n>        split the screen and show window n below",
                    "/window hide            remove this split",
                    "/window only            show only this window",
                    "/window nicklist on|off show or hide the nick list here",
                    "/window target <name>   send typed text to this channel or query (Ctrl-X cycles)",
                ] { info(out, line) }
            }
            if topic == "reload" {
                for line in [
                    "Applied at once: [aliases], [ui], [notify], [logging], [scripts] and quit_message.",
                    "New [[servers]] are added and connect if autoconnect is set. Channels added to a server's",
                    "  channels are joined now. Other server changes and [identity] apply when it reconnects",
                    "  (/reconnect <server>), so no connection is dropped. Servers taken out of the file stay",
                    "  until you /server remove them. New [[windows]] are created; existing windows are left alone.",
                    "If the file has an error, nothing changes. /alias, /notify and /ignore changes are kept;",
                    "  /set and /server changes you did not /save are dropped.",
                ] { info(out, line) }
            }
            if topic == "script" {
                for line in [
                    "/script                      list the scripts that are loaded and the ones that aren't",
                    "/script load <name>          load a script: the file <name>.lua in \(scriptFolder ?? "the scripts folder")",
                    "/script unload <name>        take a script out, with its commands and everything else it added",
                    "/script reload [name]        load a script again after changing it, or all of them",
                    "/set scripts.load <names>    load these whenever swirc starts (/save keeps it)",
                    "/set scripts.<name>          show a script's settings",
                    "Scripts can read your files and run programs, so load only ones you trust.",
                    "docs/scripting.md describes how to write them.",
                ] { info(out, line) }
            }
            if topic == "server" {
                for line in [
                    "/server add [name] <host> [port] [-tls|-notls] [-noauto]",
                    "                                     set up a server; -noauto: don't connect when swirc starts",
                    "/server add <name>                   keep a server you reached with /connect",
                    "/server modify <name>                show what is set for a server",
                    "/server modify <name> <setting> <value>",
                    "                                     change it, such as nick, host, port or channels (/help set)",
                    "/server modify <name> -default <setting>",
                    "/server remove <name>                disconnect, close its windows and forget it",
                    "/server list                         show servers and their state, like /servers",
                    "/server <name or host>               the same as /connect",
                    "/save keeps the changes for next time; /reload goes back to the file.",
                    "TLS is used unless the port is 6667 or you say -notls.",
                ] { info(out, line) }
            }
            if topic == "set" || topic == "save" {
                for line in [
                    "/set                          list the settings",
                    "/set <text>                   list the settings with text in their name, such as /set ui or /set servers.libera",
                    "/set <setting> <value>        change a setting now; /save keeps it for next time",
                    "/set -default <setting>       go back to swirc's default",
                    "/save                         write the changes to config.toml, leaving the rest of the file as it is",
                    "On and off values are on or off. A list is words separated by spaces, with quotes around one that has",
                    "  a space in it: /set servers.libera.channels #swift \"#secret key\". \"\" is an empty value.",
                    "Connection settings, such as a nick or host, are used the next time the server connects (/reconnect <server>).",
                    "/reload drops changes you did not save. /server adds and removes servers. /notify and /alias change the notify list and aliases.",
                ] { info(out, line) }
            }
            if topic == "lastlog" {
                for line in [
                    "/lastlog <text>          show the lines in this window that contain text, ignoring case",
                    "/lastlog <text> <count>  only the last count of them (quote text that ends in a number: \"route 66\")",
                    "  -case                  match case",
                    "  -word                  match whole words only",
                    "  -regexp                the text is a regular expression: /lastlog -regexp ^<.?alice>",
                    "  -before N, -after N    also show N lines before or after each match (N defaults to 1)",
                    "  -N                     show N lines before and after each match",
                    "  -window <n|name>       search another window; the results still show here",
                    "  -count                 only say how many lines match",
                    "  -clear                 remove earlier /lastlog output from this window (and then search, given text)",
                    "  -force                 show more than \(Self.lastlogMaximumLines) lines",
                    "  --                     end of options, for text that starts with -",
                    "Lines are searched as they are shown, without the timestamp, so a nick also finds",
                    "  what that person said. Results are not logged; /lastlog -clear or /clear removes them.",
                ] { info(out, line) }
            }
            if topic == "alias" || topic == "unalias" {
                for line in [
                    "/alias                     list aliases (/alias <text> lists those starting with it)",
                    "/alias <name> <command>    define or change an alias; it is saved for next time",
                    "/unalias <name>            remove an alias (or /alias -<name>)",
                    "In the command, $0 to $9 are the words typed after the alias: /alias a1 /msg $0 hi there",
                    "  $1- is word 1 to the end, $1-3 words 1 to 3, $* all of them, $~ the last word",
                    "  $N is your nick, $C the current channel, $T the current channel or query, $$ a $",
                    "  ; separates commands (\\; for a literal ;); a command without / gets one",
                    "  if no $ argument is used, the words typed after the alias are added to the end",
                    "Aliases can also go in config.toml under [aliases]. An alias can use other aliases;",
                    "  one that reaches itself again runs the built-in command of that name.",
                ] { info(out, line) }
            }
            return
        }
        info(out, "Commands (type /help <command> for details):")
        for entry in Self.commandHelp {
            info(out, "  \(CharWidthPad.pad(entry.usage, 44)) \(entry.summary)")
        }
        info(out, "Keys: Alt-1..9/0 and Alt-q..o windows 1-19, Ctrl-N/Ctrl-P next/previous window, Alt-A next active window,")
        info(out, "      Ctrl-X cycle targets in a merged window, PgUp/PgDn scroll, Esc back to the bottom, Tab completes,")
        info(out, "      Shift-PgUp/PgDn or the mouse wheel over the nick list scroll the nick list,")
        info(out, "      Ctrl-B/C/_/]/V/O insert bold/color/underline/italic/reverse/reset, Ctrl-Z suspends, Ctrl-L redraws.")
        if !scripts.commands.isEmpty {
            info(out, "Commands of scripts:")
            for name in scripts.commands.keys.sorted() {
                guard let help = scripts.commands[name]?.help else { continue }
                info(out, "  \(CharWidthPad.pad(help.usage, 44)) \(help.summary)")
            }
        }
        let aliasNames = aliases.keys.sorted()
        if !aliasNames.isEmpty {
            info(out, "Aliases: " + aliasNames.map { "/" + $0 }.joined(separator: ", ") + " (/alias shows what they run)")
        }
    }

    func commandConnect(_ words: [String]) {
        let out = outputBuffer
        guard let first = words.first else {
            if let server = currentServer { connectUnlessConnected(server) } else { error(out, "Usage: /connect <server name | host [port] [-tls|-notls]>") }
            return
        }
        if let existing = servers[first] ?? servers.values.first(where: { $0.config.host.lowercased() == first.lowercased() }) {
            connectUnlessConnected(existing)
            return
        }
        var port: Int?
        var tls: Bool?
        var name: String?
        var i = 1
        while i < words.count {
            switch words[i] {
            case "-tls", "-ssl": tls = true
            case "-notls", "-nossl": tls = false
            case "-name": if i + 1 < words.count { name = words[i + 1]; i += 1 }
            default: if let n = Int(words[i]) { port = n }
            }
            i += 1
        }
        let useTLS = tls ?? Self.usesTLS(port: port)
        var serverName = name ?? Self.shortName(for: first)
        var suffix = 2
        while servers[serverName] != nil { serverName = "\(name ?? Self.shortName(for: first))\(suffix)"; suffix += 1 }
        var serverConfig = ServerConfig(name: serverName, host: first, port: port, tls: useTLS)
        serverConfig.autoconnect = false
        let server = addServer(serverConfig)
        server.rejoin = []
        if !isFrontEndCommand, let window = windows.first(where: { $0.isStatus }) { window.server = serverName }
        connect(server)
    }

    /// /connect to a server swirc knows. A link that is up, or coming up, is left alone, unless
    /// it is closing after a /disconnect.
    func connectUnlessConnected(_ server: ServerState) {
        if !server.userRequestedDisconnect {
            switch server.status {
            case .connected:
                info(outputBuffer, "Already connected to \(server.name). /reconnect \(server.name) starts over.")
                return
            case .connecting, .registering:
                info(outputBuffer, "Already connecting to \(server.name).")
                return
            case .disconnected, .waitingToReconnect:
                break
            }
        }
        connect(server)
    }

    /// `irc.libera.chat` -> `libera`.
    nonisolated static func shortName(for host: String) -> String {
        let labels = host.split(separator: ".").map(String.init)
        if labels.count >= 2, Int(labels[labels.count - 1]) == nil {
            let candidate = labels[labels.count - 2]
            return candidate.isEmpty ? host : candidate
        }
        return host
    }

    func commandList(_ words: [String]) {
        guard let server = currentServer else { error(outputBuffer, "No server. Use /connect first."); return }
        let list = server.channelList
        var query = ListQuery(sort: list.sort)
        var filter: [String] = []
        var cached = false
        var i = 0
        while i < words.count {
            switch words[i] {
            case "-min": if i + 1 < words.count { query.minUsers = Int(words[i + 1]) ?? 0; i += 1 }
            case "-max": if i + 1 < words.count { query.maxUsers = Int(words[i + 1]); i += 1 }
            case "-sort": if i + 1 < words.count { query.sort = ChannelListState.Sort(rawValue: words[i + 1].lowercased()) ?? .users; i += 1 }
            case "-cached": cached = true
            default: filter.append(words[i])
            }
            i += 1
        }
        query.filter = filter.joined(separator: " ")
        let fetch = !cached || list.entries.isEmpty
        if fetch, server.status != .connected {
            error(outputBuffer, "Not connected to \(server.name)")
            return
        }
        if isFrontEndCommand {
            // Front-ends filter the list with their own queries, so they fetch all of it, and
            // the TUI's browser keeps its filter and position. A fetch already running is enough.
            if list.receiving {
                info(outputBuffer, "The channel list of \(server.name) is on its way")
                return
            }
            if fetch {
                server.channelList.beginBackgroundFetch()
                send(server, IRCMessage("LIST"))
            }
            info(outputBuffer, fetch ? "Getting the channel list of \(server.name)"
                                     : "The channel list of \(server.name) has \(list.entries.count) channels")
            return
        }
        list.minUsers = query.minUsers
        list.maxUsers = query.maxUsers
        list.sort = query.sort
        list.filter = query.filter
        list.markDirty()
        let id = BufferID.channelList(server: server.name)
        ensureBuffer(id, name: "list:\(server.name)")
        if let window = windows(containing: id).first {
            window.activeTarget = id
            focus(window)
        }
        if fetch { fetchChannelList(server, minUsers: list.minUsers) }
    }

    /// Asks the server for its channel list, replacing what was there. With a minimum user
    /// count and ELIST U, the server leaves out smaller channels.
    func fetchChannelList(_ server: ServerState, minUsers: Int) {
        let list = server.channelList
        list.reset()
        list.receiving = true
        if minUsers > 0, server.isupport.listExtensions.contains("U") {
            send(server, IRCMessage("LIST", ">\(minUsers - 1)"))
        } else {
            send(server, IRCMessage("LIST"))
        }
    }

    func commandNotify(_ words: [String]) {
        let out = outputBuffer
        switch words.first?.lowercased() {
        case "add":
            for nick in words.dropFirst() { notifyAdd(nick) }
            info(out, "Notify list: \(notifyNicks.joined(separator: ", "))")
        case "del", "remove", "rm":
            for nick in words.dropFirst() { notifyRemove(nick) }
            info(out, notifyNicks.isEmpty ? "The notify list is empty." : "Notify list: \(notifyNicks.joined(separator: ", "))")
        default:
            let nicks = notifyNicks
            if nicks.isEmpty {
                info(out, "The notify list is empty. Add nicks with /notify add <nick> or [notify] nicks in the config.")
                return
            }
            for nick in nicks {
                let online = serverOrder.compactMap { name -> String? in
                    guard let s = servers[name], s.notifyOnline[s.fold(nick)] != nil else { return nil }
                    return name
                }
                info(out, online.isEmpty ? "\(nick): offline" : "\u{02}\(nick)\u{02}: online on \(online.joined(separator: ", "))")
            }
        }
    }

    // MARK: Windows

    /// Runs a /window subcommand on the focused window, or on a relay front-end's window. Front-ends
    /// share window definitions with the terminal, so they can change them, but not the
    /// terminal's focus, panes or nick list.
    func commandWindow(_ words: [String]) {
        let out = outputBuffer
        let window = contextWindow
        let rest = words.dropFirst().joined(separator: " ")
        let subcommand = words.first?.lowercased() ?? "list"
        if Self.terminalOnlyWindowCommands.contains(subcommand), refuseIfTerminalOnly("window \(subcommand)") { return }
        switch subcommand {
        case "new":
            let created = Window(id: nextWindowID, name: rest.isEmpty ? nil : rest, buffers: [], patterns: [], isStatus: false,
                                 capacity: config.ui.scrollbackLines)
            nextWindowID += 1
            windows.append(created)
            if isFrontEndCommand {
                info(out, "Created window \(windowNumber(created)). Add buffers with /window add channel:server/#name")
            } else {
                focus(created)
                info(.status, "Created window \(windowNumber(created)). Add buffers with /window add channel:server/#name")
            }
        case "close":
            closeWindowCommand(window)
        case "add":
            guard !window.isStatus else { error(out, "The status window's contents are fixed; make a new window with /window new."); return }
            guard let pattern = BufferPattern(parsing: rest) else {
                error(out, "Invalid pattern. Examples: channel:libera/#swift, channel:*/#rust*, query:*/*, server:libera")
                return
            }
            window.patterns.append(pattern)
            backfill(window)
            closeAutoWindowsClaimed(by: window)
            info(out, "Window \(windowNumber(window)) now shows \(rest)")
        case "remove":
            let before = window.patterns.count + window.buffers.count
            let wanted = rest.lowercased()
            window.patterns.removeAll { $0.description.lowercased() == wanted || BufferPattern(parsing: rest) == $0 }
            window.buffers.removeAll { id in
                let name = buffers[id]?.name ?? ""
                let typed = id.isChannel ? "channel:\(id.server ?? "")/\(name)" : (id.isQuery ? "query:\(id.server ?? "")/\(name)" : "")
                return id.description.lowercased() == wanted || typed.lowercased() == wanted
            }
            if window.patterns.count + window.buffers.count == before { error(out, "Nothing in this window matches \(rest)"); return }
            // Typed text must not go on to something the window no longer shows.
            if let target = window.activeTarget, !window.contains(target, displayName: buffers[target]?.name ?? "") {
                window.activeTarget = nil
            }
            backfill(window)
            for buffer in buffers.values.sorted(by: { $0.bid < $1.bid }) where windows(containing: buffer.id).isEmpty {
                ensureWindow(for: buffer.id)
            }
        case "name":
            window.name = rest.isEmpty ? nil : rest
        case "list":
            for (index, w) in windows.enumerated() {
                let contents: String
                if w.isStatus {
                    contents = "status and server messages"
                } else {
                    let names = w.buffers.map { label(for: $0) } + w.patterns.map { "\($0.kind.rawValue):\($0.server)/\($0.name)" }
                    contents = names.joined(separator: ", ")
                }
                info(out, "\(index + 1): \(w.name ?? windowTitle(w))  [\(contents)]")
            }
        case "goto":
            if let n = Int(rest) {
                focusWindow(number: n)
            } else if let target = windows.first(where: { ($0.name ?? windowTitle($0)).lowercased() == rest.lowercased() }) {
                focus(target)
            } else {
                error(out, "No window \(rest)")
            }
        case "move":
            guard let n = Int(rest), n >= 2, n <= windows.count, !window.isStatus,
                  let index = windows.firstIndex(where: { $0 === window }) else {
                error(out, "Usage: /window move <2-\(windows.count)>")
                return
            }
            windows.remove(at: index)
            windows.insert(window, at: n - 1)
        case "show":
            guard let n = Int(rest), n >= 1, n <= windows.count else { error(out, "Usage: /window show <number>"); return }
            let target = windows[n - 1]
            if let existing = panes.firstIndex(where: { $0.windowID == target.id }) {
                focusedPane = existing
            } else {
                panes.insert(Pane(windowID: target.id), at: focusedPane + 1)
                focusedPane += 1
            }
            target.activity = .none
        case "hide":
            guard panes.count > 1 else { error(out, "This is the only split."); return }
            panes.remove(at: focusedPane)
            focusedPane = min(focusedPane, panes.count - 1)
        case "only":
            panes = [Pane(windowID: window.id)]
            focusedPane = 0
        case "next":
            cycleWindow(1)
        case "prev":
            cycleWindow(-1)
        case "nicklist":
            switch rest.lowercased() {
            case "on": window.nicklistVisible = true
            case "off": window.nicklistVisible = false
            default: window.nicklistVisible = !(window.nicklistVisible ?? config.ui.nicklist)
            }
        case "target":
            guard let target = windowTargets(window).first(where: { (buffers[$0]?.name.lowercased() ?? "") == rest.lowercased() || label(for: $0).lowercased() == rest.lowercased() }) else {
                error(out, "No \(rest) in this window")
                return
            }
            window.activeTarget = target
        default:
            error(out, "Usage: /window new|close|add|remove|name|list|goto|move|show|hide|only|next|prev|nicklist|target")
        }
        requestRender()
    }

    /// Makes `window` show a channel from now on, as `/window add channel:server/#name` does,
    /// closing the channel's own window if it had one.
    func showChannel(_ id: BufferID, name: String, server: ServerState, in window: Window) {
        guard !window.contains(id, displayName: buffers[id]?.name ?? name),
              let pattern = BufferPattern(parsing: "channel:\(server.name)/\(name)") else { return }
        window.patterns.append(pattern)
        backfill(window)
        closeAutoWindowsClaimed(by: window)
    }

    /// Closes automatic windows whose buffer is now shown by a configured window.
    func closeAutoWindowsClaimed(by claimer: Window) {
        for w in windows where w !== claimer && !w.isStatus && w.patterns.isEmpty && w.buffers.count == 1 {
            let id = w.buffers[0]
            guard claimer.contains(id, displayName: buffers[id]?.name ?? "") else { continue }
            // A pane that showed the buffer (a front-end merged it) goes on showing it, in the
            // window that claimed it, with typed text still going to it.
            if !isVisible(claimer), let pane = panes.firstIndex(where: { $0.windowID == w.id }) {
                panes[pane].windowID = claimer.id
                claimer.activeTarget = id
            }
            closeWindow(w)
        }
    }

    /// /close: closes `window`. A window of one channel or query parts the channel or closes
    /// the query; a merged window closes and leaves its channels and queries as they are.
    func closeWindowCommand(_ window: Window) {
        guard !window.isStatus else { error(outputBuffer, "The status window cannot be closed."); return }
        if window.patterns.isEmpty, window.buffers.count == 1 {
            let id = window.buffers[0]
            switch id {
            case .channel(let serverName, _):
                if let server = servers[serverName], let name = buffers[id]?.name, server.channel(name)?.joined == true,
                   server.status == .connected {
                    send(server, IRCMessage("PART", name))
                    return // the PART reply closes the window
                }
                servers[serverName]?.channels.removeValue(forKey: servers[serverName]?.fold(buffers[id]?.name ?? "") ?? "")
                servers[serverName]?.forgetChannel(buffers[id]?.name ?? "")
                removeBuffer(id)
            case .query, .channelList:
                removeBuffer(id)
            default:
                closeWindow(window)
            }
            if windows.contains(where: { $0 === window }) { closeWindow(window) }
            return
        }
        // A merged window: close the view and leave its channels and queries as they are.
        let closed = "Closed window \(windowNumber(window))" + (window.name.map { " (\($0))" } ?? "")
        let rehomed = closeWindow(window)
        guard !rehomed.isEmpty else { return }
        let places = rehomed.map { id -> String in
            guard let home = windows(containing: id).first else { return label(for: id) }
            return home.isStatus ? "\(label(for: id)) is now in the status window"
                                 : "\(label(for: id)) is now window \(windowNumber(home))"
        }
        info(outputBuffer, closed + "; " + places.joined(separator: ", "))
    }

    func cycleWindow(_ step: Int) {
        guard let index = windows.firstIndex(where: { $0 === focusedWindow }) else { return }
        let next = (index + step + windows.count) % windows.count
        focus(windows[next])
    }

    func windowTitle(_ window: Window) -> String {
        if window.isStatus { return "status" }
        if let name = window.name { return name }
        if let target = window.activeTarget { return label(for: target) }
        return "(empty)"
    }
}

enum CharWidthPad {
    static func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
    }
}
