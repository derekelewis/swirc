import Foundation
import IRCProtocol
import TerminalUI

/// Where a pane was drawn in the last frame.
struct PaneLayout {
    var windowID: Int
    /// First body row.
    var top: Int
    /// Body rows plus the status bar row.
    var height: Int
}

extension Client {
    /// Draws the whole screen. Returns where the cursor goes.
    public func draw(into grid: inout Grid) -> (row: Int, column: Int)? {
        grid.clear()
        let width = grid.width
        let height = grid.height
        guard width >= 20, height >= 4 else {
            grid.write("swirc: window too small", row: 0, column: 0, style: .plain)
            paneLayouts = []
            return nil
        }

        drawTopBar(into: &grid, width: width)

        // Panes share the rows between the top bar and the input line; each ends in a status bar.
        let available = height - 2
        let paneCount = max(1, min(panes.count, available / 2))
        if panes.count > paneCount { panes.removeLast(panes.count - paneCount) }
        focusedPane = min(focusedPane, panes.count - 1)
        // What is on screen now counts as read, and the activity list follows.
        noteVisibleWindows()
        markVisibleBuffersRead()
        var layouts: [PaneLayout] = []
        var top = 1
        for (index, pane) in panes.enumerated() {
            let rows = index == panes.count - 1 ? (height - 1 - top) : available / panes.count
            let window = self.window(id: pane.windowID) ?? statusWindow
            let bodyHeight = max(1, rows - 1)
            drawPane(window, into: &grid, top: top, height: bodyHeight, width: width)
            drawStatusBar(window, into: &grid, row: top + bodyHeight, width: width, focused: index == focusedPane)
            layouts.append(PaneLayout(windowID: window.id, top: top, height: rows))
            top += rows
        }
        paneLayouts = layouts

        return drawInput(into: &grid, row: height - 1, width: width)
    }

    // MARK: Top bar

    func drawTopBar(into grid: inout Grid, width: Int) {
        grid.fill(row: 0, style: Theme.bar)
        let window = focusedWindow
        var text = ""
        var styled: [StyledChar]?
        switch window.activeTarget {
        case .channel(let serverName, _)?:
            if let server = servers[serverName], let name = window.activeTarget.flatMap({ buffers[$0]?.name }),
               let channel = server.channel(name) {
                if let topic = channel.topic, !topic.isEmpty {
                    styled = Theme.styled(topic, base: Theme.bar)
                } else {
                    text = channel.joined ? "\(name): no topic" : "\(name): not joined"
                }
            }
        case .query(let serverName, _)?:
            if let server = servers[serverName], let nick = window.activeTarget.flatMap({ buffers[$0]?.name }) {
                let mask = server.channels.values.lazy.compactMap { $0.members[server.fold(nick)] }.first
                if let mask, let user = mask.user, let host = mask.host {
                    text = "Private conversation with \(nick) (\(user)@\(host))"
                } else {
                    text = "Private conversation with \(nick)"
                }
                if server.notifyOnline[server.fold(nick)] != nil { text += " · online" }
            }
        case .channelList(let serverName)?:
            if let server = servers[serverName] {
                let list = server.channelList
                let shown = list.visibleEntries().count
                var parts = ["Channels on \(server.networkName): \(shown) of \(list.entries.count)"]
                if list.receiving { parts[0] += " (loading)" }
                parts.append("sort: \(list.sort.rawValue) (Alt-S)")
                if !list.filter.isEmpty { parts.append("filter: \(list.filter)") }
                if list.minUsers > 0 { parts.append("min \(list.minUsers) users") }
                if let max = list.maxUsers { parts.append("max \(max) users") }
                parts.append("Enter joins, typing filters")
                text = parts.joined(separator: " · ")
            }
        default:
            if window.isStatus {
                let states = serverOrder.compactMap { name -> String? in
                    guard let s = servers[name] else { return nil }
                    return "\(name): \(shortStatus(s))"
                }
                text = "swirc \(swircVersion)" + (states.isEmpty ? "" : " · " + states.joined(separator: " · "))
            } else if window.isMerged {
                let names = windowTargets(window).map { label(for: $0) }
                text = (window.name ?? "window") + (names.isEmpty ? " (nothing here yet)" : ": " + names.joined(separator: " "))
            } else {
                text = window.name ?? ""
            }
        }
        let content = styled ?? Theme.styled(text, base: Theme.bar)
        var column = 1
        for c in content {
            if c.character == "\n" { continue }
            column = grid.put(c.character, row: 0, column: column, style: c.style, limit: width - 1)
            if column >= width - 1 { break }
        }
    }

