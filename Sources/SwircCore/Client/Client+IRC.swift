import Foundation
import IRCNetwork
import IRCProtocol
import LuaRuntime

extension Client {
    // MARK: Connection events

    func handle(_ event: ConnectionEvent, server name: String) {
        guard let server = servers[name] else { return }
        let serverBuffer = BufferID.server(name)
        switch event {
        case .connecting(let attempt):
            server.status = .connecting
            let address = "\(server.config.host):\(server.config.port)\(server.config.tls ? " (TLS)" : "")"
            info(serverBuffer, attempt == 1 ? "Connecting to \(address)…" : "Connecting to \(address)… (attempt \(attempt))")
        case .connected(let secure):
            server.status = .registering
            server.secure = secure
            info(serverBuffer, "Connected\(secure ? " with TLS" : ""); registering as \(config.resolvedIdentity(for: server.config).nick)…")
        case .lag(let lag):
            server.lag = lag
        case .disconnected(let reason, let reconnectIn):
            handleDisconnect(server, reason: reason, reconnectIn: reconnectIn)
        case .session(let sessionEvent):
            handle(sessionEvent, server: server)
        }
        requestRender()
    }

    func handleDisconnect(_ server: ServerState, reason: String, reconnectIn: Duration?) {
        let wasConnected = server.status == .connected
        for channel in server.channels.values {
            if channel.joined {
                info(.channel(server: server.name, name: server.fold(channel.name)), "Disconnected from \(server.name)")
            }
            channel.joined = false
            channel.members.removeAll()
            channel.invalidateSort()
        }
        server.notifyOnline.removeAll()
        server.isonTask?.cancel()
        server.isonTask = nil
        server.channelList.cancelFetch()
        server.lag = nil
        server.registeredAt = nil
        server.cycling.removeAll()
        defer {
            dropQueries(server)
            tellScriptsDisconnected(server, reason: reason)
        }

        let serverBuffer = BufferID.server(server.name)
        if let delay = reconnectIn {
            server.status = .waitingToReconnect(environment.now().addingTimeInterval(Double(delay.components.seconds)))
            let seconds = max(1, Int(delay.components.seconds))
            var text = "Disconnected: \(reason). Reconnecting in \(seconds)s (/disconnect to stop)."
            // Retries use the password they have: reading it again may run a command that asks
            // the user something, which must not happen every few minutes by itself.
            if server.loginFailed, server.config.sasl?.password != nil {
                text += " If the password changed, /connect \(server.name) or /reload reads it again."
            }
            error(serverBuffer, text)
        } else {
            server.status = .disconnected
            if server.userRequestedDisconnect && !wasConnected && reason == "Reconnect cancelled" {
                info(serverBuffer, "Stopped reconnecting.")
            } else if server.userRequestedDisconnect {
                info(serverBuffer, "Disconnected.")
            } else {
                error(serverBuffer, "Disconnected: \(reason). Use /connect \(server.name) to try again.")
            }
        }
    }

    func handle(_ event: SessionEvent, server: ServerState) {
        let serverBuffer = BufferID.server(server.name)
        switch event {
        case .capabilitiesChanged(let enabled):
            server.capabilities = enabled
        case .saslSucceeded(let account):
            server.account = account
            info(serverBuffer, "SASL authentication succeeded\(account.map { " as \u{02}\($0)\u{02}" } ?? "")")
        case .saslFailed(let reason):
            server.loginFailed = true
            // When the login is required the connection closes, and the "Disconnected" line says this.
            if server.config.sasl?.required != true { error(serverBuffer, reason) }
        case .registered(let nick):
            server.nick = nick
            server.status = .connected
            server.loginFailed = false
            server.registeredAt = environment.now()
            // A new connection starts without modes and not away.
            server.userModes = ""
            server.away = false
            info(serverBuffer, "Registered as \u{02}\(nick)\u{02}")
            if let away = server.awayMessage { send(server, IRCMessage("AWAY", away)) }
        case .isupportChanged(let isupport):
            server.isupport = isupport
        case .motdFinished:
            runPerform(server)
            autojoin(server)
            startNotify(server)
            server.scriptsToldConnected = true
            tellScripts(.connect, server, time: nil)
        case .pong:
            break
        case .loginRequired:
            break // The connection closes, and the "Disconnected" line gives the reason.
        case .message(let message):
            handle(message, server: server)
            tellScripts(.raw, server, time: message.serverTime, [
                "command": .string(message.command),
                "params": .table(LuaTable(items: message.params.map { .string($0) })),
                "user": message.source.map { scriptUser(server, $0) } ?? .nil,
            ])
        }
    }

    func runPerform(_ server: ServerState) {
        for line in server.config.perform {
            let expanded = line.replacingOccurrences(of: "$nick", with: server.nick)
            if expanded.hasPrefix("/") {
                runCommandLine(expanded, server: server)
            } else if let message = IRCMessage(parsing: expanded) {
                send(server, message)
            }
        }
    }

