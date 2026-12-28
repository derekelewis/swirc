import Foundation
import IRCProtocol
import LuaRuntime

/// A WHO or WHOIS on its way. Servers answer in order and don't say who asked, so the user's own
/// are noted too: their answers are shown, and answers to a script's are not.
struct PendingQuery {
    enum Kind { case who, whois }

    let id: Int
    let kind: Kind
    /// Case-folded.
    let target: String
    /// Nil for the user's own.
    var asker: Asker?

    enum Asker {
        /// swirc itself, filling in the hosts of a channel's members for scripts.
        case hosts
        case script(Script, LuaFunction)
    }

    /// What a WHOIS said so far.
    var answer: [String: LuaValue] = [:]
}

extension Client {
    /// How long a script's query waits for an answer.
    static let queryTimeout: Duration = .seconds(60)
    /// Channels bigger than this are left alone: the answer would be long, and slow to arrive.
    static let hostRequestMaxMembers = 1000

    // MARK: Asking

    /// Notes a WHO or WHOIS that goes out.
    func noteQuery(_ message: IRCMessage, _ server: ServerState, asker: PendingQuery.Asker? = nil) {
        let kind: PendingQuery.Kind
        switch message.command {
        case "WHO": kind = .who
        case "WHOIS": kind = .whois
        default: return
        }
        // Answers name what was asked last: `WHOIS server nick` and `WHO mask`.
        guard let target = kind == .who ? message.param(0) : message.params.last else { return }
        let query = PendingQuery(id: scripts.nextID(), kind: kind, target: server.fold(target), asker: asker)
        server.queries.append(query)
        let id = query.id
        Task { [weak self, weak server] in
            try? await Task.sleep(for: Self.queryTimeout)
            guard let self, let server, let index = server.queries.firstIndex(where: { $0.id == id }) else { return }
            self.finishQuery(at: index, server, found: false)
        }
    }

    func sendScriptWhois(_ nick: String, _ server: ServerState, _ script: Script, _ function: LuaFunction) {
        noteQuery(IRCMessage("WHOIS", nick), server, asker: .script(script, function))
        send(server, IRCMessage("WHOIS", nick), noting: false)
    }

    /// Asks for the hosts of members the server gave without one, once per channel, when a script
    /// might want them. Most servers put hosts in the list of names, and this sends nothing.
    func requestMissingHosts(_ server: ServerState) {
        guard !scripts.loaded.isEmpty, server.isConnected else { return }
        for (key, channel) in server.channels where channel.joined && !channel.hostsRequested && !channel.receivingNames {
            guard channel.members.count <= Self.hostRequestMaxMembers,
                  channel.members.values.contains(where: { $0.host == nil && !server.isMe($0.nick) }) else { continue }
            channel.hostsRequested = true
            server.hostRequests.append(key)
        }
        sendNextHostRequest(server)
    }

    /// One at a time and with a pause between them, since servers count WHO against flood limits.
    private func sendNextHostRequest(_ server: ServerState) {
        guard server.hostPause == nil, server.isConnected,
              !server.queries.contains(where: { if case .hosts? = $0.asker { return true } else { return false } }) else { return }
        while !server.hostRequests.isEmpty {
            guard let channel = server.channels[server.hostRequests.removeFirst()], channel.joined else { continue }
            noteQuery(IRCMessage("WHO", channel.name), server, asker: .hosts)
            send(server, IRCMessage("WHO", channel.name), noting: false)
            return
        }
    }

    // MARK: Answers

