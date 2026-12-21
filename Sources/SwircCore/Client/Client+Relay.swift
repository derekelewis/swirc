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

    public func relayHistory(bid: Int, before: Int?, limit: Int) -> (lines: [Relay.Line], more: Bool)? {
        guard let buffer = buffer(bid: bid) else { return nil }
        let ring = buffer.lines
        // Lines are in seq order, so the page ends at the last line older than `before`.
        var end = ring.count
        if let before {
            while end > 0, ring[end - 1].seq >= before { end -= 1 }
        }
        let start = max(0, end - max(0, limit))
        var page: [Relay.Line] = []
        page.reserveCapacity(end - start)
        for index in start..<end { page.append(relayLine(ring[index], bid: bid)) }
        return (page, start > 0)
    }

    public func relayInput(bid: Int, text: String, literal: Bool, client: Int) -> RelayRequestError? {
        guard let buffer = buffer(bid: bid) else { return .noSuchBuffer(bid) }
        guard let refusal = runFrontEndInput(text, in: buffer.id, from: client, literal: literal) else { return nil }
        if refusal == .noSuchBuffer { return .noSuchBuffer(bid) }
        return RelayRequestError(code: refusal.code, message: refusal.message)
    }

    public func relayMarkRead(bid: Int, line: Int) -> RelayRequestError? {
        guard let buffer = buffer(bid: bid) else { return .noSuchBuffer(bid) }
        if markRead(buffer.id, upTo: line) { requestRender() }
        return nil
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
    /// relay that failed to start is tried again. A running relay whose tokens can no longer
    /// be read is stopped rather than left with the old ones. Returns what changed.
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
            guard let settings = relaySettings(for: relayConfig, running: running != nil) else {
                if let running {
                    relayServers.removeAll { $0 === running }
                    stopping.append((running, "the relay's tokens could not be read"))
                    changes.append("Relay \(relayConfig.name) stopped")
                }
                continue
            }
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
    /// cannot start, or for a `running` relay, why it stops.
    func relaySettings(for relayConfig: RelayConfig, running: Bool = false) -> RelaySettings? {
        let outcome = running ? "the relay is stopped until this is fixed" : "the relay is not started"
        var tokens: [RelaySettings.Token] = []
        for token in relayConfig.tokens {
            let value: String
            do {
                value = try token.secret.resolve()
            } catch {
                self.error(.status, "relay \(relayConfig.name): token \(token.name): \(error); \(outcome)")
                return nil
            }
            // token = "..." is checked with the config; tokens from the environment or a
            // command are checked here.
            guard value.utf8.count >= RelaySettings.minimumTokenLength else {
                self.error(.status, "relay \(relayConfig.name): token \(token.name) is shorter than \(RelaySettings.minimumTokenLength) characters; \(outcome)")
                return nil
            }
            tokens.append(RelaySettings.Token(name: token.name, value: value, scope: token.scope))
        }
        if tokens.isEmpty {
            guard let statePath = environment.statePath else {
                self.error(.status, "relay \(relayConfig.name) has no [[relay.tokens]]; add one to start it")
                return nil
            }
            let path = (statePath as NSString).deletingLastPathComponent + "/relay-\(relayConfig.name).token"
            do {
                let (value, created) = try RelaySettings.generatedToken(at: path)
                tokens.append(RelaySettings.Token(name: "default", value: value, scope: .full))
                if created {
                    info(.status, "relay \(relayConfig.name): no token configured, so swirc made one in \(path)")
                } else if !running {
                    info(.status, "relay \(relayConfig.name): using the token in \(path)")
                }
            } catch {
                self.error(.status, "relay \(relayConfig.name): \(error); \(outcome)")
                return nil
            }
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