    /// Joins channels in as few JOIN lines as possible (keyed channels first, as JOIN requires).
    func autojoin(_ server: ServerState) {
        var seen: Set<String> = []
        let channels = server.rejoin.filter { seen.insert(server.fold($0.name)).inserted }
        guard !channels.isEmpty else { return }
        for message in Self.joinMessages(channels) { send(server, message) }
    }

    nonisolated static func joinMessages(_ channels: [(name: String, key: String?)]) -> [IRCMessage] {
        let ordered = channels.filter { $0.key != nil } + channels.filter { $0.key == nil }
        var messages: [IRCMessage] = []
        var names: [String] = []
        var keys: [String] = []
        var length = 0
        for channel in ordered {
            let extra = channel.name.utf8.count + 1 + (channel.key?.utf8.count ?? 0) + 1
            if length + extra > 400, !names.isEmpty {
                messages.append(keys.isEmpty ? IRCMessage("JOIN", names.joined(separator: ","))
                                : IRCMessage("JOIN", names.joined(separator: ","), keys.joined(separator: ",")))
                names = []
                keys = []
                length = 0
            }
            names.append(channel.name)
            if let key = channel.key { keys.append(key) }
            length += extra
        }
        if !names.isEmpty {
            messages.append(keys.isEmpty ? IRCMessage("JOIN", names.joined(separator: ","))
                            : IRCMessage("JOIN", names.joined(separator: ","), keys.joined(separator: ",")))
        }
        return messages
    }

    // MARK: Messages

    func channelID(_ server: ServerState, _ name: String) -> BufferID {
        .channel(server: server.name, name: server.fold(name))
    }

    func queryID(_ server: ServerState, _ nick: String) -> BufferID {
        .query(server: server.name, nick: server.fold(nick))
    }

    func handle(_ message: IRCMessage, server: ServerState) {
        let time = message.serverTime
        switch message.command {
        case "PRIVMSG", "NOTICE":
            handlePrivmsg(message, server: server, time: time)
        case "JOIN":
            handleJoin(message, server: server, time: time)
        case "PART":
            handlePart(message, server: server, time: time)
        case "KICK":
            handleKick(message, server: server, time: time)
        case "QUIT":
            handleQuit(message, server: server, time: time)
        case "NICK":
            handleNick(message, server: server, time: time)
        case "MODE":
            handleMode(message, server: server, time: time)
        case "TOPIC":
            guard let source = message.source, let name = message.param(0), let channel = server.channel(name) else { return }
            channel.topic = message.param(1)
            channel.topicSetBy = source.nick
            channel.topicTime = time ?? environment.now()
            addLine(channelID(server, name), kind: .topic,
                    text: "\u{02}\(source.nick)\u{02} changed the topic of \(channel.name) to: \(message.param(1) ?? "")\u{0F}", time: time)
            tellScripts(.topic, server, time: time, [
                "channel": scriptChannel(server, channel.name), "user": scriptUser(server, source, in: channel),
                "text": .string(message.param(1) ?? ""),
            ])
        case "INVITE":
            guard let source = message.source, let target = message.param(0), let channel = message.param(1),
                  !isIgnored(source) else { return }
            if server.isMe(target) {
                addLine(replyBuffer(for: server), kind: .info, text: "\u{02}\(source.nick)\u{02} invites you to \u{02}\(channel)\u{02}",
                        time: time, activity: .highlight)
                tellScripts(.invite, server, time: time, [
                    "channel": scriptChannel(server, channel), "user": scriptUser(server, source),
                ])
            } else if server.channel(channel) != nil {
                info(channelID(server, channel), "\(source.nick) invited \(target) to \(channel)", time: time)
            }
        case "AWAY":
            guard let source = message.source else { return }
            updateMembers(server, nick: source.nick) { $0.away = message.param(0) != nil }
            tellScripts(.away, server, time: time, ["user": scriptUser(server, source), "text": LuaValue(message.param(0))])
        case "ACCOUNT":
            guard let source = message.source else { return }
            let account = message.param(0)
            updateMembers(server, nick: source.nick) { $0.account = account == "*" ? nil : account }
        case "CHGHOST":
            guard let source = message.source else { return }
            if server.isMe(source.nick) {
                server.ownUser = message.param(0)
                server.ownHost = message.param(1)
            }
            updateMembers(server, nick: source.nick) {
                $0.user = message.param(0)
                $0.host = message.param(1)
            }
            tellScripts(.host, server, time: time, ["user": scriptUser(server, IRCSource(nick: source.nick))])
        case "ERROR":
            error(.server(server.name), "Server closed the link: \(message.params.last ?? "")")
        case "WALLOPS":
            addLine(.server(server.name), kind: .notice, nick: message.source?.nick ?? "wallops",
                    text: message.params.last ?? "", time: time)
        case "PING", "PONG", "CAP", "AUTHENTICATE", "BATCH", "TAGMSG", "SETNAME":
            break
        default:
            if message.isNumeric {
                handleNumeric(message, server: server, time: time)
            } else {
                info(.server(server.name), message.params.dropFirst().joined(separator: " "), time: time)
            }
        }
    }

    func updateMembers(_ server: ServerState, nick: String, _ change: (inout Member) -> Void) {
        let key = server.fold(nick)
        for channel in server.channels.values {
            if var member = channel.members[key] {
                change(&member)
                channel.members[key] = member
                channel.invalidateSort()
            }
        }
    }