    func shortStatus(_ server: ServerState) -> String {
        switch server.status {
        case .connected: return server.nick
        case .connecting: return "connecting"
        case .registering: return "registering"
        case .disconnected: return "offline"
        case .waitingToReconnect(let at): return "retry in \(max(0, Int(at.timeIntervalSince(environment.now()).rounded(.up))))s"
        }
    }

    // MARK: Panes

    func drawPane(_ window: Window, into grid: inout Grid, top: Int, height: Int, width: Int) {
        window.viewHeight = height
        window.nicklistColumn = nil
        if case .channelList(let serverName)? = window.activeTarget, let server = servers[serverName] {
            drawChannelList(server.channelList, into: &grid, top: top, height: height, width: width)
            return
        }

        var textWidth = width
        var nicklist: (server: ServerState, channel: ChannelState)?
        if case .channel(let serverName, _)? = window.activeTarget, window.nicklistVisible ?? config.ui.nicklist,
           width >= 40, let server = servers[serverName],
           let name = window.activeTarget.flatMap({ buffers[$0]?.name }), let channel = server.channel(name), channel.joined {
            let listWidth = min(max(8, config.ui.nicklistWidth), width / 3)
            textWidth = width - listWidth - 1
            nicklist = (server, channel)
        }
        window.layoutWidth = textWidth

        drawScrollback(window, into: &grid, top: top, height: height, width: textWidth)

        if let (server, channel) = nicklist {
            let x = textWidth
            for row in top..<(top + height) {
                grid.put("│", row: row, column: x, style: Theme.separator)
            }
            if window.nicklistChannel != window.activeTarget {
                window.nicklistChannel = window.activeTarget
                window.nicklistOffset = 0
            }
            window.nicklistColumn = x + 1
            drawNicklist(channel, server: server, window: window, into: &grid, top: top, height: height,
                         left: x + 1, width: width - x - 1)
        }
    }

    func drawScrollback(_ window: Window, into grid: inout Grid, top: Int, height: Int, width: Int) {
        let lines = window.lines
        var collected: [[StyledChar]] = [] // newest first
        let wanted = window.scrollOffset + height
        var index = lines.count - 1
        while index >= 0, collected.count < wanted {
            let line = lines[index]
            let labeled = isLabeled(line, in: window)
            let rows = LineLayout.rows(for: line, width: width, labeled: labeled, casemapping: casemapping(for: line.source))
            collected.append(contentsOf: rows.reversed())
            index -= 1
            if let day = dayChange(before: line, after: index >= 0 ? lines[index] : nil) {
                var row: [StyledChar] = []
                row.append("— \(day) —", Theme.dim)
                collected.append(row)
            }
        }
        // Clamp the scroll position to the history we have.
        if collected.count < wanted {
            window.scrollOffset = max(0, collected.count - height)
            if window.scrollOffset == 0 { window.unseenWhileScrolled = 0 }
        }
        let end = window.scrollOffset
        let visible = collected.count > end ? Array(collected[end..<min(collected.count, end + height)]) : []
        // Newest at the bottom; a short history sits at the bottom of the pane.
        var row = top + height - 1
        for cells in visible {
            var column = 0
            for c in cells {
                column = grid.put(c.character, row: row, column: column, style: c.style, limit: width)
                if column >= width { break }
            }
            row -= 1
        }
    }

    /// The day to show in a row of its own above `line`, or nil: when it is another day than that
    /// of the line before it, and above the oldest line unless that one is from today. Hidden
    /// timestamps hide the day too.
    func dayChange(before line: Line, after previous: Line?) -> String? {
        guard !line.timestamp.isEmpty, line.day != "?" else { return nil }
        let before = previous?.day ?? Self.formatTime(environment.now(), format: "%a %d %b %Y")
        return line.day == before ? nil : line.day
    }

    /// Whether `line` shows where it came from when drawn in `window`.
    func isLabeled(_ line: Line, in window: Window) -> Bool {
        if let fixed = line.labelOverride { return fixed }
        if window.isStatus {
            return line.source.acceptsMessages || (line.source != .status && servers.count > 1)
        }
        return window.isMerged
    }

