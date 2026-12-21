import Foundation
import IRCProtocol
import RelayProtocol

extension Client {
    /// The global notify list: config nicks plus `/notify add`, minus `/notify del`.
    var notifyNicks: [String] {
        let removed = Set(state.notifyRemoved.map { $0.lowercased() })
        var seen: Set<String> = []
        return (config.notify.nicks + state.notifyAdded).filter { nick in
            let key = nick.lowercased()
            return !removed.contains(key) && seen.insert(key).inserted
        }
    }

    /// Starts watching the notify list on a newly registered server (MONITOR, or ISON polling).
    func startNotify(_ server: ServerState) {
        server.notifyOnline.removeAll()
        server.notifyInitialSyncUntil = environment.now().addingTimeInterval(15)
        let nicks = notifyNicks
        // The first answer for each nick is who was already online: shown, but not a desktop alert.
        server.notifyAwaitingInitial = Set(nicks.map { server.fold($0) })
        guard !nicks.isEmpty else { return }
        if server.isupport.monitorLimit != nil {
            send(server, IRCMessage("MONITOR", "C"))
            for message in monitorMessages("+", nicks, limit: server.isupport.monitorLimit ?? 0) { send(server, message) }
        } else {
            startISONPolling(server)
        }
    }

    func monitorMessages(_ op: String, _ nicks: [String], limit: Int) -> [IRCMessage] {
        let allowed = limit > 0 ? Array(nicks.prefix(limit)) : nicks
        var messages: [IRCMessage] = []
        var chunk: [String] = []
        var length = 0
        for nick in allowed {
            if length + nick.utf8.count + 1 > 400, !chunk.isEmpty {
                messages.append(IRCMessage("MONITOR", op, chunk.joined(separator: ",")))
                chunk = []
                length = 0
            }
            chunk.append(nick)
            length += nick.utf8.count + 1
        }
        if !chunk.isEmpty { messages.append(IRCMessage("MONITOR", op, chunk.joined(separator: ","))) }
        return messages
    }

