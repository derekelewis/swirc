import Foundation
import RelayProtocol
import RelayServer

/// The client as the core that relays serve: every relay shares this one, so front-ends on
/// any relay see the same buffers and read markers.
extension Client: RelayHost {
    public var relayRunID: String { runID }
    public var relaySoftwareVersion: String { swircVersion }
    public var relayLastLine: Int { lineSequence }

    public func relaySubscribe(_ observer: @escaping @MainActor (Relay.Event) -> Void) -> Int {
        addCoreObserver(observer)
    }

    public func relayUnsubscribe(_ id: Int) {
        removeCoreObserver(id)
    }

    public func relaySnapshot(lines: Int, after: [Int: Int]) -> Relay.Snapshot {
        coreSnapshot(lines: lines, after: after)
    }

    public func relayHistory(bid: Int, before: RelayHistoryStart?, limit: Int) -> Result<RelayHistoryPage, RelayRequestError> {
        guard let buffer = buffer(bid: bid) else { return .failure(.noSuchBuffer(bid)) }
        return history(of: buffer, before: before, limit: max(1, limit))
    }

    public func relayInput(bid: Int, wid: Int?, text: String, literal: Bool, client: Int) -> RelayRequestError? {
        guard let buffer = buffer(bid: bid) else { return .noSuchBuffer(bid) }
        guard let refusal = runFrontEndInput(text, in: buffer.id, window: wid, from: client, literal: literal) else { return nil }
        if refusal == .noSuchBuffer { return .noSuchBuffer(bid) }
        if refusal == .noSuchWindow, let wid { return RelayRequestError(code: refusal.code, message: "No window \(wid)") }
        return RelayRequestError(code: refusal.code, message: refusal.message)
    }

    public func relayMarkRead(bid: Int, line: Int) -> RelayRequestError? {
        guard let buffer = buffer(bid: bid) else { return .noSuchBuffer(bid) }
        if markRead(buffer.id, upTo: line) { requestRender() }
        return nil
    }

    public func relayMembers(bid: Int) -> Result<[Relay.Member], RelayRequestError> {
        guard let buffer = buffer(bid: bid) else { return .failure(.noSuchBuffer(bid)) }
        guard buffer.id.isChannel else { return .failure(.badRequest("Buffer \(bid) is not a channel")) }
        // Changes not yet sent go out first, so no member event after the answer repeats
        // what it already holds.
        flushCoreEvents()
        return .success(relayMembers(of: buffer))
    }

