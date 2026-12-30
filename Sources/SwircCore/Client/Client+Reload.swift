import Foundation
import IRCProtocol

extension Client {
    /// `/reload`: reads the config file again and applies what can change while swirc runs.
    /// A file with an error changes nothing.
    func commandReload() {
        let out = outputBuffer
        guard let path = environment.configPath else {
            error(out, "There is no config file to reload.")
            return
        }
        guard FileManager.default.fileExists(atPath: Config.expandPath(path)) else {
            error(out, "No config file at \(path). Run swirc --sample-config for a template.")
            return
        }
        var loaded: Config
        do {
            loaded = try Config.load(path: path)
        } catch {
            self.error(out, "Not reloaded: \(error)")
            info(out, "Fix the file and /reload again; the current settings stay in use.")
            return
        }
        loaded.scriptSettings = config.scriptSettings
        for warning in loaded.warnings { self.error(out, warning) }
        let dropped = unsavedChanges
        var changes = apply(loaded)
        savedConfig = loaded
        if !dropped.isEmpty { changes.append("Went back to the file for unsaved changes: \(dropped.summary)") }
        info(out, changes.isEmpty ? "Reloaded \(path): nothing changed." : "Reloaded \(path):")
        for change in changes { info(out, "  " + change) }
    }

    /// Switches to `new` and applies it to what is running. Returns what changed, for the user.
    /// /set and /server use it too, with `reloading` false: secrets and relays that did not change
    /// are then left alone, and so are `[[windows]]` the user closed. An added server doesn't connect.
    ///
    /// - Aliases, `[ui]`, `[notify]`, `[logging]`, `[ctcp]`, `[scripts]` and `quit_message` apply at once.
    /// - New servers are added (and connect if `autoconnect` is set). A changed server keeps
    ///   its connection; the new settings are used when it reconnects. Channels added to a
    ///   server's `channels` are joined now if it is connected.
    /// - Servers taken out of the file stay until `/server remove`; new `[[windows]]` are created
    ///   and windows that already exist are left as they are.
    @discardableResult
    func apply(_ new: Config, reloading: Bool = true) -> [String] {
        let old = config
        let oldNotify = notifyNicks
        config = new
        var changes: [String] = []

        if new.aliases != old.aliases {
            changes.append("Aliases updated (/alias lists them)")
        }

        if new.ui != old.ui {
            if new.ui.timestampFormat != old.ui.timestampFormat { refreshTimestamps() }
            if new.ui.scrollbackLines != old.ui.scrollbackLines { resizeScrollback(to: new.ui.scrollbackLines) }
            changes.append("Display settings updated")
        }

        var oldWriting = old.logging, newWriting = new.logging
        oldWriting.backfillLines = 0
        newWriting.backfillLines = 0
        if newWriting != oldWriting {
            logger?.closeAll()
            logger = new.logging.enabled
                ? LogWriter(directory: Config.expandPath(new.logging.directory), stripFormatting: new.logging.stripFormatting)
                : nil
            changes.append(new.logging.enabled ? "Logging to \(new.logging.directory)" : "Logging is off")
        } else if new.logging.backfillLines != old.logging.backfillLines {
            changes.append("Windows opened from now on show the last \(new.logging.backfillLines) logged lines")
        }

        // Every time, even with the tables unchanged: token commands and files are read again,
        // and relays that failed to start are tried again.
        if reloading { changes += reloadRelays() }

        let newNotify = notifyNicks
        let before = Set(oldNotify.map { $0.lowercased() })
        let after = Set(newNotify.map { $0.lowercased() })
        startWatching(newNotify.filter { !before.contains($0.lowercased()) })
        for nick in oldNotify where !after.contains(nick.lowercased()) { stopWatching(nick) }
        if before != after {
            changes.append(newNotify.isEmpty ? "The notify list is empty" : "Notify list: \(newNotify.joined(separator: ", "))")
        } else if new.notify != old.notify {
            changes.append("Notify settings updated")
        }

        if new.ctcp != old.ctcp {
            changes.append(new.ctcp.version ? "CTCP VERSION is answered" : "CTCP VERSION is not answered")
        }

        if new.quitMessage != old.quitMessage {
            changes.append("Quit message: \(new.quitMessage)")
        }

        if new.scripts != old.scripts { changes += applyScripts(new.scripts, replacing: old.scripts) }

        for serverConfig in new.servers {
            let key = serverConfig.name.lowercased()
            if let name = serverOrder.first(where: { $0.lowercased() == key }), let server = servers[name] {
                changes += update(server, to: serverConfig, previousConfig: old, reloading: reloading)
            } else {
                let server = addServer(serverConfig)
                guard reloading else { continue }
                if serverConfig.autoconnect {
                    connect(server)
                    changes.append("Added server \(server.name), connecting")
                } else {
                    changes.append("Added server \(server.name); /connect \(server.name) to use it")
                }
            }
        }
        let kept = Set(new.servers.map { $0.name.lowercased() })
        for removed in old.servers where reloading && !kept.contains(removed.name.lowercased()) {
            guard let server = servers[removed.name] else { continue }
            if server.connection != nil, server.status != .disconnected {
                changes.append("\(server.name) is not in the config file; it stays connected until /disconnect \(server.name)")
            } else {
                changes.append("\(server.name) is not in the config file; /server remove \(server.name) closes its windows")
            }
        }

        for windowConfig in new.windows
        where reloading && !windows.contains(where: { $0.name?.lowercased() == windowConfig.name.lowercased() }) {
            let window = Window(id: nextWindowID, name: windowConfig.name, buffers: [],
                                patterns: windowConfig.buffers.compactMap(BufferPattern.init(parsing:)), isStatus: false,
                                capacity: new.ui.scrollbackLines)
            nextWindowID += 1
            windows.append(window)
            backfill(window)
            closeAutoWindowsClaimed(by: window)
            changes.append("Added window \(windowNumber(window)): \(windowConfig.name)")
        }

        requestRender()
        return changes
    }