    /// The nick list beside a channel, scrolled by `window.nicklistOffset`. When names are
    /// hidden above or below, the first or last row says how many.
    func drawNicklist(_ channel: ChannelState, server: ServerState, window: Window, into grid: inout Grid,
                      top: Int, height: Int, left: Int, width: Int) {
        let members = channel.sortedMembers(isupport: server.isupport)
        let ops = members.filter { m in m.prefixes.contains { "~&@".contains($0) } }.count
        grid.write(CharWidth.truncate("\(members.count) users, \(ops) ops", to: width), row: top, column: left, style: Theme.dim)
        let rows = height - 1
        window.nicklistRows = max(0, rows)
        guard rows > 0 else { return }

        // Scrolled to the end, the names fill every row below the "above" line.
        let offset = members.count > rows ? min(max(0, window.nicklistOffset), members.count - max(1, rows - 1)) : 0
        window.nicklistOffset = offset
        var firstRow = top + 1
        var slots = rows
        if offset > 0 {
            grid.write("\u{2191} \(offset) more", row: firstRow, column: left, style: Theme.dim, limit: left + width)
            firstRow += 1
            slots -= 1
        }
        let remaining = members.count - offset
        if remaining > slots, slots > 0 { slots -= 1 }
        let shown = max(0, min(slots, remaining))
        for i in 0..<shown {
            let member = members[offset + i]
            let row = firstRow + i
            var column = left
            if let symbol = member.prefixes.first {
                column = grid.put(symbol, row: row, column: column, style: Theme.prefixStyle(symbol), limit: left + width)
            } else {
                column = grid.put(" ", row: row, column: column, style: .plain, limit: left + width)
            }
            let style = member.away ? Theme.awayNick : Theme.nickStyle(member.nick, casemapping: server.casemapping)
            grid.write(member.nick, row: row, column: column, style: style, limit: left + width)
        }
        if remaining > shown, rows > 1 {
            grid.write("\u{2193} \(remaining - shown) more", row: top + rows, column: left, style: Theme.dim, limit: left + width)
        }
    }

    func drawChannelList(_ list: ChannelListState, into grid: inout Grid, top: Int, height: Int, width: Int) {
        let view = list.visibleEntries()
        let usersWidth = 6
        let nameWidth = min(max(12, view.prefix(500).map { CharWidth.of(list.entries[$0].name) }.max() ?? 12), max(12, width / 3))
        grid.fill(row: top, style: Theme.listHeader)
        var column = grid.write(CharWidth.fit("Users", to: usersWidth).reversedPadding(), row: top, column: 0, style: Theme.listHeader)
        column = grid.write("  " + CharWidth.fit("Channel", to: nameWidth) + "  ", row: top, column: column, style: Theme.listHeader)
        grid.write("Topic", row: top, column: column, style: Theme.listHeader)

        let rows = height - 1
        guard rows > 0 else { return }
        if view.isEmpty {
            let message = list.receiving ? "Loading the channel list…"
                : (list.entries.isEmpty ? "No channels yet. Run /list to fetch them." : "No channels match the filter.")
            grid.write(message, row: top + 1, column: 1, style: Theme.dim)
            return
        }
        list.selected = min(max(0, list.selected), view.count - 1)
        if list.selected < list.scroll { list.scroll = list.selected }
        if list.selected >= list.scroll + rows { list.scroll = list.selected - rows + 1 }
        list.scroll = min(max(0, list.scroll), max(0, view.count - rows))

        for i in 0..<rows {
            let position = list.scroll + i
            guard position < view.count else { break }
            let entry = list.entries[view[position]]
            let row = top + 1 + i
            let selected = position == list.selected
            let base: Style = selected ? Theme.listSelected : .plain
            if selected { grid.fill(row: row, style: base) }
            let users = String(entry.users)
            var col = grid.write(String(repeating: " ", count: max(0, usersWidth - users.count)) + users, row: row, column: 0,
                                 style: base)
            col = grid.write("  ", row: row, column: col, style: base)
            let nameStyle = selected ? base.adding(.bold) : Style(attributes: [.bold])
            grid.write(CharWidth.truncate(entry.name, to: nameWidth), row: row, column: col, style: nameStyle)
            col += nameWidth + 2
            for c in Theme.styled(entry.topic, base: base) {
                if c.character == "\n" { continue }
                col = grid.put(c.character, row: row, column: col, style: c.style, limit: width)
                if col >= width { break }
            }
        }
    }

    // MARK: Status bar