    func startISONPolling(_ server: ServerState) {
        server.isonTask?.cancel()
        server.isonTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.sendISON(server)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Asks about every watched nick: `handleISON` takes a nick missing from the answer as offline.
    func sendISON(_ server: ServerState) {
        let nicks = notifyNicks
        guard !nicks.isEmpty, server.status == .connected else { return }
        send(server, IRCMessage("ISON", nicks.prefix(40).joined(separator: " ")))
    }

    func handleISON(_ reply: String, server: ServerState) {
        let online = Set(reply.split(separator: " ").map { server.fold(String($0)) })
        for nick in notifyNicks.prefix(40) {
            setNotify(server: server, nick: nick, online: online.contains(server.fold(nick)), detail: nil)
        }
    }

    /// Records a watched nick going online or offline on one server and tells the user.
    func setNotify(server: ServerState, nick: String, online: Bool, detail: String?) {
        let key = server.fold(nick)
        guard notifyNicks.contains(where: { server.fold($0) == key }) else { return }
        let firstAnswer = server.notifyAwaitingInitial.remove(key) != nil
            && (server.notifyInitialSyncUntil.map { environment.now() < $0 } ?? false)
        if online {
            guard server.notifyOnline[key] == nil else { return }
            server.notifyOnline[key] = detail ?? nick
            let where_ = server.networkName == server.name ? server.name : "\(server.name) (\(server.networkName))"
            addLine(.status, kind: .notify,
                    text: "\u{02}\(nick)\u{02}\(detail.map { " [\($0)]" } ?? "") is online on \(where_)",
                    activity: .highlight)
            if !firstAnswer {
                let title = "\(nick) is online", body = "on \(server.name)"
                desktopNotify(title: title, body: body)
                notifyFrontEnds(Relay.Notification(reason: .notify, server: server.name, nick: nick, title: title,
                                                   body: body, present: userIsPresent))
            }
        } else {
            guard server.notifyOnline.removeValue(forKey: key) != nil else { return }
            addLine(.status, kind: .notify, text: "\u{02}\(nick)\u{02} has gone offline from \(server.name)", activity: .events)
        }
    }

    /// Adds nicks to the notify list everywhere.
    func notifyAdd(_ nick: String) {
        let key = nick.lowercased()
        state.notifyRemoved.removeAll { $0.lowercased() == key }
        if !config.notify.nicks.contains(where: { $0.lowercased() == key }), !state.notifyAdded.contains(where: { $0.lowercased() == key }) {
            state.notifyAdded.append(nick)
        }
        saveState()
        startWatching([nick])
    }

    /// Starts watching nicks that were just added to the notify list on every connected server.
    func startWatching(_ nicks: [String]) {
        guard !nicks.isEmpty else { return }
        for server in servers.values where server.status == .connected {
            for nick in nicks { server.notifyAwaitingInitial.insert(server.fold(nick)) }
            server.notifyInitialSyncUntil = environment.now().addingTimeInterval(15)
            if server.isupport.monitorLimit != nil {
                for nick in nicks { send(server, IRCMessage("MONITOR", "+", nick)) }
            } else if server.isonTask == nil {
                startISONPolling(server)
            } else {
                sendISON(server)
            }
        }
    }

    func notifyRemove(_ nick: String) {
        let key = nick.lowercased()
        state.notifyAdded.removeAll { $0.lowercased() == key }
        if config.notify.nicks.contains(where: { $0.lowercased() == key }), !state.notifyRemoved.contains(where: { $0.lowercased() == key }) {
            state.notifyRemoved.append(nick)
        }
        saveState()
        stopWatching(nick)
    }

    /// Stops watching a nick that was just taken off the notify list.
    func stopWatching(_ nick: String) {
        for server in servers.values where server.status == .connected {
            server.notifyOnline.removeValue(forKey: server.fold(nick))
            if server.isupport.monitorLimit != nil { send(server, IRCMessage("MONITOR", "-", nick)) }
        }
    }

    func saveState() {
        if let path = environment.statePath { state.save(path: path) }
    }

    // MARK: Attention

    /// Raises a desktop notification for a buffer unless the user is already looking at it,
    /// in the terminal or in a relay front-end, and tells front-ends. `line` is the line that
    /// caused it.
    ///
    /// Front-ends hear of it even while the terminal shows the buffer: a terminal in tmux or
    /// screen often sends no focus events, so it looks focused all the time, and the buffer
    /// shown there is often the one the user was in when they left. The event carries presence
    /// with the terminal's idle time, and a push agent decides from that.
    func attention(for id: BufferID, title: String, body: String, reason: Relay.Notification.Reason = .highlight,
                   line: Int? = nil) {
        if isReadingInFrontEnd(id) { return }
        let visible = windows(containing: id).contains { isVisible($0) }
        if !(terminalFocused && visible) { desktopNotify(title: title, body: body) }
        if let buffer = buffers[id] {
            notifyFrontEnds(Relay.Notification(reason: reason, line: line, bid: buffer.bid, key: id.description,
                                               title: title, body: body, present: userIsPresent))
        }
    }

    /// Sends a notification event to front-ends, which may push it to a phone. Limited like
    /// desktop notifications, on its own count, since the terminal's setting may be off.
    func notifyFrontEnds(_ notification: Relay.Notification) {
        guard eventHub != nil else { return }
        let limit = config.notify.desktopPerMinute
        if limit > 0 {
            guard Self.withinRate(&recentRelayNotifications, limit: limit, now: environment.now(), record: false) else { return }
        }
        var notification = notification
        notification.presence = relayPresence()
        notification.title = Self.notificationText(notification.title, limit: 80)
        notification.body = Self.notificationText(notification.body, limit: 200)
        emit(.notification(notification))
    }

    func desktopNotify(title: String, body: String) {
        guard config.notify.desktop != .none else { return }
        // A flood of highlights or private messages must not become a flood of notifications.
        let limit = config.notify.desktopPerMinute
        if limit > 0 {
            let now = environment.now()
            guard Self.withinRate(&recentNotifications, limit: limit, now: now, record: false) else { return }
        }
        let cleanTitle = Self.notificationText(title, limit: 80)
        let cleanBody = Self.notificationText(body, limit: 200)
        switch config.notify.desktop {
        case .osc777:
            environment.writeToTerminal("\u{1B}]777;notify;\(cleanTitle.replacingOccurrences(of: ";", with: ","));\(cleanBody)\u{1B}\\")
        case .osc9:
            environment.writeToTerminal("\u{1B}]9;\(cleanTitle): \(cleanBody)\u{1B}\\")
        case .bell:
            environment.writeToTerminal("\u{07}")
        case .none:
            break
        }
    }

    /// A sliding one-minute rate limit. `times` keeps the latest `limit` events. Returns whether
    /// one more is allowed now. An allowed event is recorded; a refused one is recorded too when
    /// `record` is true, so a steady stream stays limited until it pauses for a minute.
    nonisolated static func withinRate(_ times: inout [Date], limit: Int, now: Date, record: Bool = true) -> Bool {
        times.removeAll { now.timeIntervalSince($0) >= 60 || now < $0 }
        let allowed = times.count < limit
        if allowed || record {
            times.append(now)
            if times.count > limit { times.removeFirst(times.count - limit) }
        }
        return allowed
    }

    /// Strips formatting and control characters so text cannot break out of the OSC sequence.
    nonisolated static func notificationText(_ text: String, limit: Int) -> String {
        let plain = IRCFormatting.strip(text)
        let safe = plain.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F && !(v >= 0x80 && v < 0xA0)
        }
        let result = String(String.UnicodeScalarView(safe))
        return result.count > limit ? String(result.prefix(limit - 1)) + "…" : result
    }
}
