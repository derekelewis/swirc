import Foundation
import TOML

extension Client {
    /// `/server add`, `modify`, `remove` and `list`. Anything else is a server to connect to.
    func commandServer(_ words: [String], _ arguments: String) {
        switch words.first?.lowercased() {
        case "add": addServerCommand(Array(words.dropFirst()))
        case "modify": modifyServerCommand(arguments)
        case "remove", "delete", "del": removeServerCommand(words.count == 2 ? words[1] : nil)
        case "list": listServers()
        case "connect": commandConnect(Array(words.dropFirst()))
        default: commandConnect(words)
        }
    }

    func listServers() {
        let out = outputBuffer
        if serverOrder.isEmpty { info(out, "No servers.") }
        for name in serverOrder {
            guard let s = servers[name] else { continue }
            let state: String
            switch s.status {
            case .connected: state = "connected as \(s.nick)\(s.secure ? " (TLS)" : "")"
            case .connecting: state = "connecting"
            case .registering: state = "registering"
            case .disconnected: state = "disconnected"
            case .waitingToReconnect(let at): state = "reconnecting in \(max(0, Int(at.timeIntervalSince(environment.now()))))s"
            }
            info(out, "\u{02}\(name)\u{02} \(s.config.host):\(s.config.port) — \(state)")
        }
    }

    /// Whether to use TLS on a port when the user doesn't say.
    nonisolated static func usesTLS(port: Int?) -> Bool { port != 6667 }

    private func configured(_ name: String) -> Int? {
        config.servers.firstIndex { $0.name.lowercased() == name.lowercased() }
    }

    private func running(_ name: String) -> ServerState? {
        serverOrder.first { $0.lowercased() == name.lowercased() }.flatMap { servers[$0] }
    }

    /// `/server add [name] <host> [port] [-tls|-notls] [-auto|-noauto]`, or `/server add <name>`
    /// for a server that was reached with /connect.
    private func addServerCommand(_ words: [String]) {
        let out = outputBuffer
        // What was typed can hold a password, as in irssi's /server add, so it isn't repeated.
        let usage = "Usage: /server add [name] <host> [port] [-tls|-notls] [-noauto]. /server modify sets the rest."
        var tls: Bool?
        var autoconnect = true
        var port: Int?
        var names: [String] = []
        for word in words {
            switch word.lowercased() {
            case "-tls", "-ssl": tls = true
            case "-notls", "-nossl": tls = false
            case "-auto": autoconnect = true
            case "-noauto": autoconnect = false
            default:
                if !names.isEmpty, port == nil, let number = Int(word) {
                    port = number
                } else if !word.hasPrefix("-"), names.count < 2, port == nil {
                    names.append(word)
                } else {
                    error(out, usage)
                    return
                }
            }
        }
        guard var host = names.last else { error(out, usage); return }
        // WeeChat's host/port.
        if port == nil, let slash = host.lastIndex(of: "/"), let number = Int(host[host.index(after: slash)...]) {
            port = number
            host = String(host[..<slash])
        }
        var name = names.count == 2 ? names[0] : Self.shortName(for: host)
        if names.count == 1, let known = running(host) ?? servers.values.first(where: { $0.config.host.lowercased() == host.lowercased() }) {
            name = known.name
            host = known.config.host
            if port == nil, tls == nil {
                port = known.config.port
                tls = known.config.tls
            }
        } else if names.count == 1, port == nil, !host.contains(where: { $0 == "." || $0 == ":" }), host != "localhost" {
            // A name meant for a server swirc doesn't know, rather than an address.
            error(out, "\(name) needs an address: /server add \(name) <host>")
            return
        }
        if let index = configured(name) {
            let existing = config.servers[index]
            error(out, "\(existing.name) is set up already, for \(existing.host). Change it with /server modify \(existing.name), or give this one another name: /server add <name> <host>")
            return
        }
        // The same name for another network would move the running server, channels and all, to the new host.
        if let other = running(name), other.config.host.lowercased() != host.lowercased() {
            error(out, "\(other.name) is a server you are using already, at \(other.config.host). Give this one another name: /server add <name> <host>")
            return
        }

        let useTLS = tls ?? Self.usesTLS(port: port)
        let server = ServerConfig(name: name, host: host, port: port, tls: useTLS)
        var table = TOMLTable([("name", .string(name)), ("host", .string(host))])
        if server.port != ServerConfig(name: name, host: host, tls: useTLS).port { table["port"] = .integer(Int64(server.port)) }
        if !useTLS { table["tls"] = .boolean(false) }
        if !autoconnect { table["autoconnect"] = .boolean(false) }
        let new: Config
        do {
            new = try config.adding(server: name, table)
        } catch {
            self.error(out, "Not added: \(error)")
            return
        }
        let changes = apply(new, reloading: false)
        let connect = running(name)?.connection == nil ? "/connect \(name) connects, " : ""
        info(out, "Added \(name): \(host), port \(server.port) \(useTLS ? "with" : "without") TLS. \(connect)/save keeps it for next time.")
        for change in changes { info(out, "  " + change) }
    }