    func drawStatusBar(_ window: Window, into grid: inout Grid, row: Int, width: Int, focused: Bool) {
        let base = focused ? Theme.bar : Theme.barDim
        let bracket = focused ? Theme.barBracket : Theme.barDim
        grid.fill(row: row, style: base)
        var column = 0
        func item(_ text: String, _ style: Style? = nil) {
            column = grid.write("[", row: row, column: column, style: bracket)
            column = grid.write(text, row: row, column: column, style: style ?? base)
            column = grid.write("] ", row: row, column: column, style: bracket)
        }

        item(Self.formatTime(environment.now(), format: "%H:%M"))
        let server = window.activeTarget?.server.flatMap { servers[$0] } ?? window.server.flatMap { servers[$0] }
            ?? (window.isStatus ? currentServerForStatus : nil)
        if let server {
            var me = server.nick
            if !server.userModes.isEmpty { me += "(+\(server.userModes))" }
            if server.away { me += " (away)" }
            if server.status != .connected { me += " · \(shortStatus(server))" }
            item(me)
        }

        var name = "\(windowNumber(window)):"
        if let target = window.activeTarget {
            switch target {
            case .channel(let s, _):
                let channelName = buffers[target]?.name ?? ""
                if let channel = servers[s]?.channel(channelName) {
                    if let me = servers[s].flatMap({ srv in channel.members[srv.fold(srv.nick)] }), let symbol = me.prefixes.first {
                        name += String(symbol)
                    }
                    name += label(for: target)
                    if !channel.modes.isEmpty { name += "(+\(channel.modes))" }
                } else {
                    name += label(for: target)
                }
            default:
                name += label(for: target)
            }
            if window.isMerged, let windowName = window.name { name += " in \(windowName)" }
        } else {
            name += window.name ?? windowTitle(window)
            if window.isStatus, let s = window.server { name += " (\(s))" }
        }
        item(name)

        if focused {
            let active = windows.enumerated().filter { $0.element.activity > .none && $0.element !== window }
            if !active.isEmpty {
                column = grid.write("[Act: ", row: row, column: column, style: bracket)
                for (i, entry) in active.enumerated() {
                    let style: Style
                    switch entry.element.activity {
                    case .highlight: style = Theme.activityHighlight
                    case .messages: style = Theme.activityMessages
                    default: style = Theme.activityEvents
                    }
                    if i > 0 { column = grid.write(",", row: row, column: column, style: base) }
                    column = grid.write(String(entry.offset + 1), row: row, column: column, style: style)
                }
                column = grid.write("] ", row: row, column: column, style: bracket)
            }
        }
        if let server, let lag = server.lag, lag > .seconds(2) {
            // Tenths of a second, rounded, in integer math (String(format:) counts as unsafe on macOS).
            let parts = lag.components
            let tenths = parts.seconds * 10 + (parts.attoseconds + 50_000_000_000_000_000) / 100_000_000_000_000_000
            item("Lag: \(tenths / 10).\(tenths % 10)s")
        }
        let frontEnds = relayClientCount
        if frontEnds > 0 { item("Relay: \(frontEnds)") }
        if window.scrollOffset > 0 {
            item(window.unseenWhileScrolled > 0 ? "more: \(window.unseenWhileScrolled)" : "scrolled")
        }
        if window.isMerged && windowTargets(window).count > 1 && focused {
            let hint = "Ctrl-X: next target"
            if column + hint.count + 1 < width {
                grid.write(hint, row: row, column: width - hint.count - 1, style: base)
            }
        }
    }

    /// The server the status window is pointing at.
    var currentServerForStatus: ServerState? {
        statusWindow.server.flatMap { servers[$0] } ?? serverOrder.first.flatMap { servers[$0] }
    }

    // MARK: Input line

    func drawInput(into grid: inout Grid, row: Int, width: Int) -> (row: Int, column: Int)? {
        if let paste = pendingPaste {
            let count = paste.lines.count
            let messages = paste.messageCount > count ? " (\(paste.messageCount) messages)" : ""
            let question = "Paste \(count) lines\(messages) to \(label(for: paste.target))?"
            // The keys, as many as fit: the first two matter most.
            var text = question
            for hint in [" Ctrl-K sends,", " Ctrl-C cancels,", " Ctrl-P shows them,", " Ctrl-E edits"] {
                guard CharWidth.of(text + hint) < width else { break }
                text += hint
            }
            if text.hasSuffix(",") { text.removeLast() }
            let column = grid.write(text, row: row, column: 0, style: Theme.errorMarker)
            return (row, min(column, width - 1))
        }
        var prompt = "[status] "
        if let target = currentTarget {
            prompt = "[\(label(for: target))] "
        } else if focusedWindow.isStatus, let server = focusedWindow.server {
            prompt = "[\(server)] "
        } else if let name = focusedWindow.name {
            prompt = "[\(name)] "
        }
        if CharWidth.of(prompt) > width / 3 { prompt = CharWidth.truncate(prompt, to: width / 3 - 2) + "] " }
        let start = grid.write(prompt, row: row, column: 0, style: Theme.prompt)
        let (visible, cursorColumn) = editor.layout(width: width - start)
        var column = start
        for ch in visible {
            column = grid.put(ch, row: row, column: column, style: .plain)
        }
        return (row, min(width - 1, start + cursorColumn))
    }
}

private extension String {
    /// Right-aligns a left-padded field (`"Users "` -> `" Users"`).
    func reversedPadding() -> String {
        let trimmed = self.trimmingCharacters(in: .whitespaces)
        return String(repeating: " ", count: count - trimmed.count) + trimmed
    }
}
