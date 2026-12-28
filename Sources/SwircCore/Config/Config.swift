import Foundation
import IRCProtocol
import RelayServer
import TOML

/// A password or other secret, read from the config, an environment variable or a command.
public enum Secret: Sendable, Equatable {
    case plain(String)
    case environment(String)
    case command(String)

    /// Resolves the secret. Commands run through `/bin/sh -c` and their trimmed stdout is used.
    public func resolve() throws -> String {
        switch self {
        case .plain(let value):
            return value
        case .environment(let name):
            guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
                throw ConfigError("environment variable \(name) is not set")
            }
            return value
        case .command(let command):
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                throw ConfigError("could not run password command: \(error.localizedDescription)")
            }
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ConfigError("password command exited with status \(process.terminationStatus)")
            }
            var value = String(decoding: data, as: UTF8.self)
            while value.hasSuffix("\n") || value.hasSuffix("\r") { value.removeLast() }
            guard !value.isEmpty else { throw ConfigError("password command printed nothing") }
            return value
        }
    }
}

public struct ConfigError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public struct IdentityConfig: Sendable, Equatable {
    public var nick: String?
    public var alternateNicks: [String]?
    public var user: String?
    public var realname: String?

    public init(nick: String? = nil, alternateNicks: [String]? = nil, user: String? = nil, realname: String? = nil) {
        self.nick = nick
        self.alternateNicks = alternateNicks
        self.user = user
        self.realname = realname
    }
}

public struct UIConfig: Sendable, Equatable {
    /// strftime format for line timestamps.
    public var timestampFormat = "%H:%M"
    public var nicklist = true
    public var nicklistWidth = 16
    public var scrollbackLines = 5000
    /// Give each new channel and query its own window unless a configured window claims it.
    public var autoWindows = true
    /// Text added after a nick completed at the start of the line.
    public var completionSuffix = ": "
    /// Ask before sending a paste that makes more messages than this (a long line counts once
    /// for each message it is split into).
    public var pasteConfirmLines = 1
    /// Keys that arrive within this many milliseconds of each other are read as one burst, and a
    /// burst of several lines is taken as a paste. This catches pastes in terminals that do not
    /// use bracketed paste mode. 0 turns it off.
    public var pasteDetectMilliseconds = 20
    /// New query windows a server's private messages may open per minute (0: no limit). Past
    /// that, messages from more new nicks show in the server window until a quiet minute.
    public var newQueriesPerMinute = 5
    public init() {}
}

public enum DesktopNotificationStyle: String, Sendable, Equatable {
    case osc777, osc9, bell, none
}

public struct NotifyConfig: Sendable, Equatable {
    /// Nicks watched on every server.
    public var nicks: [String] = []
    public var highlightWords: [String] = []
    public var desktop: DesktopNotificationStyle = .osc777
    /// Copy highlights into the status window.
    public var highlightsToStatus = true
    /// Desktop notifications (or bells) per minute at most (0: no limit).
    public var desktopPerMinute = 5
    public init() {}
}

public struct LoggingConfig: Sendable, Equatable {
    public var enabled = true
    public var directory = "~/.local/share/swirc/logs"
    public var stripFormatting = true
    /// Lines read back from the logs into each buffer when it is made (0: none).
    public var backfillLines = 100
    public init() {}
}

public struct CTCPConfig: Sendable, Equatable {
    /// Answer CTCP VERSION. Off by default: the reply tells anyone which client and operating
    /// system you use.
    public var version = false
    public init() {}
}

public struct SASLSettings: Sendable, Equatable {
    public enum Mechanism: String, Sendable, Equatable { case plain, external }
    public var mechanism: Mechanism
    public var username: String?
    public var password: Secret?
    public var required = true
}