    /// `/server modify <name> [<setting> <value>]`: /set for one server.
    private func modifyServerCommand(_ arguments: String) {
        let out = outputBuffer
        let (_, rest) = Self.splitCommandLine("/" + arguments)
        let typed = rest.prefix { $0 != " " }
        guard !typed.isEmpty else {
            error(out, "Usage: /server modify <name> [<setting> <value>]")
            return
        }
        guard let index = configured(String(typed)) else {
            if let server = running(String(typed)) {
                error(out, "\(server.name) has no settings yet. /server add \(server.name) gives it some.")
            } else {
                error(out, "No server \(typed). /server list shows them.")
            }
            return
        }
        let prefix = "servers.\(config.servers[index].name)."
        let change = rest.dropFirst(typed.count).drop { $0 == " " }
        let (option, setting) = Self.splitCommandLine("/" + change)
        commandSet(option == "-default" && !setting.isEmpty ? "-default \(prefix)\(setting)" : prefix + change)
    }

    /// `/server remove <name>`: disconnects, closes its windows and takes it out of the config.
    private func removeServerCommand(_ typed: String?) {
        guard let typed else { error(outputBuffer, "Usage: /server remove <name>"); return }
        let index = configured(typed)
        let server = running(typed)
        guard let name = server?.name ?? index.map({ config.servers[$0].name }) else {
            error(outputBuffer, "No server \(typed). /server list shows them.")
            return
        }
        if let index {
            do {
                apply(try config.removingServer(at: index), reloading: false)
            } catch {
                self.error(outputBuffer, "Not removed: \(error)")
                return
            }
        }
        let wasUp = server.map { $0.status != .disconnected } ?? false
        if let server { removeServer(server) }
        let unsaved = unsavedChanges.removed.contains { $0.lowercased() == name.lowercased() }
        // The window this was typed in may have closed.
        info(outputBuffer, "Removed \(name)\(wasUp ? " and disconnected from it" : "").\(unsaved ? " /save takes it out of the config file; /reload brings it back." : "")")
    }

    /// Completes `/server` subcommands, server names, and settings after `/server modify <name>`.
    func serverCandidates(for word: String, line: String) -> [String] {
        let words = line.split(separator: " ").map(String.init)
        let typed = word.lowercased()
        let names = serverOrder.filter { $0.lowercased().hasPrefix(typed) }
        if words.count <= 2 { return ["add", "modify", "remove", "list"].filter { $0.hasPrefix(typed) } + names }
        if words[1].lowercased() == "add", word.hasPrefix("-") {
            return ["-tls", "-notls", "-noauto"].filter { $0.hasPrefix(typed) }
        }
        if words.count == 3 { return names }
        guard words[1].lowercased() == "modify" else { return [] }
        let prefix = "servers.\(words[2])."
        if words.count == 4 || (words.count == 5 && words[3] == "-default") {
            if word.hasPrefix("-") { return ["-default"].filter { $0.hasPrefix(typed) } }
            return settingCandidates(for: prefix + word, line: "/set \(prefix)\(word)").map { String($0.dropFirst(prefix.count)) }
        }
        return words.count == 5 ? settingCandidates(for: word, line: "/set \(prefix)\(words[3]) \(word)") : []
    }
}
