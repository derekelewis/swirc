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
        for relayConfig in config.relays where relayConfig.enabled {
            guard let settings = relaySettings(for: relayConfig) else { continue }
            let relay = RelayServer(settings: settings, host: self)
            relayServers.append(relay)
            Task { @MainActor [weak self] in
                do {
                    try await relay.start()
                    self?.info(.status, "relay \(relay.name): listening on \(relay.listeners.joined(separator: ", "))")
                } catch {
                    self?.relayServers.removeAll { $0 === relay }
                    self?.error(.status, "\(error)")
                }
                self?.requestRender()
            }
        }
    }

    /// Tells front-ends that swirc is quitting and closes every relay.
    func stopRelays() async {
        let relays = relayServers
        relayServers = []
        for relay in relays { await relay.stop(reason: "swirc is quitting") }
    }

    /// The settings for one relay with its tokens resolved, or nil after reporting why it
    /// cannot start.
    func relaySettings(for relayConfig: RelayConfig) -> RelaySettings? {
        guard let socket = relayConfig.socket else { return nil }
        var tokens: [RelaySettings.Token] = []
        for token in relayConfig.tokens {
            let value: String
            do {
                value = try token.secret.resolve()
            } catch {
                self.error(.status, "relay \(relayConfig.name): token \(token.name): \(error); the relay is not started")
                return nil
            }
            // token = "..." is checked with the config; tokens from the environment or a
            // command are checked here.
            guard value.utf8.count >= RelaySettings.minimumTokenLength else {
                self.error(.status, "relay \(relayConfig.name): token \(token.name) is shorter than \(RelaySettings.minimumTokenLength) characters; the relay is not started")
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
                tokens.append(RelaySettings.Token(name: "default", value: value, scope: "full"))
                info(.status, created
                     ? "relay \(relayConfig.name): no token configured, so swirc made one in \(path)"
                     : "relay \(relayConfig.name): using the token in \(path)")
            } catch {
                self.error(.status, "relay \(relayConfig.name): \(error); the relay is not started")
                return nil
            }
        }
        return RelaySettings(name: relayConfig.name, socketPath: Config.expandPath(socket), tokens: tokens,
                             maxClients: relayConfig.maxClients, syncLines: relayConfig.syncLines)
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
                    text += client.token.map { ", token \($0)" } ?? ", not logged in"
                    text += ", \(client.peer), since \(Self.formatTime(client.since, format: "%H:%M:%S"))"
                    info(out, text)
                }
            }
        default:
            error(out, "Usage: /relay [kick <client id>]")
        }
    }
}
