import Foundation
import NIOCore
import RelayProtocol

/// One attached front-end: its login, what it asked for in sync, and its requests. Runs on the
/// main actor, so it sees swirc's state between, never during, changes.
@MainActor
final class RelaySession {
    enum State { case awaitingAuth, authenticated, live, closed }

    let id: Int
    let connection: RelayConnection
    /// Held strongly: the session removes itself from the server when its connection ends,
    /// which may be after the server was stopped and dropped.
    let server: RelayServer
    let connectedAt: Date
    let peer: String

    private(set) var state = State.awaitingAuth
    private(set) var tokenName: String?
    /// What the token it logged in with allows; nil before login.
    private(set) var scope: RelayScope?
    private(set) var clientName: String?
    private(set) var clientVersion: String?
    /// How the front-end wants message text, from its sync request.
    private(set) var forms: TextForms = .text
    /// Whether it synced with nick lists, and so gets member events.
    private(set) var wantsMembers = true
    /// Channels whose nick list it fetched with `members` after syncing without nick lists. It
    /// gets their member events from then on, so the list it holds stays right.
    private(set) var memberBids: Set<Int> = []
    /// Whether it ever reported presence, which must be taken back when it goes.
    private var reportedPresence = false

    private var authTimer: Task<Void, Never>?

    /// The longest history page a front-end may ask for.
    static let maxHistoryLimit = 500
    /// The most lines per buffer a sync may ask for.
    static let maxSyncLines = 100_000

    init(id: Int, connection: RelayConnection, server: RelayServer, peer: String, now: Date) {
        self.id = id
        self.connection = connection
        self.server = server
        self.peer = peer
        self.connectedAt = now
    }