    /// Takes the answers to scripts' queries. Returns false for what should be shown as usual.
    func takeQueryAnswer(_ message: IRCMessage, _ server: ServerState) -> Bool {
        guard !server.queries.isEmpty, let subject = message.param(1) else { return false }
        let target = server.fold(subject)
        func p(_ index: Int) -> LuaValue { LuaValue(message.param(index)) }

        switch message.command {
        case Numeric.whoReply:
            guard let query = server.queries.first(where: { $0.kind == .who }), case .hosts? = query.asker,
                  query.target == target, let nick = message.param(5) else { return false }
            updateMembers(server, nick: nick) {
                $0.user = message.param(2)
                $0.host = message.param(3)
                $0.away = message.param(6)?.hasPrefix("G") ?? $0.away
            }
            return true
        case Numeric.endOfWho:
            return endQuery(.who, target, server)
        case Numeric.endOfWhois:
            return endQuery(.whois, target, server)
        default:
            break
        }

        guard let index = server.queries.firstIndex(where: { $0.kind == .whois && $0.target == target }),
              case .script? = server.queries[index].asker else { return false }
        var answer: [String: LuaValue] = [:]
        switch message.command {
        case Numeric.whoisUser:
            answer = ["nick": p(1), "user": p(2), "host": p(3), "realname": LuaValue(message.params.last), "server": .string(server.name)]
        case Numeric.whoisServer: answer = ["node": p(2)]
        case Numeric.whoisOperator: answer = ["oper": .boolean(true)]
        case Numeric.whoisSecure: answer = ["secure": .boolean(true)]
        case Numeric.whoisAccount: answer = ["account": p(2)]
        case Numeric.away: answer = ["away": LuaValue(message.params.last)]
        case Numeric.whoisIdle:
            if let idle = message.param(2).flatMap({ Int64($0) }) { answer["idle"] = .integer(idle) }
            if let signon = message.param(3).flatMap(Self.unixTime) { answer["signon"] = Self.scriptTime(signon) }
        case Numeric.whoisChannels:
            // Several lines when there are many.
            var channels = server.queries[index].answer["channels"]?.table ?? LuaTable()
            channels.items += (message.params.last ?? "").split(separator: " ").map { .string(String($0)) }
            answer = ["channels": .table(channels)]
        case Numeric.whoisActually, Numeric.whoisHost, Numeric.whoisModes, Numeric.whoisSpecial, Numeric.whoisRegNick,
             Numeric.whoisCertFP, Numeric.noSuchNick:
            break
        default:
            return false
        }
        server.queries[index].answer.merge(answer) { _, new in new }
        return true
    }

    /// Ends the query an "end of" reply is about. The ones before it got no answer and won't.
    private func endQuery(_ kind: PendingQuery.Kind, _ target: String, _ server: ServerState) -> Bool {
        guard let query = server.queries.first(where: { $0.kind == kind && $0.target == target }) else { return false }
        while let index = server.queries.firstIndex(where: { $0.kind == kind }), server.queries[index].id != query.id {
            finishQuery(at: index, server, found: false)
        }
        if let index = server.queries.firstIndex(where: { $0.id == query.id }) { finishQuery(at: index, server, found: true) }
        return query.asker != nil
    }

    private func finishQuery(at index: Int, _ server: ServerState, found: Bool) {
        finish(server.queries.remove(at: index), server, found: found)
    }

    private func finish(_ query: PendingQuery, _ server: ServerState, found: Bool) {
        switch query.asker {
        case .script(let script, let function)?:
            // Someone who isn't there gets an end without a beginning.
            let answered = found && query.answer["nick"] != nil
            callScript(script, function, [answered ? .table(LuaTable(fields: query.answer)) : .nil])
        case .hosts?:
            server.hostPause = Task { [weak self, weak server] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return } // disconnected
                guard let self, let server else { return }
                server.hostPause = nil
                self.sendNextHostRequest(server)
            }
        case nil:
            break
        }
    }

    /// Nothing asked on a connection that ended gets an answer.
    func dropQueries(_ server: ServerState) {
        server.hostRequests.removeAll()
        let unanswered = server.queries
        server.queries.removeAll()
        for query in unanswered { finish(query, server, found: false) }
        server.hostPause?.cancel()
        server.hostPause = nil
    }
}