    func isIgnored(_ source: IRCSource) -> Bool {
        state.ignores.contains { Self.mask($0, matches: source) }
    }

    /// A mask is a nick or `nick!user@host`, with * and ? for any text and any character.
    nonisolated static func mask(_ mask: String, matches source: IRCSource) -> Bool {
        if !mask.contains("!") && !mask.contains("@") { return Glob.match(mask, source.nick) }
        return Glob.match(mask, source.description)
    }

    func isHighlight(_ text: String, server: ServerState) -> Bool {
        let plain = IRCFormatting.strip(text).lowercased()
        let words = [server.nick] + config.notify.highlightWords
        return words.contains { word in !word.isEmpty && Self.containsWord(plain, word.lowercased()) }
    }

    nonisolated static func containsWord(_ text: String, _ word: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: word, range: searchStart..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex || !isWordCharacter(text[text.index(before: range.lowerBound)])
            let afterOK = range.upperBound == text.endIndex || !isWordCharacter(text[range.upperBound])
            if beforeOK && afterOK { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    nonisolated static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || "_-[]{}|^`\\".contains(c)
    }

    func handlePrivmsg(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let rawTarget = message.param(0), let text = message.param(1) else { return }
        let source = message.source ?? IRCSource(nick: server.config.host)
        if isIgnored(source) { return }
        let isNotice = message.command == "NOTICE"
        let (_, target) = server.isupport.splitStatusTarget(rawTarget)
        let toChannel = server.isupport.isChannel(target)
        let own = server.isMe(source.nick)

        if let ctcp = CTCPMessage(parsing: text), ctcp.command != "ACTION" || isNotice {
            if isNotice {
                addLine(replyBuffer(for: server), kind: .info,
                        text: "CTCP \(ctcp.command) reply from \u{02}\(source.nick)\u{02}: \(ctcp.argument ?? "")", time: time)
            } else if !own || server.isMe(target) {
                // Our own request seen again (a bouncer or echo-message) is not answered, but
                // one we sent to ourselves is.
                answerCTCP(ctcp, from: source, server: server, time: time)
            }
            return
        }

        var kind: LineKind = isNotice ? .notice : .message
        var body = text
        if let ctcp = CTCPMessage(parsing: text), ctcp.command == "ACTION" {
            kind = .action
            body = ctcp.argument ?? ""
        }
        if own { body = Self.hidingPassword(in: body, to: target) }
        // Scripts hear what others say; what the user sends goes through their "send" filters.
        func scriptFields() -> [String: LuaValue] {
            let channel = toChannel ? server.channel(target) : nil
            var fields: [String: LuaValue] = ["user": scriptUser(server, source, in: channel), "text": .string(body)]
            if toChannel { fields["channel"] = scriptChannel(server, channel?.name ?? target) }
            if kind == .action { fields["action"] = .boolean(true) }
            return fields
        }
        if !own {
            guard let filtered = filterThroughScripts(isNotice ? .notice : .message, body, server, time: time, scriptFields()) else { return }
            body = filtered
        }

        let destination: BufferID
        let bufferName: String
        var isPrivate = false
        var held = false
        if toChannel {
            destination = channelID(server, target)
            bufferName = server.channel(target)?.name ?? target
        } else if own {
            // Our own message echoed back (bouncer or echo-message): file it under the recipient.
            destination = queryID(server, target)
            bufferName = target
        } else if isNotice && (source.isServer || source.user == nil || server.status != .connected) {
            destination = .server(server.name)
            bufferName = server.name
        } else if isNotice && buffers[queryID(server, source.nick)] == nil {
            destination = .server(server.name)
            bufferName = server.name
        } else if buffers[queryID(server, source.nick)] == nil, !allowNewQuery(from: source.nick, server: server, time: time) {
            // A flood of new nicks: shown in the server window, without a window or a notification.
            destination = .server(server.name)
            bufferName = server.name
            held = true
        } else {
            destination = queryID(server, source.nick)
            bufferName = source.nick
            isPrivate = true
        }

        var prefix = ""
        if toChannel, let channel = server.channel(target) {
            let key = server.fold(source.nick)
            if var member = channel.members[key] {
                prefix = member.highestPrefix
                member.lastSpoke = time ?? environment.now()
                channel.members[key] = member
            }
        }

        let highlight = !own && !held && isHighlight(body, server: server)
        let activity: Activity? = (isPrivate && !own) ? .highlight : nil
        addLine(destination, kind: kind, nick: source.nick, prefix: prefix, text: body, time: time,
                highlight: highlight, own: own, activity: activity, bufferName: bufferName)
        let lineID = lineSequence

        if highlight || (isPrivate && !own && !isNotice) {
            let where_ = toChannel ? (server.channel(target)?.name ?? target) : "private message"
            if highlight && config.notify.highlightsToStatus && toChannel {
                addLine(.status, kind: .highlightCopy,
                        text: "[\(server.name)/\(where_)] <\(source.nick)> \(body)", time: time, activity: .highlight)
            }
            attention(for: destination,
                      title: toChannel ? "\(source.nick) in \(where_)" : "\(source.nick) (\(server.name))",
                      body: IRCFormatting.strip(body), reason: highlight ? .highlight : .private, line: lineID)
        }
        if !own { tellScripts(isNotice ? .notice : .message, server, time: time, scriptFields()) }
    }

    /// Whether a private message from `nick`, who has no query here, may open one. After
    /// `ui.new_queries_per_minute` new nicks in a minute, messages from more new nicks are held
    /// in the server window until a minute passes without any; nicks on the notify list always
    /// get a query. Announces the start of each hold once.
    func allowNewQuery(from nick: String, server: ServerState, time: Date?) -> Bool {
        let limit = config.ui.newQueriesPerMinute
        guard limit > 0 else { return true }
        if notifyNicks.contains(where: { server.fold($0) == server.fold(nick) }) { return true }
        if Self.withinRate(&server.newQueryAttempts, limit: limit, now: environment.now()) {
            server.holdingNewQueries = false
            return true
        }
        if !server.holdingNewQueries {
            server.holdingNewQueries = true
            addLine(.server(server.name), kind: .notify,
                    text: "Private message flood: more than \(limit) new nicks wrote to you within a minute. Messages from new nicks show here instead of opening windows until a minute passes without any. /query <nick> opens one.",
                    time: time)
        }
        return false
    }

    func answerCTCP(_ ctcp: CTCPMessage, from source: IRCSource, server: ServerState, time: Date?) {
        let answersVersion = config.ctcp.version
        let unanswered = ctcp.command == "VERSION" && !answersVersion ? " (not answered: [ctcp] version = true answers it)" : ""
        info(.server(server.name), "CTCP \u{02}\(ctcp.command)\u{02} request from \(source.nick)\(unanswered)", time: time)
        let now = environment.now()
        server.ctcpReplies.removeAll { now.timeIntervalSince($0) > 10 }
        guard server.ctcpReplies.count < 3 else { return }
        let reply: String?
        switch ctcp.command {
        case "VERSION":
            #if os(macOS)
            let os = "macOS"
            #else
            let os = "Linux"
            #endif
            reply = answersVersion ? "swirc \(swircVersion) (Swift, \(os))" : nil
        case "PING":
            reply = ctcp.argument ?? ""
        case "TIME":
            reply = Self.formatTime(now, format: "%a %b %d %H:%M:%S %Y")
        case "CLIENTINFO":
            reply = answersVersion ? "ACTION CLIENTINFO PING TIME VERSION" : "ACTION CLIENTINFO PING TIME"
        default:
            reply = nil
        }
        guard let reply else { return }
        server.ctcpReplies.append(now)
        send(server, IRCMessage("NOTICE", source.nick, CTCPMessage(command: ctcp.command, argument: reply).encoded))
    }

    func handleJoin(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let source = message.source, let name = message.param(0) else { return }
        let key = server.fold(name)
        let id = BufferID.channel(server: server.name, name: key)
        if server.isMe(source.nick) {
            let channel = server.channels[key] ?? ChannelState(name: name)
            server.channels[key] = channel
            channel.name = name
            channel.joined = true
            server.noteJoined(name)
            // The server sends these after a JOIN, but says nothing about a topic that is gone.
            channel.topic = nil
            channel.topicSetBy = nil
            channel.topicTime = nil
            channel.modes = ""
            channel.members.removeAll()
            channel.receivingNames = true
            channel.syncing = true
            channel.invalidateSort()
            if let user = source.user { server.ownUser = user }
            if let host = source.host { server.ownHost = host }
            let existed = buffers[id] != nil
            // /join -here: the window claims the channel before it would get a window of its own.
            let pendingHere = pendingJoinHere.removeValue(forKey: id)
            let here = pendingHere.flatMap { window(id: $0.window) }.flatMap { $0.isStatus ? nil : $0 }
            if let here, !existed, !here.contains(id, displayName: name),
               let pattern = BufferPattern(parsing: "channel:\(server.name)/\(name)") {
                here.patterns.append(pattern)
            }
            ensureBuffer(id, name: name)
            buffers[id]?.name = name
            addLine(id, kind: .join, text: "You have joined \u{02}\(name)\u{02}", time: time, activity: Activity.none)
            if let here {
                if existed { showChannel(id, name: name, server: server, in: here) }
                // A front-end's -here changes the window, not the terminal's focus or target.
                if pendingHere?.focus == true {
                    here.activeTarget = id
                    focus(here)
                }
            } else if !existed, let pending = pendingJoinFocus, pending.server == server.name, pending.channels.contains(key) {
                // Used once: a later JOIN of the same channel, such as a front-end's, leaves focus alone.
                forgetPendingJoinFocus(server, [name])
                if let window = windows(containing: id).first {
                    window.activeTarget = id
                    focus(window)
                }
            }
            channel.modesRequested = false
            channel.hostsRequested = false
            requestModesForVisibleChannels()
            tellScripts(.join, server, time: time, ["channel": scriptChannel(server, name), "user": scriptUser(server, source, in: channel)])
            return
        }
        guard let channel = server.channels[key] else { return }
        let account = message.params.count >= 3 && message.params[1] != "*" ? message.params[1] : nil
        channel.members[server.fold(source.nick)] = Member(nick: source.nick, prefixes: "", user: source.user,
                                                           host: source.host, account: account)
        channel.invalidateSort()
        let userHost = source.userHost.map { " [\($0)]" } ?? ""
        addLine(id, kind: .join, text: "\u{02}\(source.nick)\u{02}\(userHost) has joined \(channel.name)", time: time)
        tellScripts(.join, server, time: time, ["channel": scriptChannel(server, channel.name), "user": scriptUser(server, source, in: channel)])
    }

    func handlePart(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let source = message.source, let name = message.param(0) else { return }
        let key = server.fold(name)
        let id = BufferID.channel(server: server.name, name: key)
        guard let channel = server.channels[key] else { return }
        let reason = message.param(1).flatMap { $0.isEmpty ? nil : " [\($0)\u{0F}]" } ?? ""
        let leaving = scriptUser(server, source, in: channel)
        defer {
            tellScripts(.part, server, time: time, [
                "channel": scriptChannel(server, channel.name), "user": leaving, "text": LuaValue(message.param(1)),
            ])
        }
        if server.isMe(source.nick) {
            channel.joined = false
            if server.cycling.remove(key) != nil {
                // The JOIN that follows fills the same window.
                channel.members.removeAll()
                channel.invalidateSort()
                addLine(id, kind: .part, text: "You have left \(channel.name)\(reason)", time: time, activity: Activity.none)
                return
            }
            server.forgetChannel(name)
            addLine(id, kind: .part, text: "You have left \(channel.name)\(reason)", time: time, activity: Activity.none)
            server.channels.removeValue(forKey: key)
            removeBuffer(id)
            return
        }
        channel.members.removeValue(forKey: server.fold(source.nick))
        channel.invalidateSort()
        let userHost = source.userHost.map { " [\($0)]" } ?? ""
        addLine(id, kind: .part, text: "\u{02}\(source.nick)\u{02}\(userHost) has left \(channel.name)\(reason)", time: time)
    }

    func handleKick(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let source = message.source, let name = message.param(0), let victim = message.param(1),
              let channel = server.channel(name) else { return }
        let id = channelID(server, name)
        let reason = message.param(2).map { " [\($0)\u{0F}]" } ?? ""
        let kicked = scriptUser(server, IRCSource(nick: victim), in: channel)
        let by = scriptUser(server, source, in: channel)
        defer {
            tellScripts(.kick, server, time: time, [
                "channel": scriptChannel(server, channel.name), "user": kicked, "by": by,
                "text": LuaValue(message.param(2)),
            ])
        }
        if server.isMe(victim) {
            channel.joined = false
            server.forgetChannel(name)
            server.cycling.remove(server.fold(name))
            channel.members.removeAll()
            channel.invalidateSort()
            addLine(id, kind: .kick, text: "You were kicked from \(channel.name) by \u{02}\(source.nick)\u{02}\(reason)",
                    time: time, activity: .highlight)
            attention(for: id, title: "Kicked from \(channel.name)", body: "by \(source.nick)", line: lineSequence)
        } else {
            channel.members.removeValue(forKey: server.fold(victim))
            channel.invalidateSort()
            addLine(id, kind: .kick, text: "\u{02}\(victim)\u{02} was kicked from \(channel.name) by \u{02}\(source.nick)\u{02}\(reason)", time: time)
        }
    }

    func handleQuit(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let source = message.source, !server.isMe(source.nick) else { return }
        let key = server.fold(source.nick)
        let reason = message.param(0).map { " [\($0)\u{0F}]" } ?? ""
        let userHost = source.userHost.map { " [\($0)]" } ?? ""
        let text = "\u{02}\(source.nick)\u{02}\(userHost) has quit\(reason)"
        let leaving = scriptUser(server, source)
        let left = server.channels.values.filter { $0.members[key] != nil }.map { scriptChannel(server, $0.name) }
        for channel in server.channels.values where channel.members[key] != nil {
            channel.members.removeValue(forKey: key)
            channel.invalidateSort()
            addLine(channelID(server, channel.name), kind: .quit, text: text, time: time)
        }
        let query = queryID(server, source.nick)
        if buffers[query] != nil { addLine(query, kind: .quit, text: text, time: time) }
        tellScripts(.quit, server, time: time, [
            "user": leaving, "channels": .table(LuaTable(items: left)), "text": LuaValue(message.param(0)),
        ])
    }

    func handleNick(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let source = message.source, let newNick = message.param(0) else { return }
        let oldKey = server.fold(source.nick)
        let newKey = server.fold(newNick)
        let isMe = server.isMe(source.nick)
        if isMe {
            server.nick = newNick
            info(.server(server.name), "You are now known as \u{02}\(newNick)\u{02}", time: time)
        }
        let text = isMe ? "You are now known as \u{02}\(newNick)\u{02}"
                        : "\u{02}\(source.nick)\u{02} is now known as \u{02}\(newNick)\u{02}"
        for channel in server.channels.values {
            guard var member = channel.members.removeValue(forKey: oldKey) else { continue }
            member.nick = newNick
            channel.members[newKey] = member
            channel.invalidateSort()
            addLine(channelID(server, channel.name), kind: .nick, text: text, time: time, activity: isMe ? Activity.none : nil)
        }
        let oldQuery = BufferID.query(server: server.name, nick: oldKey)
        let newQuery = BufferID.query(server: server.name, nick: newKey)
        if !isMe, buffers[oldQuery] != nil {
            if oldKey != newKey, buffers[newQuery] == nil {
                renameBuffer(oldQuery, to: newQuery, name: newNick)
            } else {
                buffers[oldQuery]?.name = newNick
            }
            addLine(newQuery, kind: .nick, text: text, time: time, bufferName: newNick)
        }
        var renamed = source
        renamed.nick = newNick
        tellScripts(.nick, server, time: time, ["user": scriptUser(server, renamed), "old": .string(source.nick)])
    }

    func handleMode(_ message: IRCMessage, server: ServerState, time: Date?) {
        guard let target = message.param(0), let modes = message.param(1) else { return }
        let setter = message.source?.nick ?? server.name
        let description = message.params.dropFirst().joined(separator: " ")
        if !server.isupport.isChannel(target) {
            if server.isMe(target) {
                server.userModes = Self.applyFlags(modes, to: server.userModes)
                info(.server(server.name), "Mode change [\(description)] for user \(target)", time: time)
            }
            return
        }
        guard let channel = server.channel(target) else { return }
        var adding = true
        var argumentIndex = 2
        var flags = channel.modes
        for mode in modes {
            if mode == "+" { adding = true; continue }
            if mode == "-" { adding = false; continue }
            if server.isupport.isPrefixMode(mode) {
                guard let nick = message.param(argumentIndex) else { continue }
                argumentIndex += 1
                let key = server.fold(nick)
                if var member = channel.members[key], let symbol = server.isupport.symbol(forMode: mode) {
                    if adding {
                        if !member.prefixes.contains(symbol) {
                            member.prefixes = server.isupport.sortSymbols(member.prefixes + String(symbol))
                        }
                    } else {
                        member.prefixes.removeAll { $0 == symbol }
                    }
                    channel.members[key] = member
                    channel.invalidateSort()
                }
                continue
            }
            if server.isupport.modeTakesParameter(mode, adding: adding) {
                if mode == "k" { server.setChannelKey(channel.name, adding ? message.param(argumentIndex) : nil) }
                argumentIndex += 1
                if server.isupport.listModes.contains(mode) { continue }
            }
            flags = Self.applyFlags((adding ? "+" : "-") + String(mode), to: flags)
        }
        channel.modes = flags
        addLine(channelID(server, target), kind: .mode, text: "mode/\(channel.name) [\(description)] by \u{02}\(setter)\u{02}", time: time)
        tellScripts(.mode, server, time: time, [
            "channel": scriptChannel(server, channel.name), "text": .string(description),
            "user": scriptUser(server, message.source ?? IRCSource(nick: setter), in: channel),
        ])
    }

    /// Asks for the modes of channels on screen once per join (MODE #channel -> 324), so the
    /// status bar can show them without querying every autojoined channel at connect time.
    func requestModesForVisibleChannels() {
        for pane in panes {
            guard let window = window(id: pane.windowID), case .channel(let serverName, _)? = window.activeTarget,
                  let server = servers[serverName], server.status == .connected,
                  let name = window.activeTarget.flatMap({ buffers[$0]?.name }),
                  let channel = server.channel(name), channel.joined, !channel.modesRequested else { continue }
            channel.modesRequested = true
            server.connection?.send(IRCMessage("MODE", channel.name))
        }
    }

    nonisolated static func applyFlags(_ change: String, to current: String) -> String {
        var flags = Array(current.filter { $0 != "+" })
        var adding = true
        for c in change {
            if c == "+" { adding = true } else if c == "-" { adding = false } else if adding {
                if !flags.contains(c) { flags.append(c) }
            } else {
                flags.removeAll { $0 == c }
            }
        }
        return String(flags.sorted())
    }

    // MARK: Numerics

    func handleNumeric(_ message: IRCMessage, server: ServerState, time: Date?) {
        let serverBuffer = BufferID.server(server.name)
        let params = message.params
        let trailing = params.last ?? ""
        let reply = replyBuffer(for: server)
        func p(_ i: Int) -> String { i < params.count ? params[i] : "" }
        if takeQueryAnswer(message, server) { return }

        switch message.command {
        case "265" where params.count >= 4, "266" where params.count >= 4:
            // `<nick> 3 10 :Current local users 3, max 10`: the text already has the numbers.
            info(serverBuffer, trailing, time: time)
        case "001", "002", "003", "251", "252", "253", "254", "255", "265", "266", "250", "042":
            info(serverBuffer, params.dropFirst().joined(separator: " ").replacingOccurrences(of: " :", with: " "), time: time)
        case Numeric.umodeIs:
            server.userModes = Self.applyFlags(p(1), to: "")
            info(serverBuffer, "Your user mode is [\(p(1))]", time: time)
        case "004", "005":
            break
        case "375", "372", "376":
            info(serverBuffer, trailing, time: time)
        case "422":
            info(serverBuffer, trailing, time: time)
        case Numeric.away:
            let query = queryID(server, p(1))
            info(buffers[query] != nil ? query : reply, "\u{02}\(p(1))\u{02} is away: \(trailing)", time: time)
        case Numeric.unaway:
            server.away = false
            info(serverBuffer, trailing, time: time)
        case Numeric.nowAway:
            server.away = true
            info(serverBuffer, trailing, time: time)
        case Numeric.whoisUser, Numeric.whowasUser:
            info(reply, "\u{02}\(p(1))\u{02} [\(p(2))@\(p(3))]", time: time)
            info(reply, "  ircname  : \(trailing)", time: time)
        case Numeric.whoisServer:
            info(reply, "  server   : \(p(2)) [\(trailing)]", time: time)
        case Numeric.whoisOperator:
            info(reply, "  operator : \(trailing)", time: time)
        case Numeric.whoisIdle:
            let idle = Int(p(2)) ?? 0
            var text = "  idle     : \(Self.formatDuration(idle))"
            if let signon = Self.unixTime(p(3)) {
                text += ", signed on \(Self.formatTime(signon, format: "%Y-%m-%d %H:%M"))"
            }
            info(reply, text, time: time)
        case Numeric.whoisChannels:
            info(reply, "  channels : \(trailing)", time: time)
        case Numeric.whoisAccount:
            info(reply, "  account  : \(p(2))", time: time)
        case Numeric.whoisSecure:
            info(reply, "  secure   : \(trailing)", time: time)
        case Numeric.whoisCertFP:
            info(reply, "  certfp   : \(trailing)", time: time)
        case Numeric.whoisActually, Numeric.whoisHost, Numeric.whoisModes, Numeric.whoisSpecial, Numeric.whoisRegNick:
            info(reply, "  " + params.dropFirst(2).joined(separator: " "), time: time)
        case Numeric.endOfWhois, Numeric.endOfWhowas:
            info(reply, "End of WHOIS for \(p(1))", time: time)
        case Numeric.listStart:
            server.channelList.listStarted()
        case Numeric.list:
            if server.channelList.entries.isEmpty && !server.channelList.receiving { server.channelList.receiving = true }
            server.channelList.add(name: p(1), users: Int(p(2)) ?? 0, topic: Self.stripListModes(p(3)))
        case Numeric.listEnd:
            server.channelList.listEnded()
        case Numeric.channelModeIs:
            if let channel = server.channel(p(1)) {
                channel.modes = Self.applyFlags(p(2), to: "")
                info(channelID(server, p(1)), "mode/\(channel.name) [\(params.dropFirst(2).joined(separator: " "))]", time: time)
            }
        case Numeric.creationTime:
            if let created = Self.unixTime(p(2)) {
                let when = Self.formatTime(created, format: "%Y-%m-%d %H:%M")
                info(server.channel(p(1)) != nil ? channelID(server, p(1)) : reply, "Channel \(p(1)) created \(when)", time: time)
            }
        case Numeric.noTopic:
            info(server.channel(p(1)) != nil ? channelID(server, p(1)) : reply, "No topic set for \(p(1))", time: time)
        case Numeric.topic:
            if let channel = server.channel(p(1)) {
                channel.topic = trailing
                addLine(channelID(server, p(1)), kind: .topic, text: "Topic for \(channel.name): \(trailing)\u{0F}", time: time)
            } else {
                info(reply, "Topic for \(p(1)): \(trailing)", time: time)
            }
        case Numeric.topicWhoTime:
            if let channel = server.channel(p(1)) {
                let setter = IRCSource(parsing: p(2)).nick
                channel.topicSetBy = setter
                var text = "Topic set by \(setter)"
                if let setAt = Self.unixTime(p(3)) {
                    channel.topicTime = setAt
                    text += " [\(Self.formatTime(setAt, format: "%Y-%m-%d %H:%M"))]"
                }
                addLine(channelID(server, p(1)), kind: .topic, text: text, time: time)
            }
        case Numeric.inviting:
            info(reply, "Inviting \(p(1)) to \(p(2))", time: time)
        case Numeric.namReply:
            handleNames(channelName: p(2), names: trailing, server: server)
        case Numeric.endOfNames:
            finishNames(channelName: p(1), server: server, time: time)
        case Numeric.banList, Numeric.inviteList, Numeric.exceptList:
            var text = "\(p(1)): \(p(2))"
            if params.count > 4, let setAt = Self.unixTime(p(4)) {
                text += " set by \(IRCSource(parsing: p(3)).nick) [\(Self.formatTime(setAt, format: "%Y-%m-%d %H:%M"))]"
            }
            info(server.channel(p(1)) != nil ? channelID(server, p(1)) : reply, text, time: time)
        case Numeric.endOfBanList, Numeric.endOfInviteList, Numeric.endOfExceptList:
            info(server.channel(p(1)) != nil ? channelID(server, p(1)) : reply, trailing, time: time)
        case Numeric.whoReply:
            info(reply, "\(p(1)) \u{02}\(p(5))\u{02} \(p(6)) \(p(2))@\(p(3)) \(trailing)", time: time)
        case Numeric.endOfWho:
            info(reply, "End of WHO for \(p(1))", time: time)
        case Numeric.hostHidden:
            server.ownHost = p(1)
            info(serverBuffer, "\(p(1)) \(trailing)", time: time)
        case Numeric.ison:
            handleISON(trailing, server: server)
        case Numeric.monOnline:
            for entry in trailing.split(separator: ",") {
                let source = IRCSource(parsing: entry)
                setNotify(server: server, nick: source.nick, online: true, detail: source.userHost)
            }
        case Numeric.monOffline:
            for nick in trailing.split(separator: ",") {
                setNotify(server: server, nick: String(nick), online: false, detail: nil)
            }
        case Numeric.monListFull:
            error(serverBuffer, "The server's MONITOR list is full (\(p(1))); not all notify nicks are watched there.")
        case Numeric.monList, Numeric.endOfMonList:
            break
        case Numeric.loggedIn:
            info(serverBuffer, trailing, time: time)
        case Numeric.loggedOut:
            info(serverBuffer, trailing, time: time)
        case Numeric.saslSuccess, Numeric.saslFail, Numeric.saslTooLong, Numeric.saslAborted, Numeric.saslAlready, Numeric.nickLocked:
            break
        case Numeric.saslMechs:
            info(serverBuffer, "SASL mechanisms offered: \(p(1))", time: time)
        case Numeric.nicknameInUse, Numeric.erroneousNickname, Numeric.unavailResource:
            if server.status == .connected {
                error(reply, "\(p(1)): \(trailing)")
            } else {
                info(serverBuffer, "\(p(1)): \(trailing); trying another nick", time: time)
            }
        default:
            let text = params.dropFirst().joined(separator: " ")
            if Numeric.isError(message.command) {
                error(reply, text.replacingOccurrences(of: " :", with: ": "))
            } else {
                info(serverBuffer, text, time: time)
            }
        }
    }

    /// A Unix time from a server reply (`317`, `329`, `333`, ban lists), or nil unless it is a
    /// whole number of seconds from 1970 to the end of year 9999.
    nonisolated static func unixTime(_ text: String) -> Date? {
        guard let seconds = Int(text), (0...253_402_300_799).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// Strips the `[+nt]` mode prefix some servers put before LIST topics.
    nonisolated static func stripListModes(_ topic: String) -> String {
        guard topic.hasPrefix("[+"), let close = topic.firstIndex(of: "]") else { return topic }
        return String(topic[topic.index(after: close)...]).trimmingCharacters(in: .whitespaces)
    }

    nonisolated static func formatDuration(_ seconds: Int) -> String {
        let d = seconds / 86_400, h = (seconds % 86_400) / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        var parts: [String] = []
        if d > 0 { parts.append("\(d)d") }
        if h > 0 { parts.append("\(h)h") }
        if m > 0 { parts.append("\(m)m") }
        parts.append("\(s)s")
        return parts.joined(separator: " ")
    }

    func handleNames(channelName: String, names: String, server: ServerState) {
        guard let channel = server.channel(channelName) else {
            info(replyBuffer(for: server), "Names \(channelName): \(names)")
            return
        }
        if !channel.receivingNames {
            channel.receivingNames = true
            channel.membersBeforeNames = channel.members
            channel.members.removeAll()
        }
        for entry in names.split(separator: " ") {
            let (symbols, rest) = server.isupport.splitPrefixes(String(entry))
            let source = IRCSource(parsing: rest)
            guard !source.nick.isEmpty else { continue }
            let key = server.fold(source.nick)
            // Names often come without hosts, so keep what is known about people who are still here.
            var member = channel.members[key] ?? channel.membersBeforeNames[key] ?? Member(nick: source.nick, prefixes: "")
            member.nick = source.nick
            member.prefixes = server.isupport.sortSymbols(symbols)
            if source.user != nil { member.user = source.user }
            if source.host != nil { member.host = source.host }
            channel.members[key] = member
        }
        channel.invalidateSort()
    }

    func finishNames(channelName: String, server: ServerState, time: Date?) {
        guard let channel = server.channel(channelName) else { return }
        channel.receivingNames = false
        channel.membersBeforeNames.removeAll()
        channel.invalidateSort()
        requestMissingHosts(server)
        let key = server.fold(channelName)
        let id = channelID(server, channelName)
        let members = channel.sortedMembers(isupport: server.isupport)
        if server.printNames.remove(key) != nil {
            let list = members.map { $0.highestPrefix + $0.nick }.joined(separator: " ")
            info(id, "Users on \(channel.name): \(list)", time: time)
        }
        guard channel.syncing else { return }
        channel.syncing = false
        let ops = members.filter { m in m.prefixes.contains { "~&@".contains($0) } }.count
        let voices = members.filter { $0.prefixes.contains("+") && !$0.prefixes.contains { "~&@%".contains($0) } }.count
        info(id, "\(channel.name): \(members.count) nicks [\(ops) ops, \(voices) voices, \(members.count - ops - voices) normal]", time: time)
    }
}
