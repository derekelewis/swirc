import Foundation
import TOML

/// A config setting that /set can show and change.
struct Setting {
    enum Kind: Equatable, Sendable {
        case text, number, onOff, list
        /// A plain password: never shown.
        case password
        case choice([String])
    }

    /// `ui.nicklist`, or `servers.libera.nick`.
    let name: String
    let kind: Kind
    /// Where it is in the config file. Servers are numbered.
    let path: [String]
    /// The value in use, defaults included; nil when it is not set and has no fixed default.
    let value: TOMLValue?
    /// What a script says about its setting.
    let help: String?

    init(_ path: [String], _ kind: Kind, _ value: TOMLValue?, name: String? = nil, help: String? = nil) {
        self.help = help
        self.name = name ?? path.joined(separator: ".")
        self.kind = kind
        self.path = path
        self.value = value
    }

    /// A password can be written as `password`, `password_env` or `password_command`, and the
    /// config takes only one. These are the paths of the other two.
    var otherPasswordForms: [[String]] {
        for prefix in ["sasl_password", "password"] {
            let forms = [prefix, prefix + "_env", prefix + "_command"]
            guard let key = path.last, forms.contains(key) else { continue }
            return forms.filter { $0 != key }.map { path.dropLast() + [$0] }
        }
        return []
    }

    // MARK: Values as typed

    /// Reads a value as typed after /set. Ranges are checked when the config is read.
    func parse(_ typed: String) throws -> TOMLValue {
        switch kind {
        case .text, .password:
            // Quotes keep spaces at the ends, and "" is an empty value.
            if typed.hasPrefix("\""), let words = Self.words(in: typed), words.count == 1 { return .string(words[0]) }
            return .string(typed)
        case .number:
            guard let number = Int64(typed) else { throw ConfigError("\(name): expected a number, got \(typed)") }
            return .integer(number)
        case .onOff:
            switch typed.lowercased() {
            case "on", "true", "yes": return .boolean(true)
            case "off", "false", "no": return .boolean(false)
            default: throw ConfigError("\(name): expected on or off, got \(typed)")
            }
        case .choice(let choices):
            guard choices.contains(typed.lowercased()) else {
                throw ConfigError("\(name): expected \(choices.joined(separator: ", ")), got \(typed)")
            }
            return .string(typed.lowercased())
        case .list:
            guard let words = Self.words(in: typed) else { throw ConfigError("\(name): a quote is not closed") }
            return .array(words.filter { !$0.isEmpty }.map { .string($0) })
        }
    }