public struct ServerConfig: Sendable, Equatable {
    public var name: String
    public var host: String
    public var port: Int
    public var tls: Bool
    public var tlsVerify = true
    public var tlsClientCertificate: String?
    public var tlsClientKey: String?
    public var autoconnect = true
    /// Channels to join, optionally with a key after a space (`"#secret key"`).
    public var channels: [String] = []
    public var identity = IdentityConfig()
    public var password: Secret?
    public var sasl: SASLSettings?
    /// Commands run after connecting, before autojoin. Lines starting with `/` are client commands.
    public var perform: [String] = []
    public var log = true
    public var quitMessage: String?
    public var reconnect = true

    public init(name: String, host: String, port: Int? = nil, tls: Bool = true) {
        self.name = name
        self.host = host
        self.tls = tls
        self.port = port ?? (tls ? 6697 : 6667)
    }

    /// Channel names and keys from `channels`.
    public var autojoin: [(name: String, key: String?)] {
        channels.map { entry in
            let parts = entry.split(separator: " ", maxSplits: 1).map(String.init)
            return (parts.first ?? entry, parts.count > 1 ? parts[1] : nil)
        }
    }
}

/// A token a front-end logs in with, from `[[relay.tokens]]`.
public struct RelayTokenConfig: Sendable, Equatable {
    public var name: String
    public var secret: Secret
    /// What the token may do.
    public var scope: RelayScope

    public init(name: String, secret: Secret, scope: RelayScope = .full) {
        self.name = name
        self.secret = secret
        self.scope = scope
    }
}

/// One relay for front-ends, from a `[[relay]]` table.
public struct RelayConfig: Sendable, Equatable {
    public var name: String
    public var enabled = true
    /// The Unix socket path, as written (with `~`).
    public var socket: String?
    /// TCP addresses, such as `127.0.0.1:9440`.
    public var listen: [RelayAddress] = []
    /// PEM files for the TCP listeners, as written; a non-loopback address needs both.
    public var tlsCertificate: String?
    public var tlsKey: String?
    /// Browser origins allowed to connect, normalized to lowercase without a trailing slash.
    public var allowedOrigins: [String] = []
    public var maxClients = 8
    public var syncLines = 100
    /// Empty means swirc makes a token and keeps it in the state directory.
    public var tokens: [RelayTokenConfig] = []

    public init(name: String, socket: String? = nil) {
        self.name = name
        self.socket = socket
    }
}

public struct ScriptsConfig: Sendable, Equatable {
    /// Scripts to load at start: names of files in the scripts folder, without `.lua`.
    public var load: [String] = []
    /// The settings of each script, from `[scripts.<name>]`. The script says which it has.
    var values: [String: TOMLTable] = [:]
    public init() {}
}

/// A setting a script declared with `swirc.setting`.
struct ScriptSetting: Sendable, Equatable {
    var script: String
    var name: String
    var kind: Setting.Kind
    var defaultValue: TOMLValue
    var help: String?

    /// Whether `value` is of the kind the default is.
    func accepts(_ value: TOMLValue) -> Bool {
        switch (defaultValue, value) {
        case (.string, .string), (.integer, .integer), (.boolean, .boolean): return true
        case (.array, .array(let items)): return items.allSatisfy { if case .string = $0 { return true } else { return false } }
        default: return false
        }
    }
}

public struct WindowConfig: Sendable, Equatable {
    public var name: String
    public var buffers: [String]
}

/// The whole configuration file.
public struct Config: Sendable, Equatable {
    public var identity = IdentityConfig()
    public var ui = UIConfig()
    public var notify = NotifyConfig()
    public var logging = LoggingConfig()
    public var ctcp = CTCPConfig()
    public var servers: [ServerConfig] = []
    public var windows: [WindowConfig] = []
    /// `[aliases]`: command aliases by lowercased name (see `/help alias`).
    public var aliases: [String: String] = [:]
    /// `[[relay]]`: relays for other front-ends, such as a web app.
    public var relays: [RelayConfig] = []
    public var scripts = ScriptsConfig()
    /// What the scripts loaded so far declared, in no file, so that /set and /save know them.
    var scriptSettings: [ScriptSetting] = []
    public var quitMessage = "swirc"
    /// Notes produced while loading (such as a world-readable file with passwords).
    public var warnings: [String] = []
    /// What this was read from. /set changes a value here and reads it again.
    var document = TOMLTable()

