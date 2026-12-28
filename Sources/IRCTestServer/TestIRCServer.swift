import Foundation
import IRCNetwork
import IRCProtocol
import NIOCore
import NIOPosix

/// A small in-process IRC server for tests.
///
/// It implements registration (CAP LS/REQ/END, SASL PLAIN, NICK, USER), PING, JOIN, PART,
/// PRIVMSG/NOTICE relay, NICK changes, TOPIC, NAMES, LIST, MONITOR and QUIT. It is not a real
/// IRCd: there are no modes, no flood limits and no services.
public final class TestIRCServer: Sendable {
    public let port: Int
    public let state: TestServerState
    private let channel: any Channel

    private init(port: Int, state: TestServerState, channel: any Channel) {
        self.port = port
        self.state = state
        self.channel = channel
    }

    /// Starts listening on 127.0.0.1 and an ephemeral port (or `port`).
    public static func start(
        port: Int = 0,
        capabilities: [String] = ["server-time", "multi-prefix", "away-notify", "cap-notify", "message-tags"],
        saslAccounts: [String: String] = [:],
        motd: [String] = ["Welcome to the swirc test server."],
        answersOwnNameWithNick: Bool = false
    ) async throws -> TestIRCServer {
        let state = TestServerState(capabilities: capabilities, saslAccounts: saslAccounts, motd: motd,
                                    answersOwnNameWithNick: answersOwnNameWithNick)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: port) { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(ByteToMessageHandler(IRCLineDecoder()))
                    try child.pipeline.syncOperations.addHandler(MessageToByteHandler(IRCLineEncoder()))
                    return try NIOAsyncChannel<IRCMessage, IRCMessage>(wrappingChannelSynchronously: child)
                }
            }
        let boundPort = server.channel.localAddress?.port ?? port
        Task {
            try? await withThrowingDiscardingTaskGroup { group in
                try await server.executeThenClose { inbound in
                    for try await connection in inbound {
                        group.addTask {
                            await state.serve(connection)
                        }
                    }
                }
            }
        }
        return TestIRCServer(port: boundPort, state: state, channel: server.channel)
    }

    public func stop() async {
        await state.closeAll()
        try? await channel.close()
    }
}