    /// The value as it would be typed, with passwords hidden.
    var shown: String {
        guard let value else { return "(not set)" }
        switch value {
        case .string(let text):
            if kind == .password { return "***" }
            let plain = !text.isEmpty && !text.hasPrefix("\"") && text.first != " " && text.last != " "
            return plain ? text : Self.quoted(text)
        case .boolean(let on): return on ? "on" : "off"
        case .array(let items):
            if items.isEmpty { return "\"\"" }
            // Any of them can be a login, through an alias or a service we don't know.
            if path.last == "perform" { return "(\(items.count) set, not shown because they can hold passwords)" }
            return items.map { item in
                guard case .string(let text) = item else { return item.source }
                return text.isEmpty || text.contains(where: { $0 == " " || $0 == "\"" }) ? Self.quoted(text) : text
            }.joined(separator: " ")
        default: return value.source
        }
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Splits at spaces. Double quotes keep spaces, and `\"` and `\\` stand for `"` and `\` inside
    /// them. Nil when a quote is not closed.
    static func words(in text: String) -> [String]? {
        var words: [String] = []
        var word: String?
        var quoted = false
        var escaped = false
        for character in text {
            if quoted {
                if escaped {
                    if character != "\"" && character != "\\" { word?.append("\\") }
                    word?.append(character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    quoted = false
                } else {
                    word?.append(character)
                }
            } else if character == " " {
                if let done = word { words.append(done) }
                word = nil
            } else if character == "\"" {
                quoted = true
                word = word ?? ""
            } else {
                word = (word ?? "") + String(character)
            }
        }
        if quoted { return nil }
        if let word { words.append(word) }
        return words
    }
}

/// What /set and /server changed since the config file was read or saved.
struct ConfigChanges {
    /// Settings with the value to write; nil takes one out.
    var settings: [(name: String, value: TOMLValue?)] = []
    var added: [(name: String, table: TOMLTable)] = []
    /// Names of servers.
    var removed: [String] = []
    /// Every setting that isn't in the file as it is now, those of added servers included.
    var names: Set<String> = []
    /// Scripts' settings are only known from the scripts, so the file's config needs telling.
    var scriptSettings: [ScriptSetting] = []

    var isEmpty: Bool { settings.isEmpty && added.isEmpty && removed.isEmpty }

    /// For the user, without values.
    var summary: String {
        (settings.map(\.name) + added.map { "\($0.name) (added)" } + removed.map { "\($0) (removed)" }).joined(separator: ", ")
    }
}

extension Config {
    /// Every setting /set knows, with its value here. Lists that have commands of their own
    /// (aliases, the notify list), `[[windows]]` and `[[relay]]` are not among them.
    var settings: [Setting] {
        func text(_ value: String?) -> TOMLValue? { value.map { .string($0) } }
        func number(_ value: Int) -> TOMLValue { .integer(Int64(value)) }
        func list(_ values: [String]?) -> TOMLValue? { values.map { .array($0.map { .string($0) }) } }

        var all = [
            Setting(["quit_message"], .text, text(quitMessage)),
            Setting(["identity", "nick"], .text, text(identity.nick)),
            Setting(["identity", "alt_nicks"], .list, list(identity.alternateNicks)),
            Setting(["identity", "user"], .text, text(identity.user)),
            Setting(["identity", "realname"], .text, text(identity.realname)),
            Setting(["ui", "timestamp_format"], .text, text(ui.timestampFormat)),
            Setting(["ui", "nicklist"], .onOff, .boolean(ui.nicklist)),
            Setting(["ui", "nicklist_width"], .number, number(ui.nicklistWidth)),
            Setting(["ui", "scrollback_lines"], .number, number(ui.scrollbackLines)),
            Setting(["ui", "auto_windows"], .onOff, .boolean(ui.autoWindows)),
            Setting(["ui", "completion_suffix"], .text, text(ui.completionSuffix)),
            Setting(["ui", "paste_confirm_lines"], .number, number(ui.pasteConfirmLines)),
            Setting(["ui", "paste_detect_ms"], .number, number(ui.pasteDetectMilliseconds)),
            Setting(["ui", "new_queries_per_minute"], .number, number(ui.newQueriesPerMinute)),
            Setting(["notify", "highlight_words"], .list, list(notify.highlightWords)),
            Setting(["notify", "desktop"], .choice(["osc777", "osc9", "bell", "none"]), text(notify.desktop.rawValue)),
            Setting(["notify", "desktop_per_minute"], .number, number(notify.desktopPerMinute)),
            Setting(["notify", "highlights_to_status"], .onOff, .boolean(notify.highlightsToStatus)),
            Setting(["logging", "enabled"], .onOff, .boolean(logging.enabled)),
            Setting(["logging", "directory"], .text, text(logging.directory)),
            Setting(["logging", "strip_formatting"], .onOff, .boolean(logging.stripFormatting)),
            Setting(["logging", "backfill_lines"], .number, number(logging.backfillLines)),
            Setting(["ctcp", "version"], .onOff, .boolean(ctcp.version)),
            Setting(["scripts", "load"], .list, list(scripts.load)),
        ]
        all += scriptSettings.map { Setting(["scripts", $0.script, $0.name], $0.kind, value(of: $0), help: $0.help) }
        for (index, server) in servers.enumerated() {
            func add(_ key: String, _ kind: Setting.Kind, _ value: TOMLValue?) {
                all.append(Setting(["servers", String(index), key], kind, value, name: "servers.\(server.name).\(key)"))
            }
            func addSecret(_ prefix: String, _ secret: Secret?) {
                var plain: String?, environment: String?, command: String?
                switch secret {
                case .plain(let value)?: plain = value
                case .environment(let value)?: environment = value
                case .command(let value)?: command = value
                case nil: break
                }
                add(prefix, .password, text(plain))
                add(prefix + "_env", .text, text(environment))
                add(prefix + "_command", .text, text(command))
            }
            add("host", .text, text(server.host))
            add("port", .number, number(server.port))
            add("tls", .onOff, .boolean(server.tls))
            add("tls_verify", .onOff, .boolean(server.tlsVerify))
            add("tls_client_cert", .text, text(server.tlsClientCertificate))
            add("tls_client_key", .text, text(server.tlsClientKey))
            add("autoconnect", .onOff, .boolean(server.autoconnect))
            add("reconnect", .onOff, .boolean(server.reconnect))
            add("channels", .list, list(server.channels))
            add("nick", .text, text(server.identity.nick))
            add("alt_nicks", .list, list(server.identity.alternateNicks))
            add("user", .text, text(server.identity.user))
            add("realname", .text, text(server.identity.realname))
            addSecret("password", server.password)
            add("sasl_mechanism", .choice(["plain", "external"]), text(server.sasl?.mechanism.rawValue))
            add("sasl_username", .text, text(server.sasl?.username))
            addSecret("sasl_password", server.sasl?.password)
            add("sasl_required", .onOff, server.sasl.map { .boolean($0.required) })
            add("perform", .list, list(server.perform))
            add("log", .onOff, .boolean(server.log))
            add("quit_message", .text, text(server.quitMessage))
        }
        return all
    }

    /// Adds a script's setting, or replaces what an earlier run of the script said about it.
    mutating func declare(_ setting: ScriptSetting) {
        scriptSettings.removeAll { $0.script == setting.script && $0.name == setting.name }
        scriptSettings.append(setting)
    }

    /// The value in use: the default when none is set, or one of the wrong kind.
    func value(of setting: ScriptSetting) -> TOMLValue {
        guard let value = scripts.values[setting.script]?[setting.name], setting.accepts(value) else { return setting.defaultValue }
        return value
    }

    func setting(named name: String) -> Setting? {
        settings.first { $0.name.lowercased() == name.lowercased() }
    }

    /// This config with one setting changed, or back at its default (nil). Throws what reading
    /// a file with that value would.
    func changing(_ setting: Setting, to value: TOMLValue?) throws -> Config {
        var changed = document
        if value != nil {
            for other in setting.otherPasswordForms { _ = changed.set(nil, at: other) }
        }
        guard changed.set(value, at: setting.path) else { throw ConfigError("\(setting.name) can't be changed here") }
        return try reading(changed, serverNames: servers.map(\.name))
    }

    /// This config with a server added after the others. `table` holds what a `[[servers]]` table would.
    func adding(server name: String, _ table: TOMLTable) throws -> Config {
        var changed = document
        changed["servers"] = .array(serverTables + [.table(table)])
        return try reading(changed, serverNames: servers.map(\.name) + [name])
    }

    /// This config without the server at `index`.
    func removingServer(at index: Int) throws -> Config {
        var tables = serverTables
        var names = servers.map(\.name)
        tables.remove(at: index)
        names.remove(at: index)
        var changed = document
        changed["servers"] = tables.isEmpty ? nil : .array(tables)
        return try reading(changed, serverNames: names)
    }

    private var serverTables: [TOMLValue] {
        guard case .array(let tables)? = document["servers"] else { return [] }
        return tables
    }

    /// Reads a changed document. Errors name a server as /set does, not by its place in the file.
    private func reading(_ changed: TOMLTable, serverNames: [String]) throws -> Config {
        do {
            var config = try Config.read(changed)
            config.warnings = warnings
            config.scriptSettings = scriptSettings
            return config
        } catch let error as ConfigError {
            var message = error.message
            for (index, name) in serverNames.enumerated() {
                message = message.replacingOccurrences(of: "servers[\(index)]", with: "servers.\(name)")
            }
            throw ConfigError(message)
        }
    }

    /// What to write so that the file `saved` came from holds this config. Servers are told apart
    /// by name, since adding and removing them changes their places.
    func changes(since saved: Config) -> ConfigChanges {
        var changes = ConfigChanges()
        changes.scriptSettings = scriptSettings
        func place(_ name: String, in config: Config) -> Int? {
            config.servers.firstIndex { $0.name.lowercased() == name.lowercased() }
        }
        for setting in settings {
            let value = document.value(at: setting.path)
            var savedPath = setting.path
            if setting.path[0] == "servers", let index = Int(setting.path[1]) {
                guard let savedIndex = place(servers[index].name, in: saved) else {
                    if value != nil { changes.names.insert(setting.name) }
                    continue
                }
                savedPath[1] = String(savedIndex)
            }
            if value != saved.document.value(at: savedPath) {
                changes.settings.append((setting.name, value))
                changes.names.insert(setting.name)
            }
        }
        for (server, table) in zip(servers, serverTables) where place(server.name, in: saved) == nil {
            if case .table(let table) = table { changes.added.append((server.name, table)) }
        }
        changes.removed = saved.servers.map(\.name).filter { place($0, in: self) == nil }
        return changes
    }

    /// Writes `changes` to the config file at `path`, which may have been edited since it was
    /// read, and leaves the rest of it as it is. A missing file is made, readable only by the user.
    static func save(_ changes: ConfigChanges, path: String) throws {
        // Through a symlink, so a config kept in a dotfiles folder stays there.
        let url = URL(fileURLWithPath: expandPath(path)).resolvingSymlinksInPath()
        let manager = FileManager.default
        let exists = manager.fileExists(atPath: url.path)
        var text = ""
        if exists {
            guard let data = manager.contents(atPath: url.path), let contents = String(data: data, encoding: .utf8) else {
                throw ConfigError("cannot read \(url.path)")
            }
            text = contents
        }
        let fileName = url.lastPathComponent
        var onDisk = try parse(text, fileName: fileName)
        onDisk.scriptSettings = changes.scriptSettings
        let edits = try changes.settings.map { change in
            guard let setting = onDisk.setting(named: change.name) else {
                throw ConfigError("\(change.name): that server is no longer in \(fileName)")
            }
            return (path: setting.path, value: change.value)
        }
        for server in changes.added where onDisk.servers.contains(where: { $0.name.lowercased() == server.name.lowercased() }) {
            throw ConfigError("\(server.name) was added to \(fileName) since it was read; /reload uses that one")
        }
        let removed = Set(changes.removed.map { $0.lowercased() })
        // New values first, so that one replacing another form of a password lands next to it.
        do {
            text = try TOML.edit(text, edits.filter { $0.value != nil } + edits.filter { $0.value == nil })
            // From the last one up, so that the places of the others hold.
            for (index, server) in onDisk.servers.enumerated().reversed() where removed.contains(server.name.lowercased()) {
                text = try TOML.remove(index, from: "servers", in: text)
            }
            for server in changes.added { text = try TOML.append(server.table, to: "servers", in: text) }
        } catch let error as TOMLEditError {
            var name = onDisk.settings.first { $0.path == error.path }?.name ?? error.path.joined(separator: ".")
            if error.path.count == 2, error.path[0] == "servers", let index = Int(error.path[1]) {
                name = "servers.\(onDisk.servers[index].name)"
            }
            throw ConfigError("can't change \(name) in \(fileName) as it is written; change it there by hand")
        }
        _ = try parse(text, fileName: fileName)

        if exists {
            // Moved into place whole, with the permissions the file had.
            let mode = try manager.attributesOfItem(atPath: url.path)[.posixPermissions]
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(fileName).\(UUID().uuidString)")
            do {
                try writePrivately(text, to: temporary)
                try manager.setAttributes([.posixPermissions: mode ?? 0o600], ofItemAtPath: temporary.path)
                _ = try manager.replaceItemAt(url, withItemAt: temporary)
            } catch {
                try? manager.removeItem(at: temporary)
                throw (error as? ConfigError) ?? ConfigError("cannot write \(url.path): \(error.localizedDescription)")
            }
        } else {
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
            try writePrivately(text, to: url)
        }
    }

    /// Makes a file only the user can read. It is private before the text goes in, because
    /// `createFile` sets the permissions after writing.
    private static func writePrivately(_ text: String, to url: URL) throws {
        let manager = FileManager.default
        guard manager.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
            throw ConfigError("cannot write in \(url.deletingLastPathComponent().path)")
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: Data(text.utf8))
    }
}