    public func relayOpenQuery(server serverName: String, nick: String) -> Result<Int, RelayRequestError> {
        guard let server = servers[serverName] else { return .failure(.badRequest("No server \(serverName)")) }
        let limit = server.isupport.nickLength.map { max($0, 32) } ?? 64
        guard !nick.isEmpty, nick.count <= limit,
              !nick.contains(where: { $0.isWhitespace || $0 == "," || $0 == "*" || $0 == "?" || $0 == "!" || $0 == "@" }),
              !server.isupport.isChannel(nick),
              !nick.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .failure(.badRequest("Not a nick: \(nick)"))
        }
        let id = queryID(server, nick)
        let buffer = ensureBuffer(id, name: nick)
        requestRender()
        return .success(buffer.bid)
    }

    public func relayCloseBuffer(bid: Int) -> RelayRequestError? {
        guard let buffer = buffer(bid: bid) else { return .noSuchBuffer(bid) }
        switch buffer.id {
        case .status:
            return .badRequest("The status buffer cannot be closed")
        case .server:
            return .badRequest("A server buffer cannot be closed; use /disconnect")
        default:
            closeBuffer(buffer.id)
            return nil
        }
    }

    public func relayListQuery(_ query: RelayListQuery) -> Result<RelayListPage, RelayRequestError> {
        guard let server = servers[query.server] else { return .failure(.badRequest("No server \(query.server)")) }
        let list = server.channelList
        let sort: ChannelListState.Sort = query.sort == .name ? .name : .users
        let matches = list.indices(matching: ListQuery(filter: query.filter, minUsers: query.minUsers,
                                                       maxUsers: query.maxUsers, sort: sort))
        let start = min(max(0, query.offset), matches.count)
        let end = min(matches.count, start + max(0, query.limit))
        let entries = matches[start..<end].map { index in
            let entry = list.entries[index]
            return Relay.ListEntry(name: entry.name, users: entry.users, topic: entry.topic)
        }
        return .success(RelayListPage(total: matches.count, entries: entries, receiving: list.receiving))
    }

    public func relayComplete(bid: Int, text: String, cursor: Int) -> Result<RelayCompletion, RelayRequestError> {
        guard let buffer = buffer(bid: bid) else { return .failure(.noSuchBuffer(bid)) }
        let utf16 = text.utf16
        guard cursor >= 0, cursor <= utf16.count,
              let cursorIndex = utf16.index(utf16.startIndex, offsetBy: cursor, limitedBy: utf16.endIndex),
              let end = cursorIndex.samePosition(in: text) else {
            return .failure(.badRequest("cursor is not at a character boundary"))
        }
        // The word that ends at the cursor, as the terminal's input line finds it.
        var start = end
        while start > text.startIndex {
            let before = text.index(before: start)
            if text[before].isWhitespace { break }
            start = before
        }
        let word = String(text[start..<end])
        let atStart = start == text.startIndex
        let server = buffer.id.server.flatMap { servers[$0] } ?? serverOrder.first.flatMap { servers[$0] }
        let candidates = completionCandidates(for: word, atStart: atStart, line: text, target: buffer.id, server: server)
        let suffix = completionSuffix(for: word, atStart: atStart, candidates: candidates, server: server)
        return .success(RelayCompletion(start: utf16.distance(from: utf16.startIndex, to: start.samePosition(in: utf16) ?? utf16.startIndex),
                                        end: cursor, candidates: candidates.map { $0 + suffix }))
    }

    public func relayPresence(client: Int, name: String?, visible: Bool, focused: Int?, lastInputAgo: Int?) -> RelayRequestError? {
        // A front-end can still name a buffer that just closed (its bufferClosed event was on
        // the way): it then shows no buffer, and the rest of the report still counts.
        let focusedID = focused.flatMap { buffer(bid: $0)?.id }
        updatePresence(of: client, name: name, visible: visible, focused: focusedID,
                       lastInputAgo: lastInputAgo.map { .seconds(max(0, $0)) })
        return nil
    }

    public func relayClientLeft(_ client: Int) {
        removePresence(of: client)
    }

    public func relayNote(_ text: String, error isError: Bool) {
        if isError { error(.status, text) } else { info(.status, text) }
        requestRender()
    }

    public func relayClientsChanged() {
        requestRender()
    }

    /// The buffer with relay id `bid`.
    func buffer(bid: Int) -> Buffer? {
        buffers.values.first { $0.bid == bid }
    }

    /// Front-ends logged in on any relay, for the status bar.
    var relayClientCount: Int {
        relayServers.reduce(0) { $0 + $1.authenticatedCount }
    }

    static func makeRunID() -> String {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<8).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
    }

    // MARK: Starting and stopping

    /// Starts every enabled `[[relay]]`. A relay that cannot start says why in the status
    /// window; the others and the rest of swirc carry on.
    func startRelays() {
        var starting: [RelayServer] = []
        for relayConfig in config.relays where relayConfig.enabled {
            guard let settings = relaySettings(for: relayConfig) else { continue }
            starting.append(addRelay(settings))
        }
        queueRelayWork(stopping: [], starting: starting)
    }

    /// Applies the `[[relay]]` tables after `/reload`: relays start and stop, a relay whose
    /// listeners changed restarts, and other changes apply to the running relay, which
    /// disconnects front-ends whose token was removed or changed. Every relay's tokens are
    /// read again, so a secret rotated in a token command or token file takes effect, and a
    /// relay that failed to start is tried again. A running relay with a token that can't be
    /// read keeps that token's old value. Returns what changed.
    func reloadRelays() -> [String] {
        var changes: [String] = []
        var stopping: [(relay: RelayServer, reason: String)] = []
        var starting: [RelayServer] = []
        let wanted = config.relays.filter(\.enabled)
        for relay in relayServers where !wanted.contains(where: { $0.name == relay.name }) {
            relayServers.removeAll { $0 === relay }
            stopping.append((relay, "the relay was removed or switched off"))
            changes.append("Relay \(relay.name) stopped")
        }
        for relayConfig in wanted {
            let running = relayServers.first { $0.name == relayConfig.name }
            guard let settings = relaySettings(for: relayConfig, tokensInUse: running?.settings.tokens) else { continue }
            guard let running else {
                starting.append(addRelay(settings))
                changes.append("Relay \(relayConfig.name) starting")
                continue
            }
            if running.settings.needsRestart(for: settings) {
                relayServers.removeAll { $0 === running }
                stopping.append((running, "the relay's settings changed"))
                starting.append(addRelay(settings))
                changes.append("Relay \(relayConfig.name) restarting on its new listeners")
            } else if running.settings != settings {
                running.update(settings)
                changes.append("Relay \(relayConfig.name) updated")
            }
        }
        queueRelayWork(stopping: stopping, starting: starting)
        return changes
    }

    /// Tells front-ends that swirc is quitting and closes every relay.
    func stopRelays() async {
        let relays = relayServers
        relayServers = []
        for relay in relays { await relay.stop(reason: "swirc is quitting") }
        // Relays a /reload dropped may still be closing.
        await relayLifecycle?.value
    }

    /// Adds a relay that `queueRelayWork` will start; `/relay` lists it at once.
    private func addRelay(_ settings: RelaySettings) -> RelayServer {
        let relay = RelayServer(settings: settings, host: self)
        relayServers.append(relay)
        return relay
    }

    /// Stops and then starts relays, after the work queued before. Relay starts and stops
    /// all run in this one line, so a relay never opens a socket or port that a relay being
    /// stopped still holds, whatever /reload asked for in between (renames, swapped ports, a
    /// relay switched off and on again).
    private func queueRelayWork(stopping: [(relay: RelayServer, reason: String)], starting: [RelayServer]) {
        guard !stopping.isEmpty || !starting.isEmpty else { return }
        let previous = relayLifecycle
        relayLifecycle = Task { @MainActor [weak self] in
            await previous?.value
            for (relay, reason) in stopping { await relay.stop(reason: reason) }
            for relay in starting { await self?.openRelay(relay) }
        }
    }

    private func openRelay(_ relay: RelayServer) async {
        // A /reload since may have dropped it.
        guard relayServers.contains(where: { $0 === relay }) else { return }
        do {
            try await relay.start()
            // Dropped while starting: the stop queued behind this closes it again.
            guard relayServers.contains(where: { $0 === relay }) else { return }
            info(.status, "relay \(relay.name): listening on \(relay.listeners.joined(separator: ", "))")
        } catch {
            guard relayServers.contains(where: { $0 === relay }) else { return }
            relayServers.removeAll { $0 === relay }
            self.error(.status, "\(error)")
        }
        requestRender()
    }

    /// The settings for one relay with its tokens resolved, or nil after reporting why it
    /// cannot start. A running relay passes its `tokensInUse`: a token that can't be read
    /// then keeps its old value, and every other change to the tokens still applies.
    func relaySettings(for relayConfig: RelayConfig, tokensInUse: [RelaySettings.Token]? = nil) -> RelaySettings? {
        var tokens: [RelaySettings.Token] = []
        /// Adds a token, or its old value when it can't be read; false when the relay can't start.
        func add(_ name: String, scope: RelayScope, read: () throws -> String) -> Bool {
            do {
                tokens.append(RelaySettings.Token(name: name, value: try read(), scope: scope))
                return true
            } catch {
                let old = tokensInUse?.first { $0.name == name }
                let outcome = tokensInUse == nil ? "the relay is not started"
                    : old == nil ? "the token can't be used until this is fixed" : "the old token is used until this is fixed"
                self.error(.status, "relay \(relayConfig.name): \(error); \(outcome)")
                if let old { tokens.append(RelaySettings.Token(name: name, value: old.value, scope: scope)) }
                return tokensInUse != nil
            }
        }
        for token in relayConfig.tokens {
            let added = add(token.name, scope: token.scope) {
                let value: String
                do {
                    value = try token.secret.resolve()
                } catch {
                    throw RelayError("token \(token.name): \(error)")
                }
                // token = "..." is checked with the config; tokens from the environment or a
                // command are checked here.
                guard value.utf8.count >= RelaySettings.minimumTokenLength else {
                    throw RelayError("token \(token.name) is shorter than \(RelaySettings.minimumTokenLength) characters")
                }
                return value
            }
            guard added else { return nil }
        }
        if relayConfig.tokens.isEmpty {
            let added = add("default", scope: .full) {
                guard let statePath = environment.statePath else {
                    throw RelayError("there is no [[relay.tokens]], so add one")
                }
                let path = (statePath as NSString).deletingLastPathComponent + "/relay-\(relayConfig.name).token"
                let (value, created) = try RelaySettings.generatedToken(at: path)
                if created {
                    info(.status, "relay \(relayConfig.name): no token configured, so swirc made one in \(path)")
                } else if tokensInUse == nil {
                    info(.status, "relay \(relayConfig.name): using the token in \(path)")
                }
                return value
            }
            guard added else { return nil }
        }
        var tls: RelaySettings.TLSFiles?
        if let certificate = relayConfig.tlsCertificate, let key = relayConfig.tlsKey {
            tls = RelaySettings.TLSFiles(certificate: Config.expandPath(certificate), key: Config.expandPath(key))
        }
        return RelaySettings(name: relayConfig.name, socketPath: relayConfig.socket.map(Config.expandPath),
                             listen: relayConfig.listen, tls: tls, allowedOrigins: relayConfig.allowedOrigins,
                             tokens: tokens, maxClients: relayConfig.maxClients, syncLines: relayConfig.syncLines)
    }

    // MARK: /relay

    func commandRelay(_ words: [String]) {
        let out = outputBuffer
        switch words.first?.lowercased() {
        case "kick":
            guard words.count == 2, let id = Int(words[1]) else {
                error(out, "Usage: /relay kick <client id> (/relay lists them)")
                return
            }
            if relayServers.contains(where: { $0.kick(id) }) {
                info(out, "Disconnected relay client \(id)")
            } else {
                error(out, "No relay client \(id)")
            }
        case nil:
            if relayServers.isEmpty {
                info(out, config.relays.isEmpty
                     ? "No relays. Add a [[relay]] table to the config file to let other front-ends attach (see --sample-config)."
                     : "No relay is running.")
                return
            }
            for relay in relayServers {
                let listeners = relay.listeners.isEmpty ? "not listening" : relay.listeners.joined(separator: ", ")
                let clients = relay.clients
                info(out, "relay \u{02}\(relay.name)\u{02}: \(listeners), \(relay.authenticatedCount) of \(relay.settings.maxClients) clients")
                for client in clients {
                    var text = "  \(client.id): "
                    let software = [client.name, client.version].compactMap { $0 }.joined(separator: " ")
                    text += software.isEmpty ? "unnamed" : software
                    if let token = client.token {
                        text += ", token \(token) (\(client.scope?.rawValue ?? "?"))"
                    } else {
                        text += ", not logged in"
                    }
                    text += ", \(client.peer), since \(Self.formatTime(client.since, format: "%H:%M:%S"))"
                    info(out, text)
                }
            }
        default:
            error(out, "Usage: /relay [kick <client id>]")
        }
    }
}