    /// Says hello and handles messages until the connection ends.
    func run() async {
        let host = server.host
        connection.send(Wire.hello(relay: server.settings.name, version: host?.relaySoftwareVersion ?? "",
                                   run: host?.relayRunID ?? "", features: RelayServer.features,
                                   authTimeout: Int(server.settings.authTimeout.components.seconds)))
        let timeout = server.settings.authTimeout
        authTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, self.state == .awaitingAuth else { return }
            self.close(.authTimeout, reason: "no auth within \(timeout.components.seconds) seconds")
        }
        for await inbound in connection.inbound {
            switch inbound {
            case .message(let text):
                handle(text)
                connection.consumed()
            case .closed:
                break
            }
        }
        authTimer?.cancel()
        state = .closed
        if reportedPresence { server.host?.relayClientLeft(id) }
        server.sessionEnded(self)
    }

    /// Closes the connection; the session ends when the socket does.
    func close(_ code: RelayCloseCode, reason: String = "") {
        guard state != .closed else { return }
        let wasCounted = state != .awaitingAuth
        state = .closed
        authTimer?.cancel()
        connection.close(code, reason: reason)
        if wasCounted { server.sessionLeft(self) }
    }

    var isLive: Bool { state == .live }
    var isAuthenticated: Bool { state == .authenticated || state == .live }

    /// Sends an event that applies to this front-end.
    func send(_ buffer: ByteBuffer) {
        guard state == .live else { return }
        connection.send(buffer)
    }

    /// Whether this front-end's scope lets it see `event`. A notify token sees buffers and
    /// read markers, never the lines in them. Member events go to front-ends that synced with
    /// nick lists, or that fetched that channel's list since. A closed buffer's fetched list is
    /// forgotten here.
    func mayReceive(_ event: Relay.Event) -> Bool {
        let seesLines = (scope ?? .notify) >= .read
        switch event {
        case .line, .listProgress: return seesLines
        case .members(let bid, _), .membersAdded(let bid, _), .membersRemoved(let bid, _), .membersChanged(let bid, _):
            return seesLines && (wantsMembers || memberBids.contains(bid))
        case .bufferClosed(let bid):
            memberBids.remove(bid)
            return true
        case .server, .serverRemoved, .windows, .buffer, .bufferRead, .presence, .notification: return true
        }
    }

    // MARK: Requests

    private func handle(_ text: String) {
        guard state != .closed else { return }
        guard case .object(let message)? = JSONValue.parse(text) else {
            return close(.malformed, reason: "not a JSON object")
        }
        guard let id = message["id"], Self.isValidID(id) else {
            return close(.malformed, reason: "a request needs an id")
        }
        guard case .string(let type)? = message["type"] else {
            return respond(id, error: .badRequest("type must be a string"))
        }
        let request = Request(id: id, fields: message)

        if state == .awaitingAuth {
            guard type == "auth" else { return close(.authTimeout, reason: "the first request must be auth") }
            return authenticate(request)
        }
        if let needed = Self.requiredScope[type], let scope, scope < needed {
            return close(.forbidden, reason: "a \(scope.rawValue) token cannot use \(type)")
        }
        do throws(RelayRequestError) {
            switch type {
            case "auth": throw RelayRequestError(code: "already_authenticated", message: "This connection is already logged in")
            case "sync": try sync(request)
            case "input": try input(request)
            case "history": try history(request)
            case "read.mark": try markRead(request)
            case "members": try members(request)
            case "buffer.open": try openBuffer(request)
            case "buffer.close": try closeBuffer(request)
            case "list.query": try listQuery(request)
            case "complete": try complete(request)
            case "presence": try presence(request)
            case "ping": respond(id) { json in json.value("data", request.fields["data"] ?? .null) }
            default:
                throw RelayRequestError(code: "unknown_request", message: "Unknown request type \(Self.printable(type, limit: 40))")
            }
        } catch {
            respond(id, error: error)
        }
    }

    /// The lowest scope that may send each request; requests not listed are open to every scope.
    nonisolated static let requiredScope: [String: RelayScope] = [
        "sync": .notify,
        "history": .read,
        "read.mark": .read,
        "members": .read,
        "list.query": .read,
        "input": .full,
        "buffer.open": .full,
        "buffer.close": .full,
        "complete": .full,
    ]

    private func authenticate(_ request: Request) {
        guard !server.loginsSuspended() else {
            return close(.wrongToken, reason: "too many failed logins; try again later")
        }
        guard case .string(let token)? = request.fields["token"], token.utf8.count <= 1024 else {
            server.loginFailed(self, reason: "no token")
            return close(.wrongToken, reason: "wrong token")
        }
        // Every configured token is compared, so the time taken says nothing about which matched.
        var matched: RelaySettings.Token?
        for candidate in server.settings.tokens where RelayTokens.matches(token, candidate.value) {
            matched = candidate
        }
        guard let matched else {
            server.loginFailed(self, reason: "wrong token")
            return close(.wrongToken, reason: "wrong token")
        }
        if case .object(let client)? = request.fields["client"] {
            if case .string(let name)? = client["name"] { clientName = Self.printable(name, limit: 64) }
            if case .string(let version)? = client["version"] { clientVersion = Self.printable(version, limit: 32) }
        }
        guard server.authenticatedCount < server.settings.maxClients else {
            server.loginRefused(self)
            return close(.tooManyClients, reason: "too many clients")
        }
        authTimer?.cancel()
        tokenName = matched.name
        scope = matched.scope
        state = .authenticated
        respond(request.id) { json in
            json.string("scope", matched.scope.rawValue)
            json.int("clientId", self.id)
        }
        server.sessionAuthenticated(self)
    }

    private func sync(_ request: Request) throws(RelayRequestError) {
        guard let host = server.host else { throw RelayRequestError(code: "shutting_down", message: "swirc is quitting") }
        var forms: TextForms = .text
        if let names = request.fields["text"] {
            guard case .array(let values) = names else { throw .badRequest("text must be an array") }
            let strings = values.compactMap { value -> String? in
                if case .string(let name) = value { return name }
                return nil
            }
            guard strings.count == values.count, let parsed = TextForms(names: strings) else {
                throw .badRequest("text must list text, spans or plain")
            }
            forms = parsed
        }
        let lines = try request.int("lines", in: 0...Self.maxSyncLines) ?? server.settings.syncLines
        var wantsMembers = true
        if let members = try request.string("members") {
            switch members {
            case "all": wantsMembers = true
            case "none": wantsMembers = false
            default: throw .badRequest("members must be all or none")
            }
        }
        var have: [Int: Int] = [:]
        if case .object(let known)? = request.fields["have"],
           case .string(let run)? = known["run"], run == host.relayRunID,
           case .object(let seen)? = known["lines"] {
            for (key, value) in seen {
                guard let bid = Int(key), case .int(let line) = value else { continue }
                have[bid] = line
            }
        }

        // Live events start with this turn, so nothing can land between the snapshot and them.
        server.subscribeIfNeeded()
        let seesLines = (scope ?? .notify) >= .read
        let snapshot = host.relaySnapshot(lines: seesLines ? lines : 0, after: have)
        self.forms = forms
        self.wantsMembers = wantsMembers
        memberBids = []
        for entry in snapshot.servers {
            if let text = Wire.event(.server(entry), forms: forms) { connection.sendSnapshot(text) }
        }
        if let text = Wire.event(.windows(snapshot.windows), forms: forms) { connection.sendSnapshot(text) }
        if let presence = snapshot.presence, let text = Wire.event(.presence(presence), forms: forms) {
            connection.sendSnapshot(text)
        }
        for buffer in snapshot.buffers {
            if let text = Wire.event(.buffer(buffer), forms: forms) { connection.sendSnapshot(text) }
        }
        // A notify token gets buffer details and no lines.
        for buffer in snapshot.buffers where (scope ?? .notify) >= .read {
            let bufferLines = snapshot.lines[buffer.bid] ?? []
            let gap = snapshot.gaps.contains(buffer.bid)
            // An empty catch-up says nothing new, unless older lines were dropped.
            if bufferLines.isEmpty, !gap, have[buffer.bid] != nil { continue }
            // Big buffers go out in pieces so no single message grows without bound.
            var start = 0
            repeat {
                let end = min(bufferLines.count, start + 500)
                connection.sendSnapshot(Wire.lines(bid: buffer.bid, Array(bufferLines[start..<end]), gap: gap && start == 0, forms: forms))
                start = end
            } while start < bufferLines.count
        }
        if seesLines && wantsMembers {
            for buffer in snapshot.buffers {
                guard let members = snapshot.members[buffer.bid] else { continue }
                if let text = Wire.event(.members(bid: buffer.bid, members), forms: forms) { connection.sendSnapshot(text) }
            }
        }
        if seesLines {
            for name in snapshot.lists.keys.sorted() {
                guard let progress = snapshot.lists[name], progress.count > 0 || progress.receiving else { continue }
                if let text = Wire.event(.listProgress(server: name, progress), forms: forms) { connection.sendSnapshot(text) }
            }
        }
        state = .live
        respond(request.id) { json in json.int("lastLine", host.relayLastLine) }
    }

    private func members(_ request: Request) throws(RelayRequestError) {
        let host = try liveHost()
        guard let bid = try request.int("bid") else { throw .badRequest("bid is required") }
        let members = try host.relayMembers(bid: bid).get()
        // Without nick lists from sync, asking for one subscribes to its changes.
        if !wantsMembers { memberBids.insert(bid) }
        respond(request.id) { json in Wire.writeMembers(members, to: &json) }
    }

    private func openBuffer(_ request: Request) throws(RelayRequestError) {
        let host = try liveHost()
        guard let serverName = try request.string("server") else { throw .badRequest("server is required") }
        guard let nick = try request.string("nick"), !nick.isEmpty, nick.utf8.count <= 64 else {
            throw .badRequest("nick is required, at most 64 bytes")
        }
        let bid = try host.relayOpenQuery(server: serverName, nick: nick).get()
        respond(request.id) { json in json.int("bid", bid) }
    }

    private func closeBuffer(_ request: Request) throws(RelayRequestError) {
        let host = try liveHost()
        guard let bid = try request.int("bid") else { throw .badRequest("bid is required") }
        if let error = host.relayCloseBuffer(bid: bid) { throw error }
        respond(request.id)
    }

    private func listQuery(_ request: Request) throws(RelayRequestError) {
        let host = try liveHost()
        guard let serverName = try request.string("server") else { throw .badRequest("server is required") }
        var query = RelayListQuery(server: serverName)
        query.filter = String((try request.string("filter") ?? "").prefix(200))
        query.minUsers = try request.int("minUsers", in: 0...Int.max) ?? 0
        query.maxUsers = try request.int("maxUsers", in: 0...Int.max)
        if let sort = try request.string("sort") {
            guard let parsed = RelayListQuery.Sort(rawValue: sort) else { throw .badRequest("sort must be users or name") }
            query.sort = parsed
        }
        query.offset = try request.int("offset", in: 0...Int.max) ?? 0
        query.limit = try request.int("limit", in: 1...Self.maxHistoryLimit) ?? 100
        let page = try host.relayListQuery(query).get()
        respond(request.id) { json in
            json.int("total", page.total)
            json.beginArray("entries")
            for entry in page.entries { Wire.write(entry, to: &json) }
            json.endArray()
            json.bool("receiving", page.receiving)
        }
    }

    private func complete(_ request: Request) throws(RelayRequestError) {
        let host = try liveHost()
        guard let bid = try request.int("bid") else { throw .badRequest("bid is required") }
        guard let text = try request.string("text") else { throw .badRequest("text is required") }
        guard text.utf8.count <= 4096 else { throw .badRequest("text is longer than 4096 bytes") }
        let cursor = try request.int("cursor", in: 0...text.utf16.count) ?? text.utf16.count
        let completion = try host.relayComplete(bid: bid, text: text, cursor: cursor).get()
        respond(request.id) { json in
            json.int("start", completion.start)
            json.int("end", completion.end)
            json.beginArray("candidates")
            for candidate in completion.candidates { json.string(nil, candidate) }
            json.endArray()
        }
    }

    private func presence(_ request: Request) throws(RelayRequestError) {
        let host = try liveHost()
        guard let visible = try request.bool("visible") else { throw .badRequest("visible is required") }
        let focused = try request.int("focused")
        let lastInputAgo = try request.int("lastInputAgo", in: 0...Int(Int32.max))
        if let error = host.relayPresence(client: id, name: clientName, visible: visible, focused: focused,
                                          lastInputAgo: lastInputAgo) { throw error }
        reportedPresence = true
        respond(request.id)
    }

    private func liveHost() throws(RelayRequestError) -> any RelayHost {
        guard let host = server.host else { throw RelayRequestError(code: "shutting_down", message: "swirc is quitting") }
        return host
    }

    private func input(_ request: Request) throws(RelayRequestError) {
        guard let host = server.host else { throw RelayRequestError(code: "shutting_down", message: "swirc is quitting") }
        guard let bid = try request.int("bid") else { throw .badRequest("bid is required") }
        guard let text = try request.string("text") else { throw .badRequest("text is required") }
        let wid = try request.int("wid")
        let literal = try request.bool("literal") ?? false
        if let error = host.relayInput(bid: bid, wid: wid, text: text, literal: literal, client: id) { throw error }
        respond(request.id)
    }

    private func history(_ request: Request) throws(RelayRequestError) {
        guard let host = server.host else { throw RelayRequestError(code: "shutting_down", message: "swirc is quitting") }
        guard let bid = try request.int("bid") else { throw .badRequest("bid is required") }
        let before: RelayHistoryStart?
        switch request.fields["before"] {
        case nil, .null?: before = nil
        case .int(let line)?: before = .line(line)
        case .string(let cursor)? where cursor.utf8.count <= 64: before = .cursor(cursor)
        default: throw .badRequest("before must be a line id or a cursor from an earlier page")
        }
        let limit = try request.int("limit", in: 1...Self.maxHistoryLimit) ?? 100
        let page = try host.relayHistory(bid: bid, before: before, limit: limit).get()
        let forms = self.forms
        respond(request.id) { json in
            json.beginArray("lines")
            for line in page.lines { Wire.write(line, as: nil, forms: forms, to: &json) }
            json.endArray()
            json.bool("more", page.more)
            json.string("cursor", ifPresent: page.cursor)
        }
    }

    private func markRead(_ request: Request) throws(RelayRequestError) {
        guard let host = server.host else { throw RelayRequestError(code: "shutting_down", message: "swirc is quitting") }
        guard let bid = try request.int("bid") else { throw .badRequest("bid is required") }
        guard let line = try request.int("line") else { throw .badRequest("line is required") }
        if let error = host.relayMarkRead(bid: bid, line: line) { throw error }
        respond(request.id)
    }

    // MARK: Responses

    private func respond(_ id: JSONValue, _ fields: (inout JSONWriter) -> Void = { _ in }) {
        guard state != .closed else { return }
        connection.send(Wire.ok(id, fields))
    }

    private func respond(_ id: JSONValue, error: RelayRequestError) {
        guard state != .closed else { return }
        connection.send(Wire.failure(id, error))
    }

    // MARK: Helpers

    /// Request ids are numbers or short strings, echoed back as `re`.
    static func isValidID(_ id: JSONValue) -> Bool {
        switch id {
        case .int: return true
        case .string(let text): return text.utf8.count <= 128
        default: return false
        }
    }

    /// Text from a front-end made safe to show in the status window: no control characters,
    /// and at most `limit` characters.
    static func printable(_ text: String, limit: Int) -> String {
        var result = ""
        for character in text.prefix(limit) {
            let isControl = character.unicodeScalars.contains { scalar in
                scalar.properties.generalCategory == .control || scalar.properties.generalCategory == .format
            }
            result.append(isControl ? "?" : character)
        }
        return result
    }
}

/// A request's fields, read with type checks.
struct Request {
    let id: JSONValue
    let fields: [String: JSONValue]

    func int(_ key: String, in range: ClosedRange<Int>? = nil) throws(RelayRequestError) -> Int? {
        guard let value = fields[key], value != .null else { return nil }
        guard case .int(let number) = value else { throw .badRequest("\(key) must be an integer") }
        if let range, !range.contains(number) {
            throw .badRequest("\(key) must be between \(range.lowerBound) and \(range.upperBound)")
        }
        return number
    }

    func string(_ key: String) throws(RelayRequestError) -> String? {
        guard let value = fields[key], value != .null else { return nil }
        guard case .string(let text) = value else { throw .badRequest("\(key) must be a string") }
        return text
    }

    func bool(_ key: String) throws(RelayRequestError) -> Bool? {
        guard let value = fields[key], value != .null else { return nil }
        guard case .bool(let flag) = value else { throw .badRequest("\(key) must be true or false") }
        return flag
    }
}
