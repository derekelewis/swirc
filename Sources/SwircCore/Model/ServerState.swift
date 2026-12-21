import Foundation
import IRCNetwork
import IRCProtocol

/// Runtime state of one server.
final class ServerState {
    enum Status: Equatable {
        case disconnected
        case connecting
        case registering
        case connected
        case waitingToReconnect(Date)
    }

    let name: String
    var config: ServerConfig
    var connection: ServerConnection?
    var eventTask: Task<Void, Never>?
    var status: Status = .disconnected
    var secure = false

    var nick: String
    var userModes = ""
    var isupport = ISupport()
    var capabilities: Set<String> = []
    var account: String?
    var away = false
    var ownUser: String?
    var ownHost: String?
    var lag: Duration?

    var channels: [String: ChannelState] = [:]
    /// Channels to join after the next registration, with keys.
    var rejoin: [(name: String, key: String?)] = []
    let channelList = ChannelListState()
    /// NAMES output to print (only for /names the user ran).
    var printNames: Set<String> = []

    /// Watched nicks currently online here: folded nick -> display `nick!user@host`.
    var notifyOnline: [String: String] = [:]
    var notifyInitialSyncUntil: Date?
    /// Watched nicks whose first online/offline answer has not arrived since registering.
    var notifyAwaitingInitial: Set<String> = []
    var isonTask: Task<Void, Never>?
    var registeredAt: Date?
    var ctcpReplies: [Date] = []
    /// When the latest private messages from nicks without a query arrived (at most
    /// `new_queries_per_minute` of them), for the new-query flood limit.
    var newQueryAttempts: [Date] = []
    /// True while messages from new nicks are held in the server window.
    var holdingNewQueries = false
    var userRequestedDisconnect = false

    init(config: ServerConfig, nick: String) {
        self.name = config.name
        self.config = config
        self.nick = nick
    }

    var casemapping: Casemapping { isupport.casemapping }
    func fold(_ name: String) -> String { isupport.casemapping.fold(name) }
    func isMe(_ nick: String) -> Bool { fold(nick) == fold(self.nick) }

    var isConnected: Bool { status == .connected }

    func channel(_ name: String) -> ChannelState? { channels[fold(name)] }

    /// Display name of the network (ISUPPORT NETWORK or the config name).
    var networkName: String { isupport.network ?? name }

    /// Bytes available for the text of a PRIVMSG to `target`, leaving room for the
    /// `:nick!user@host PRIVMSG target :` prefix the server adds when relaying.
    func messageBudget(target: String, command: String = "PRIVMSG") -> Int {
        let user = ownUser ?? String(repeating: "u", count: 10)
        let host = ownHost ?? String(repeating: "h", count: 63)
        let overhead = 1 + nick.utf8.count + 1 + user.utf8.count + 1 + host.utf8.count
            + 1 + command.utf8.count + 1 + target.utf8.count + 2 + 2
        return max(64, 512 - overhead)
    }
}

/// Things saved between runs that are changed with commands (`/notify add`, `/ignore`, `/alias`),
/// and read markers.
struct PersistentState: Codable, Equatable {
    var notifyAdded: [String] = []
    var notifyRemoved: [String] = []
    var ignores: [String] = []
    /// Aliases defined with /alias, by lowercased name. They replace config aliases of the same name.
    var aliases: [String: String] = [:]
    /// Config file aliases removed with /unalias.
    var aliasesRemoved: [String] = []
    /// When the newest line read in each buffer was sent, by buffer key (`channel:libera/#swift`).
    /// Line numbers restart with each run, so markers are kept by time.
    var readMarkers: [String: Date] = [:]

    static var defaultPath: String {
        let env = ProcessInfo.processInfo.environment
        let base = env["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.local/state")
        return base + "/swirc/state.json"
    }

    static func load(path: String) -> PersistentState {
        guard let data = FileManager.default.contents(atPath: path),
              let state = try? JSONDecoder().decode(PersistentState.self, from: data) else { return PersistentState() }
        return state
    }

    func save(path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(self) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

extension PersistentState {
    /// Keys missing from the file (such as ones added in a later version) get their defaults,
    /// so a newer swirc keeps the notify and ignore lists an older one saved.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notifyAdded = try container.decodeIfPresent([String].self, forKey: .notifyAdded) ?? []
        notifyRemoved = try container.decodeIfPresent([String].self, forKey: .notifyRemoved) ?? []
        ignores = try container.decodeIfPresent([String].self, forKey: .ignores) ?? []
        aliases = try container.decodeIfPresent([String: String].self, forKey: .aliases) ?? [:]
        aliasesRemoved = try container.decodeIfPresent([String].self, forKey: .aliasesRemoved) ?? []
        readMarkers = try container.decodeIfPresent([String: Date].self, forKey: .readMarkers) ?? [:]
    }
}