/// Shared state of the test server. Tests inspect it to check what clients sent.
public actor TestServerState {
    final class Client: @unchecked Sendable {
        let id: Int
        let channel: any Channel
        let writer: NIOAsyncChannelOutboundWriter<IRCMessage>
        var nick: String?
        var user: String?
        var registered = false
        var capNegotiating = false
        var enabledCaps: Set<String> = []
        var account: String?
        var monitored: Set<String> = []

        init(id: Int, channel: any Channel, writer: NIOAsyncChannelOutboundWriter<IRCMessage>) {
            self.id = id
            self.channel = channel
            self.writer = writer
        }

        var prefix: IRCSource { IRCSource(nick: nick ?? "*", user: user ?? "user", host: "127.0.0.1") }
    }

    let serverName = "test.server"
    let capabilities: [String]
    let saslAccounts: [String: String]
    let motd: [String]
    /// As some servers do: a PING with the server's own name gets the client's nick back.
    let answersOwnNameWithNick: Bool
    var clients: [Int: Client] = [:]
    var channels: [String: (name: String, topic: String, members: [Int])] = [:]
    var nextID = 1

    /// Every line received from any client, in order.
    public private(set) var receivedLines: [String] = []

    init(capabilities: [String], saslAccounts: [String: String], motd: [String], answersOwnNameWithNick: Bool) {
        self.capabilities = capabilities
        self.saslAccounts = saslAccounts
        self.motd = motd
        self.answersOwnNameWithNick = answersOwnNameWithNick
    }

    // MARK: Test hooks

    /// Nicks of registered clients.
    public var registeredNicks: [String] { clients.values.filter(\.registered).compactMap(\.nick).sorted() }

    /// Sends a raw line to every registered client.
    public func broadcast(_ raw: String) async {
        guard let message = IRCMessage(parsing: raw) else { return }
        for client in clients.values where client.registered {
            try? await client.writer.write(message)
        }
    }

    /// Drops every client connection (simulates a network failure).
    public func dropAll() {
        for client in clients.values { client.channel.close(promise: nil) }
    }

    func closeAll() {
        dropAll()
        clients.removeAll()
    }

    // MARK: Serving

    func serve(_ connection: NIOAsyncChannel<IRCMessage, IRCMessage>) async {
        try? await connection.executeThenClose { inbound, outbound in
            let id = self.add(channel: connection.channel, writer: outbound)
            do {
                for try await message in inbound {
                    await self.handle(message, from: id)
                }
            } catch {}
            await self.remove(id, reason: "Connection closed")
        }
    }

    func add(channel: any Channel, writer: NIOAsyncChannelOutboundWriter<IRCMessage>) -> Int {
        let id = nextID
        nextID += 1
        clients[id] = Client(id: id, channel: channel, writer: writer)
        return id
    }

    func remove(_ id: Int, reason: String) async {
        guard let client = clients.removeValue(forKey: id) else { return }
        guard client.registered else { return }
        let quit = IRCMessage(source: client.prefix, command: "QUIT", params: [reason])
        var notified: Set<Int> = []
        for (key, channel) in channels where channel.members.contains(id) {
            channels[key]?.members.removeAll { $0 == id }
            for member in channel.members where member != id && !notified.contains(member) {
                notified.insert(member)
                await send(quit, to: member)
            }
        }
        if let nick = client.nick {
            for other in clients.values where other.monitored.contains(nick.lowercased()) {
                await send(numeric("731", to: other, [nick]), to: other.id)
            }
        }
    }

    func send(_ message: IRCMessage, to id: Int) async {
        guard let client = clients[id] else { return }
        var message = message
        if client.enabledCaps.contains("server-time") {
            message.tags["time"] = Self.timestamp()
        }
        try? await client.writer.write(message)
    }

    static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    func numeric(_ code: String, to client: Client, _ params: [String]) -> IRCMessage {
        IRCMessage(source: IRCSource(nick: serverName), command: code, params: [client.nick ?? "*"] + params)
    }

    func reply(_ client: Client, _ code: String, _ params: String...) async {
        await send(numeric(code, to: client, params), to: client.id)
    }

    // MARK: Commands

    func handle(_ message: IRCMessage, from id: Int) async {
        receivedLines.append(message.serialized)
        guard let client = clients[id] else { return }
        switch message.command {
        case "CAP": await handleCap(message, client)
        case "AUTHENTICATE": await handleAuthenticate(message, client)
        case "PASS": break
        case "NICK": await handleNick(message, client)
        case "USER":
            client.user = message.param(0)
            await tryRegister(client)
        case "PING":
            var token = message.params.last ?? ""
            if answersOwnNameWithNick, token == serverName { token = client.nick ?? "*" }
            await send(IRCMessage(source: IRCSource(nick: serverName), command: "PONG", params: [serverName, token]), to: id)
        case "PONG": break
        case "QUIT":
            client.channel.close(promise: nil)
        default:
            guard client.registered else {
                await reply(client, "451", "You have not registered")
                return
            }
            await handleRegistered(message, client)
        }
    }

    func handleCap(_ message: IRCMessage, _ client: Client) async {
        let sub = message.param(0)?.uppercased() ?? ""
        let target = client.nick ?? "*"
        let server = IRCSource(nick: serverName)
        switch sub {
        case "LS":
            if !client.registered { client.capNegotiating = true }
            var caps = capabilities
            if !saslAccounts.isEmpty { caps.append("sasl=PLAIN") }
            await send(IRCMessage(source: server, command: "CAP", params: [target, "LS", caps.joined(separator: " ")]), to: client.id)
        case "REQ":
            if !client.registered { client.capNegotiating = true }
            let requested = (message.params.last ?? "").split(separator: " ").map(String.init)
            let offered = Set(capabilities + (saslAccounts.isEmpty ? [] : ["sasl"]))
            if requested.allSatisfy({ offered.contains($0) }) {
                client.enabledCaps.formUnion(requested)
                await send(IRCMessage(source: server, command: "CAP", params: [target, "ACK", requested.joined(separator: " ")]), to: client.id)
            } else {
                await send(IRCMessage(source: server, command: "CAP", params: [target, "NAK", requested.joined(separator: " ")]), to: client.id)
            }
        case "END":
            client.capNegotiating = false
            await tryRegister(client)
        default:
            break
        }
    }

    func handleAuthenticate(_ message: IRCMessage, _ client: Client) async {
        let arg = message.param(0) ?? ""
        if arg == "PLAIN" {
            try? await client.writer.write(IRCMessage("AUTHENTICATE", "+"))
            return
        }
        guard let data = Data(base64Encoded: arg) else {
            await reply(client, "904", "SASL authentication failed")
            return
        }
        let parts = String(decoding: data, as: UTF8.self).split(separator: "\u{0}", omittingEmptySubsequences: false)
        if parts.count == 3, let expected = saslAccounts[String(parts[1])], expected == String(parts[2]) {
            client.account = String(parts[1])
            await reply(client, "900", client.prefix.description, String(parts[1]), "You are now logged in as \(parts[1])")
            await reply(client, "903", "SASL authentication successful")
        } else {
            await reply(client, "904", "SASL authentication failed")
        }
    }

    func handleNick(_ message: IRCMessage, _ client: Client) async {
        guard let nick = message.param(0), !nick.isEmpty else { return }
        if clients.values.contains(where: { $0.id != client.id && $0.nick?.lowercased() == nick.lowercased() }) {
            await reply(client, "433", nick, "Nickname is already in use")
            return
        }
        if client.registered {
            let change = IRCMessage(source: client.prefix, command: "NICK", params: [nick])
            var targets: Set<Int> = [client.id]
            for channel in channels.values where channel.members.contains(client.id) { targets.formUnion(channel.members) }
            client.nick = nick
            for target in targets { await send(change, to: target) }
        } else {
            client.nick = nick
            await tryRegister(client)
        }
    }

    func tryRegister(_ client: Client) async {
        guard !client.registered, !client.capNegotiating, let nick = client.nick, client.user != nil else { return }
        client.registered = true
        await reply(client, "001", "Welcome to the TestNet IRC Network \(client.prefix)")
        await reply(client, "002", "Your host is \(serverName)")
        await reply(client, "003", "This server was created today")
        await reply(client, "004", serverName, "testd-1.0", "iow", "bklmnopstv")
        await send(numeric("005", to: client, ["CASEMAPPING=rfc1459", "CHANTYPES=#", "PREFIX=(ov)@+",
                                                "CHANMODES=b,k,l,imnpst", "NETWORK=TestNet", "MONITOR=100",
                                                "are supported by this server"]), to: client.id)
        await reply(client, "375", "- \(serverName) Message of the day -")
        for line in motd { await reply(client, "372", "- \(line)") }
        await reply(client, "376", "End of /MOTD command.")
        for other in clients.values where other.id != client.id && other.monitored.contains(nick.lowercased()) {
            await send(numeric("730", to: other, [client.prefix.description]), to: other.id)
        }
    }

    func handleRegistered(_ message: IRCMessage, _ client: Client) async {
        switch message.command {
        case "JOIN":
            for name in (message.param(0) ?? "").split(separator: ",").map(String.init) where name.hasPrefix("#") {
                let key = name.lowercased()
                if channels[key] == nil { channels[key] = (name, "", []) }
                guard channels[key]?.members.contains(client.id) == false else { continue }
                let isFirst = channels[key]!.members.isEmpty
                channels[key]!.members.append(client.id)
                let join = IRCMessage(source: client.prefix, command: "JOIN", params: [channels[key]!.name])
                for member in channels[key]!.members { await send(join, to: member) }
                if !channels[key]!.topic.isEmpty {
                    await reply(client, "332", channels[key]!.name, channels[key]!.topic)
                }
                let names = channels[key]!.members.compactMap { id -> String? in
                    guard let nick = clients[id]?.nick else { return nil }
                    return (isFirst && id == client.id) || id == channels[key]!.members.first ? "@" + nick : nick
                }
                await reply(client, "353", "=", channels[key]!.name, names.joined(separator: " "))
                await reply(client, "366", channels[key]!.name, "End of /NAMES list.")
            }
        case "PART":
            for name in (message.param(0) ?? "").split(separator: ",").map(String.init) {
                let key = name.lowercased()
                guard let channel = channels[key], channel.members.contains(client.id) else {
                    await reply(client, "442", name, "You're not on that channel")
                    continue
                }
                let part = IRCMessage(source: client.prefix, command: "PART", params: [channel.name] + (message.param(1).map { [$0] } ?? []))
                for member in channel.members { await send(part, to: member) }
                channels[key]?.members.removeAll { $0 == client.id }
            }
        case "PRIVMSG", "NOTICE":
            guard let target = message.param(0), let text = message.param(1) else { return }
            let relay = IRCMessage(source: client.prefix, command: message.command, params: [target, text])
            if target.hasPrefix("#") {
                guard let channel = channels[target.lowercased()] else {
                    await reply(client, "403", target, "No such channel")
                    return
                }
                for member in channel.members where member != client.id { await send(relay, to: member) }
            } else if let other = clients.values.first(where: { $0.nick?.lowercased() == target.lowercased() }) {
                await send(relay, to: other.id)
            } else {
                await reply(client, "401", target, "No such nick/channel")
            }
        case "TOPIC":
            guard let name = message.param(0), let channel = channels[name.lowercased()] else { return }
            if let topic = message.param(1) {
                channels[name.lowercased()]?.topic = topic
                let change = IRCMessage(source: client.prefix, command: "TOPIC", params: [channel.name, topic])
                for member in channel.members { await send(change, to: member) }
            } else if channel.topic.isEmpty {
                await reply(client, "331", channel.name, "No topic is set")
            } else {
                await reply(client, "332", channel.name, channel.topic)
            }
        case "NAMES":
            guard let name = message.param(0), let channel = channels[name.lowercased()] else { return }
            let names = channel.members.compactMap { clients[$0]?.nick }
            await reply(client, "353", "=", channel.name, names.joined(separator: " "))
            await reply(client, "366", channel.name, "End of /NAMES list.")
        case "LIST":
            await reply(client, "321", "Channel", "Users  Name")
            for channel in channels.values.sorted(by: { $0.name < $1.name }) {
                await reply(client, "322", channel.name, String(channel.members.count), channel.topic)
            }
            await reply(client, "323", "End of /LIST")
        case "MONITOR":
            let op = message.param(0) ?? ""
            let targets = (message.param(1) ?? "").split(separator: ",").map { String($0) }
            if op == "+" {
                var online: [String] = []
                var offline: [String] = []
                for target in targets {
                    client.monitored.insert(target.lowercased())
                    if let other = clients.values.first(where: { $0.registered && $0.nick?.lowercased() == target.lowercased() }) {
                        online.append(other.prefix.description)
                    } else {
                        offline.append(target)
                    }
                }
                if !online.isEmpty { await reply(client, "730", online.joined(separator: ",")) }
                if !offline.isEmpty { await reply(client, "731", offline.joined(separator: ",")) }
            } else if op == "-" {
                for target in targets { client.monitored.remove(target.lowercased()) }
            } else if op == "C" {
                client.monitored.removeAll()
            }
        case "WHOIS":
            guard let nick = message.param(0), let other = clients.values.first(where: { $0.nick?.lowercased() == nick.lowercased() }) else {
                await reply(client, "401", message.param(0) ?? "", "No such nick/channel")
                return
            }
            await reply(client, "311", other.nick ?? "", other.user ?? "", "127.0.0.1", "*", "Test User")
            await reply(client, "318", other.nick ?? "", "End of /WHOIS list.")
        case "MODE", "WHO", "AWAY", "ISON":
            break
        default:
            await reply(client, "421", message.command, "Unknown command")
        }
    }
}