    public init() {}

    /// `$XDG_CONFIG_HOME/swirc/config.toml`, or `~/.config/swirc/config.toml`.
    public static var defaultPath: String {
        let env = ProcessInfo.processInfo.environment
        let base = env["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? (NSHomeDirectory() + "/.config")
        return base + "/swirc/config.toml"
    }

    /// Loads and validates a config file.
    public static func load(path: String) throws -> Config {
        let expanded = expandPath(path)
        guard let data = FileManager.default.contents(atPath: expanded) else {
            throw ConfigError("cannot read \(expanded)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigError("\(expanded) is not valid UTF-8")
        }
        var config = try parse(text, fileName: (expanded as NSString).lastPathComponent)
        if config.containsPlainSecrets,
           let attributes = try? FileManager.default.attributesOfItem(atPath: expanded),
           let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 != 0 {
            config.warnings.append(
                "\(expanded) contains a plain password and other users can read it; run chmod 600 on it or use *_password_command"
            )
        }
        return config
    }

    var containsPlainSecrets: Bool {
        let inServers = servers.contains { server in
            if case .plain? = server.password { return true }
            if case .plain? = server.sasl?.password { return true }
            return false
        }
        let inRelays = relays.contains { relay in
            relay.tokens.contains { token in
                if case .plain = token.secret { return true }
                return false
            }
        }
        return inServers || inRelays
    }

    public static func parse(_ text: String, fileName: String = "config.toml") throws -> Config {
        let document: TOMLTable
        do {
            document = try TOML.parse(text)
        } catch {
            throw ConfigError("\(fileName) \(error)")
        }
        return try read(document)
    }

    /// Reads and validates a parsed config. A setting added here also goes in `Setting.swift`, for /set.
    static func read(_ document: TOMLTable) throws -> Config {
        let root = TableReader(document, path: "")
        var config = Config()
        config.document = document

        if let identity = try root.table("identity") {
            config.identity = try readIdentity(identity)
            try identity.finish()
        }
        if let ui = try root.table("ui") {
            config.ui.timestampFormat = try ui.string("timestamp_format") ?? config.ui.timestampFormat
            config.ui.nicklist = try ui.bool("nicklist") ?? config.ui.nicklist
            config.ui.nicklistWidth = try ui.int("nicklist_width", range: 6...40) ?? config.ui.nicklistWidth
            config.ui.scrollbackLines = try ui.int("scrollback_lines", range: 100...1_000_000) ?? config.ui.scrollbackLines
            config.ui.autoWindows = try ui.bool("auto_windows") ?? config.ui.autoWindows
            config.ui.completionSuffix = try ui.string("completion_suffix") ?? config.ui.completionSuffix
            config.ui.pasteConfirmLines = try ui.int("paste_confirm_lines", range: 1...10_000) ?? config.ui.pasteConfirmLines
            config.ui.pasteDetectMilliseconds = try ui.int("paste_detect_ms", range: 0...1000) ?? config.ui.pasteDetectMilliseconds
            config.ui.newQueriesPerMinute = try ui.int("new_queries_per_minute", range: 0...10_000) ?? config.ui.newQueriesPerMinute
            try ui.finish()
        }
        if let notify = try root.table("notify") {
            config.notify.nicks = try notify.strings("nicks") ?? []
            config.notify.highlightWords = try notify.strings("highlight_words") ?? []
            if let style = try notify.string("desktop") {
                guard let parsed = DesktopNotificationStyle(rawValue: style.lowercased()) else {
                    throw ConfigError("notify.desktop: expected osc777, osc9, bell or none, got \"\(style)\"")
                }
                config.notify.desktop = parsed
            }
            config.notify.highlightsToStatus = try notify.bool("highlights_to_status") ?? true
            config.notify.desktopPerMinute = try notify.int("desktop_per_minute", range: 0...10_000) ?? config.notify.desktopPerMinute
            try notify.finish()
        }
        if let logging = try root.table("logging") {
            config.logging.enabled = try logging.bool("enabled") ?? true
            config.logging.directory = try logging.string("directory") ?? config.logging.directory
            config.logging.stripFormatting = try logging.bool("strip_formatting") ?? true
            config.logging.backfillLines = try logging.int("backfill_lines", range: 0...100_000) ?? config.logging.backfillLines
            try logging.finish()
        }
        if let ctcp = try root.table("ctcp") {
            config.ctcp.version = try ctcp.bool("version") ?? config.ctcp.version
            try ctcp.finish()
        }
        if let aliases = try root.table("aliases") {
            config.aliases = try readAliases(aliases)
            try aliases.finish()
        }
        if let scripts = try root.table("scripts") {
            config.scripts = try readScripts(scripts)
        }
        config.quitMessage = try root.string("quit_message") ?? config.quitMessage

        var names: Set<String> = []
        for (index, server) in (try root.tables("servers") ?? []).enumerated() {
            let parsed = try readServer(server, index: index)
            guard names.insert(parsed.name.lowercased()).inserted else {
                throw ConfigError("servers[\(index)].name: \"\(parsed.name)\" is used by more than one server")
            }
            config.servers.append(parsed)
            try server.finish()
        }
        for (index, window) in (try root.tables("windows") ?? []).enumerated() {
            guard let name = try window.string("name") else {
                throw ConfigError("windows[\(index)]: name is required")
            }
            let buffers = try window.strings("buffers") ?? []
            for pattern in buffers where BufferPattern(parsing: pattern) == nil {
                throw ConfigError("windows[\(index)].buffers: \"\(pattern)\" is not a valid pattern (use channel:server/#name, query:server/nick, server:name or status)")
            }
            config.windows.append(WindowConfig(name: name, buffers: buffers))
            try window.finish()
        }
        var relayNames: Set<String> = []
        var relaySockets: Set<String> = []
        var relayAddresses: [RelayAddress] = []
        for (index, table) in (try root.tables("relay") ?? []).enumerated() {
            let relay = try readRelay(table, index: index)
            guard relayNames.insert(relay.name.lowercased()).inserted else {
                throw ConfigError("relay[\(index)].name: \"\(relay.name)\" is used by more than one relay")
            }
            if let socket = relay.socket, !relaySockets.insert(expandPath(socket)).inserted {
                throw ConfigError("relay[\(index)].socket: \(socket) is used by more than one relay")
            }
            for address in relay.listen {
                if let other = relayAddresses.first(where: { $0.clashes(with: address) }) {
                    throw ConfigError("relay[\(index)].listen: \(address) clashes with \(other) of another relay")
                }
            }
            relayAddresses += relay.listen
            config.relays.append(relay)
            try table.finish()
        }
        try root.finish()
        return config
    }

    /// The characters a relay or token name may use; relay names end up in file names.
    static func isValidRelayName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 32 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func readRelay(_ table: TableReader, index: Int) throws -> RelayConfig {
        guard let name = try table.string("name") else {
            throw ConfigError("relay[\(index)]: name is required")
        }
        guard isValidRelayName(name) else {
            throw ConfigError("relay[\(index)].name: \"\(name)\" must be 1 to 32 letters, digits, - or _")
        }
        var relay = RelayConfig(name: name)
        relay.enabled = try table.bool("enabled") ?? true
        relay.socket = try table.string("socket")
        if let socket = relay.socket, socket.isEmpty {
            throw ConfigError("relay[\(index)].socket: must not be empty")
        }
        for text in try table.strings("listen") ?? [] {
            guard let address = RelayAddress(parsing: text) else {
                throw ConfigError("relay[\(index)].listen: \"\(text)\" is not an IP address and port, such as 127.0.0.1:9440 or [::1]:9440")
            }
            if let other = relay.listen.first(where: { $0.clashes(with: address) }) {
                throw ConfigError("relay[\(index)].listen: \(address) clashes with \(other)")
            }
            relay.listen.append(address)
        }
        guard relay.socket != nil || !relay.listen.isEmpty else {
            throw ConfigError("relay[\(index)]: set socket, such as socket = \"~/.local/state/swirc/\(name).sock\", or listen, such as listen = [\"127.0.0.1:9440\"]")
        }
        relay.tlsCertificate = try table.string("tls_certificate")
        relay.tlsKey = try table.string("tls_key")
        guard (relay.tlsCertificate == nil) == (relay.tlsKey == nil) else {
            throw ConfigError("relay[\(index)]: set both tls_certificate and tls_key, or neither")
        }
        if relay.tlsCertificate != nil, relay.listen.isEmpty {
            throw ConfigError("relay[\(index)]: tls_certificate is for listen addresses; a Unix socket needs no TLS")
        }
        if let address = relay.listen.first(where: { !$0.isLoopback }), relay.tlsCertificate == nil {
            throw ConfigError("relay[\(index)].listen: \(address) is not a loopback address, so set tls_certificate and tls_key")
        }
        for origin in try table.strings("allowed_origins") ?? [] {
            let normalized = RelaySettings.normalizedOrigin(origin)
            guard let scheme = normalized.range(of: "://"), ["http", "https"].contains(normalized[..<scheme.lowerBound]),
                  normalized[scheme.upperBound...].contains(where: { $0 != "/" }),
                  !normalized[scheme.upperBound...].contains("/") else {
                throw ConfigError("relay[\(index)].allowed_origins: \"\(origin)\" is not an origin, such as https://irc.example.net")
            }
            relay.allowedOrigins.append(normalized)
        }
        relay.maxClients = try table.int("max_clients", range: 1...64) ?? relay.maxClients
        relay.syncLines = try table.int("sync_lines", range: 0...100_000) ?? relay.syncLines
        var tokenNames: Set<String> = []
        for (tokenIndex, tokenTable) in (try table.tables("tokens") ?? []).enumerated() {
            let path = "relay[\(index)].tokens[\(tokenIndex)]"
            guard let tokenName = try tokenTable.string("name") else { throw ConfigError("\(path): name is required") }
            guard isValidRelayName(tokenName) else {
                throw ConfigError("\(path).name: \"\(tokenName)\" must be 1 to 32 letters, digits, - or _")
            }
            guard tokenNames.insert(tokenName.lowercased()).inserted else {
                throw ConfigError("\(path).name: \"\(tokenName)\" is used by more than one token of this relay")
            }
            guard let secret = try readSecret(tokenTable, prefix: "token") else {
                throw ConfigError("\(path): set token, token_env or token_command")
            }
            if case .plain(let value) = secret, value.utf8.count < 16 {
                throw ConfigError("\(path).token: use at least 16 characters; a long random token is best")
            }
            let scopeName = try tokenTable.string("scope") ?? "full"
            guard let scope = RelayScope(rawValue: scopeName) else {
                throw ConfigError("\(path).scope: \"\(scopeName)\" must be full, read or notify")
            }
            relay.tokens.append(RelayTokenConfig(name: tokenName, secret: secret, scope: scope))
            try tokenTable.finish()
        }
        return relay
    }

    static func readScripts(_ table: TableReader) throws -> ScriptsConfig {
        var scripts = ScriptsConfig()
        scripts.load = try table.strings("load") ?? []
        for name in scripts.load where !Script.isValidName(name) {
            throw ConfigError("scripts.load: \"\(name)\" is not a script name (letters, digits, - and _, without .lua)")
        }
        for name in table.table.keys where name != "load" {
            guard Script.isValidName(name) else { throw ConfigError("scripts.\(name): not a script name") }
            scripts.values[name] = try table.table(name)?.table
        }
        return scripts
    }

    static func readAliases(_ table: TableReader) throws -> [String: String] {
        var aliases: [String: String] = [:]
        for key in table.table.keys {
            guard let body = try table.string(key) else { continue }
            let name = Aliases.normalizedName(key)
            if let problem = Aliases.problem(withName: name) ?? Aliases.problem(withBody: body) {
                throw ConfigError("aliases.\(key): \(problem)")
            }
            guard aliases[name] == nil else {
                throw ConfigError("aliases.\(key): \"\(name)\" is defined more than once")
            }
            aliases[name] = body.trimmingCharacters(in: .whitespaces)
        }
        return aliases
    }

    static func readIdentity(_ table: TableReader) throws -> IdentityConfig {
        IdentityConfig(
            nick: try table.string("nick"),
            alternateNicks: try table.strings("alt_nicks"),
            user: try table.string("user"),
            realname: try table.string("realname")
        )
    }

    static func readSecret(_ table: TableReader, prefix: String) throws -> Secret? {
        let plain = try table.string(prefix)
        let env = try table.string(prefix + "_env")
        let command = try table.string(prefix + "_command")
        let given = [plain, env, command].compactMap { $0 }
        if given.count > 1 {
            throw ConfigError("\(table.path): use only one of \(prefix), \(prefix)_env and \(prefix)_command")
        }
        if let plain { return .plain(plain) }
        if let env { return .environment(env) }
        if let command { return .command(command) }
        return nil
    }

    static func readServer(_ table: TableReader, index: Int) throws -> ServerConfig {
        guard let name = try table.string("name"), !name.isEmpty else {
            throw ConfigError("servers[\(index)]: name is required")
        }
        guard !name.contains("/"), !name.contains(" ") else {
            throw ConfigError("servers[\(index)].name: \"\(name)\" must not contain spaces or slashes")
        }
        guard let host = try table.string("host"), !host.isEmpty else {
            throw ConfigError("servers[\(index)]: host is required")
        }
        let tls = try table.bool("tls") ?? true
        var server = ServerConfig(name: name, host: host, port: try table.int("port", range: 1...65535), tls: tls)
        server.tlsVerify = try table.bool("tls_verify") ?? true
        server.tlsClientCertificate = try table.string("tls_client_cert")
        server.tlsClientKey = try table.string("tls_client_key")
        server.autoconnect = try table.bool("autoconnect") ?? true
        server.channels = try table.strings("channels") ?? []
        server.identity = try readIdentity(table)
        server.password = try readSecret(table, prefix: "password")
        server.perform = try table.strings("perform") ?? []
        server.log = try table.bool("log") ?? true
        server.quitMessage = try table.string("quit_message")
        server.reconnect = try table.bool("reconnect") ?? true

        // A SASL password alone means PLAIN, so /set can turn SASL on one setting at a time.
        let hasPassword = ["sasl_password", "sasl_password_env", "sasl_password_command"].contains(where: table.has)
        if let mechanism = try table.string("sasl_mechanism") ?? (hasPassword ? "plain" : nil) {
            guard let parsed = SASLSettings.Mechanism(rawValue: mechanism.lowercased()) else {
                throw ConfigError("servers[\(index)].sasl_mechanism: expected plain or external, got \"\(mechanism)\"")
            }
            var sasl = SASLSettings(mechanism: parsed)
            sasl.username = try table.string("sasl_username")
            sasl.password = try readSecret(table, prefix: "sasl_password")
            sasl.required = try table.bool("sasl_required") ?? true
            if parsed == .plain, sasl.password == nil {
                throw ConfigError("servers[\(index)]: sasl_mechanism = \"plain\" needs sasl_password, sasl_password_env or sasl_password_command")
            }
            if parsed == .external, server.tlsClientCertificate == nil {
                throw ConfigError("servers[\(index)]: sasl_mechanism = \"external\" needs tls_client_cert")
            }
            server.sasl = sasl
        } else {
            for key in ["sasl_username", "sasl_required"] where table.has(key) {
                throw ConfigError("servers[\(index)].\(key) is set but sasl_mechanism is missing")
            }
        }
        return server
    }

    /// The identity used for `server`: server values, then `[identity]`, then the login name.
    public func resolvedIdentity(for server: ServerConfig) -> (nick: String, alternateNicks: [String], user: String, realname: String) {
        let login = Self.loginName
        let nick = server.identity.nick ?? identity.nick ?? login
        let alternates = server.identity.alternateNicks ?? identity.alternateNicks ?? [nick + "_", nick + "__"]
        let user = server.identity.user ?? identity.user ?? login
        let realname = server.identity.realname ?? identity.realname ?? nick
        return (nick, alternates, user, realname)
    }

    static var loginName: String {
        let env = ProcessInfo.processInfo.environment
        let raw = env["USER"] ?? env["LOGNAME"] ?? "swirc"
        let cleaned = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return cleaned.isEmpty ? "swirc" : String(cleaned.prefix(16))
    }

    public static func expandPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// A commented example configuration.
    public static let sample = """
    # swirc configuration. Save as ~/.config/swirc/config.toml

    quit_message = "swirc"

    [identity]                 # defaults for every server
    nick = "yournick"
    alt_nicks = ["yournick_", "yournick__"]
    user = "yournick"
    realname = "Your Name"

    [ui]
    timestamp_format = "%H:%M"  # strftime format
    nicklist = true
    nicklist_width = 16
    scrollback_lines = 5000
    auto_windows = true         # a window per channel and query unless a [[windows]] entry claims it
    new_queries_per_minute = 5  # more private messages from new nicks wait in the server window

    [notify]
    nicks = ["friend1", "friend2"]   # alert when they come online on any server
    highlight_words = ["swirc"]
    desktop = "osc777"               # osc777, osc9, bell or none
    desktop_per_minute = 5           # at most this many notifications a minute (0: no limit)

    [logging]
    enabled = true
    directory = "~/.local/share/swirc/logs"
    backfill_lines = 100        # lines read back from the logs when a window opens (0: none)

    [ctcp]
    version = false             # true answers CTCP VERSION with swirc's version and your OS

    [[servers]]
    name = "libera"
    host = "irc.libera.chat"
    port = 6697
    tls = true
    autoconnect = true
    channels = ["#swift"]
    # nick = "othernick"         # overrides [identity] on this server
    sasl_mechanism = "plain"
    sasl_username = "yournick"
    sasl_password_command = "security find-generic-password -s libera -w"
    # perform = ["/msg NickServ IDENTIFY ...", "MODE $nick +i"]

    # Aliases: /name runs the command. $0, $1 ... are the words typed after the alias, $1- is
    # word 1 to the end, $* is all of them, $N your nick and $C the current channel; ; separates
    # commands. /alias adds and changes aliases while swirc runs (see /help alias).
    # [aliases]
    # ns = "/msg NickServ $*"
    # slap = "/me slaps $0 around a bit with a large trout"

    # Lua scripts: files in ~/.config/swirc/scripts, by name without .lua (see /help script).
    # [scripts]
    # load = ["rejoin"]
    #
    # [scripts.rejoin]           # a script's own settings; /set scripts lists them
    # delay = 10

    # An ircII-style window that merges channels and queries from several servers.
    # [[windows]]
    # name = "chat"
    # buffers = ["channel:libera/#swift", "query:*/*"]

    # A relay lets other front-ends, such as a web app, attach to this swirc. Each [[relay]]
    # table is a separate relay with its own listeners and tokens. With no [[relay.tokens]],
    # swirc makes a full token and saves it as relay-<name>.token next to its state file.
    # /reload applies relay changes.
    # [[relay]]
    # name = "local"
    # socket = "~/.local/state/swirc/local.sock"   # Unix socket, only you can connect
    # max_clients = 8
    # sync_lines = 100                              # lines per buffer a front-end gets on attach
    #
    # [[relay.tokens]]
    # name = "web"
    # token_command = "security find-generic-password -s swirc-relay-web -w"
    # scope = "full"                                # full, read (no input) or notify (alerts only)

    # A relay on the network. An address that is not loopback (127.0.0.1, ::1) needs TLS.
    # [[relay]]
    # name = "lan"
    # listen = ["192.168.1.10:9440"]
    # tls_certificate = "~/.config/swirc/relay.crt"
    # tls_key = "~/.config/swirc/relay.key"
    # allowed_origins = []                          # web pages allowed to connect from a browser
    #
    # [[relay.tokens]]
    # name = "ipad"
    # token_env = "SWIRC_RELAY_IPAD"
    """
}

/// Reads typed values from a TOML table and reports unknown keys.
final class TableReader {
    let table: TOMLTable
    let path: String
    private var used: Set<String> = []

    init(_ table: TOMLTable, path: String) {
        self.table = table
        self.path = path
    }

    private func name(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

    func has(_ key: String) -> Bool { table[key] != nil }

    func string(_ key: String) throws -> String? {
        used.insert(key)
        guard let value = table[key] else { return nil }
        guard case .string(let s) = value else { throw ConfigError("\(name(key)): expected a string, got \(value.typeName)") }
        return s
    }

    func bool(_ key: String) throws -> Bool? {
        used.insert(key)
        guard let value = table[key] else { return nil }
        guard case .boolean(let b) = value else { throw ConfigError("\(name(key)): expected true or false, got \(value.typeName)") }
        return b
    }

    func int(_ key: String, range: ClosedRange<Int>? = nil) throws -> Int? {
        used.insert(key)
        guard let value = table[key] else { return nil }
        guard case .integer(let n) = value else { throw ConfigError("\(name(key)): expected an integer, got \(value.typeName)") }
        if let range, !range.contains(Int(n)) {
            throw ConfigError("\(name(key)): \(n) is outside \(range.lowerBound)...\(range.upperBound)")
        }
        return Int(n)
    }

    func strings(_ key: String) throws -> [String]? {
        used.insert(key)
        guard let value = table[key] else { return nil }
        guard case .array(let items) = value else { throw ConfigError("\(name(key)): expected an array of strings, got \(value.typeName)") }
        return try items.enumerated().map { index, item in
            guard case .string(let s) = item else {
                throw ConfigError("\(name(key))[\(index)]: expected a string, got \(item.typeName)")
            }
            return s
        }
    }

    func table(_ key: String) throws -> TableReader? {
        used.insert(key)
        guard let value = table[key] else { return nil }
        guard case .table(let t) = value else { throw ConfigError("\(name(key)): expected a table, got \(value.typeName)") }
        return TableReader(t, path: name(key))
    }

    func tables(_ key: String) throws -> [TableReader]? {
        used.insert(key)
        guard let value = table[key] else { return nil }
        guard case .array(let items) = value else {
            throw ConfigError("\(name(key)): expected [[\(key)]] entries, got \(value.typeName)")
        }
        return try items.enumerated().map { index, item in
            guard case .table(let t) = item else {
                throw ConfigError("\(name(key))[\(index)]: expected a table, got \(item.typeName)")
            }
            return TableReader(t, path: "\(name(key))[\(index)]")
        }
    }

    /// Throws for keys that were never read, which catches typos.
    func finish() throws {
        for key in table.keys where !used.contains(key) {
            throw ConfigError("\(name(key)): unknown setting")
        }
    }
}