    /// Moves a server to its new config. Its connection is kept: settings that need a new
    /// connection are handed to it for the next (re)connect.
    private func update(_ server: ServerState, to newConfig: ServerConfig, previousConfig: Config, reloading: Bool) -> [String] {
        var updated = newConfig
        updated.name = server.name
        let previous = server.config
        let oldIdentity = previousConfig.resolvedIdentity(for: previous)
        let newIdentity = config.resolvedIdentity(for: updated)
        let identityChanged = oldIdentity.nick != newIdentity.nick || oldIdentity.alternateNicks != newIdentity.alternateNicks
            || oldIdentity.user != newIdentity.user || oldIdentity.realname != newIdentity.realname
        // After a failed login the file may be right and the password behind it fixed since.
        let retryLogin = reloading && server.loginFailed && server.connection != nil
        guard updated != previous || identityChanged || retryLogin else { return [] }
        server.config = updated
        var changes: [String] = []

        let listed = Set(previous.autojoin.map { server.fold($0.name) })
        let added = updated.autojoin.filter { !listed.contains(server.fold($0.name)) }
        // A channel taken out of the file is not tried again, unless you are on it.
        let kept = Set(updated.autojoin.map { server.fold($0.name) })
        for channel in previous.autojoin
        where !kept.contains(server.fold(channel.name)) && server.channel(channel.name)?.joined != true {
            server.forgetChannel(channel.name)
        }
        // A key that changed in the file is for the next JOIN. One the file left alone stays as it
        // is, since MODE +k may have changed it since.
        for channel in updated.autojoin {
            let before = previous.autojoin.first { server.fold($0.name) == server.fold(channel.name) }
            if let before, before.key != channel.key { server.setChannelKey(channel.name, channel.key) }
        }
        let addedNames = added.map(\.name).joined(separator: ", ")
        if !added.isEmpty {
            if server.status == .connected {
                let toJoin = added.filter { server.channel($0.name)?.joined != true }
                for message in Self.joinMessages(toJoin) { send(server, message) }
                changes.append("\(server.name): joining \(addedNames)")
            } else {
                let pending = Set(server.rejoin.map { server.fold($0.name) })
                server.rejoin += added.filter { !pending.contains(server.fold($0.name)) }
                changes.append("\(server.name): \(addedNames) will be joined when it connects")
            }
        }

        if identityChanged || retryLogin || Self.connectionSettingsDiffer(previous, updated), let connection = server.connection {
            do {
                connection.update(settings: try connectionSettings(for: server))
                switch server.status {
                case .connected, .registering, .connecting:
                    changes.append("\(server.name): new connection settings apply when it reconnects (/reconnect \(server.name))")
                case .waitingToReconnect:
                    changes.append("\(server.name): the next reconnect uses the new settings")
                case .disconnected:
                    changes.append("\(server.name): new settings apply when it connects")
                }
            } catch {
                changes.append("\(server.name): the new settings can't be used yet: \(error)")
            }
        } else if changes.isEmpty, reloading {
            changes.append("\(server.name): settings updated")
        }
        return changes
    }

    /// True when two server configs differ in something used to open a connection.
    nonisolated static func connectionSettingsDiffer(_ a: ServerConfig, _ b: ServerConfig) -> Bool {
        func connectionPart(_ config: ServerConfig) -> ServerConfig {
            var part = config
            part.channels = []
            part.perform = []
            part.log = true
            part.quitMessage = nil
            part.autoconnect = true
            return part
        }
        return connectionPart(a) != connectionPart(b)
    }

    /// Redoes every line's timestamp after the timestamp format changed.
    func refreshTimestamps() {
        for line in buffers.values.flatMap(\.lines.elements) + windows.flatMap(\.lines.elements) {
            line.timestamp = timestamp(line.time)
            line.cachedWidth = -1
        }
    }

    /// Gives every buffer and window the new scrollback size, keeping the newest lines.
    func resizeScrollback(to lines: Int) {
        for buffer in buffers.values {
            if let dropped = buffer.lines.resize(to: lines).last {
                buffer.droppedThroughSeq = max(buffer.droppedThroughSeq, dropped.seq)
            }
        }
        for window in windows { window.lines.resize(to: lines) }
    }
}
