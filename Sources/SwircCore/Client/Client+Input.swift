import Foundation
import IRCProtocol
import TerminalUI

/// Tab completion in progress: pressing Tab again cycles through the candidates.
struct CompletionState {
    var candidates: [String]
    var index: Int
    /// Characters of the editor currently holding the completed word (and its suffix).
    var range: Range<Int>
    var suffix: String
    /// The editor text right after the last completion; any other edit ends the cycle.
    var textAfter: String
}

extension Client {
    /// Handles one decoded terminal input event.
    public func handleInput(_ event: InputEvent) {
        switch event {
        case .key(let press):
            handleKey(press)
        case .paste(let text):
            handlePaste(text)
        case .mouseWheel(let up, let row, let column):
            let window = paneWindow(atRow: row) ?? focusedWindow
            if let start = window.nicklistColumn, column >= start {
                scrollNicklist(window, by: up ? -3 : 3)
            } else if case .channelList? = window.activeTarget, window === focusedWindow {
                moveListSelection(up ? -3 : 3)
            } else {
                scroll(window, by: up ? 3 : -3)
            }
        case .focus(let focused):
            terminalFocused = focused
            if focused { focusedWindow.activity = .none }
        }
        environment.requestRender()
    }

    func handleKey(_ press: KeyPress) {
        if pendingPaste != nil {
            handlePasteConfirmation(press)
            return
        }
        if press.key != .tab && press.key != .backTab { completion = nil }
        if handleGlobalKey(press) { return }
        if case .channelList? = currentTarget, handleListKey(press) { return }

        switch editor.handle(press) {
        case .submit(let line):
            if focusedWindow.scrollOffset > 0, !line.isEmpty { scrollToBottom(focusedWindow) }
            submit(line)
        case .edited:
            if case .channelList(let serverName)? = currentTarget, let server = servers[serverName] {
                // Typing in the list window filters it live.
                server.channelList.filter = editor.text
                server.channelList.selected = 0
                server.channelList.scroll = 0
                server.channelList.markDirty()
            }
        case .unhandled:
            break
        }
    }

    /// Window switching, scrolling and other keys that work everywhere. Returns true if handled.
    func handleGlobalKey(_ press: KeyPress) -> Bool {
        let m = press.modifiers
        switch press.key {
        case .character(let c) where m == .alt:
            if let digit = c.wholeNumberValue, c.isASCII {
                focusWindow(number: digit == 0 ? 10 : digit)
                return true
            }
            if let index = Array("qwertyuio").firstIndex(of: c) {
                focusWindow(number: 11 + index)
                return true
            }
            switch c {
            case "a": focusNextActiveWindow(); return true
            case "n": toggleNicklist(); return true
            default: return false
            }
        case .character(let c) where m == .control:
            switch c {
            case "n": cycleWindow(1); return true
            case "p": cycleWindow(-1); return true
            case "x": cycleTarget(); return true
            case "l": environment.invalidateScreen(); return true
            case "z": environment.suspend(); return true
            case "g": scrollToBottom(focusedWindow); return true
            default: return false
            }
        case .left where m == .alt:
            cycleWindow(-1)
            return true
        case .right where m == .alt:
            cycleWindow(1)
            return true
        case .pageUp, .pageDown:
            if case .channelList? = currentTarget, m.isEmpty { return false }
            let up = press.key == .pageUp
            if m == .shift, focusedWindow.nicklistColumn != nil {
                // Shift pages the nick list when there is one.
                let page = max(1, focusedWindow.nicklistRows - 2)
                scrollNicklist(focusedWindow, by: up ? -page : page)
            } else {
                let page = max(1, focusedWindow.viewHeight - 2)
                scroll(focusedWindow, by: up ? page : -page)
            }
            return true
        case .home where m == .control:
            scroll(focusedWindow, by: Int.max / 2)
            return true
        case .end where m == .control:
            scrollToBottom(focusedWindow)
            return true
        case .escape where m.isEmpty:
            scrollToBottom(focusedWindow)
            return true
        case .tab:
            complete(forward: true)
            return true
        case .backTab:
            complete(forward: false)
            return true
        case .function(let n) where (1...12).contains(n) && m.isEmpty:
            focusWindow(number: n)
            return true
        default:
            return false
        }
    }

    /// Keys of the /LIST browser. Returns true if handled.
    func handleListKey(_ press: KeyPress) -> Bool {
        guard case .channelList(let serverName)? = currentTarget, let server = servers[serverName] else { return false }
        let list = server.channelList
        let page = max(1, focusedWindow.viewHeight - 2)
        switch (press.key, press.modifiers) {
        case (.up, []): moveListSelection(-1)
        case (.down, []): moveListSelection(1)
        case (.pageUp, []): moveListSelection(-page)
        case (.pageDown, []): moveListSelection(page)
        case (.enter, []) where !editor.text.hasPrefix("/"):
            joinSelectedListEntry()
        case (.character("s"), .alt):
            list.sort = list.sort == .users ? .name : .users
            list.markDirty()
        default:
            return false
        }
        return true
    }

    func moveListSelection(_ delta: Int) {
        guard case .channelList(let serverName)? = currentTarget, let server = servers[serverName] else { return }
        let list = server.channelList
        let count = list.visibleEntries().count
        guard count > 0 else { return }
        list.selected = min(max(0, list.selected + delta), count - 1)
    }

    func joinSelectedListEntry() {
        guard case .channelList(let serverName)? = currentTarget, let server = servers[serverName] else { return }
        let list = server.channelList
        let view = list.visibleEntries()
        guard list.selected < view.count else { return }
        let name = list.entries[view[list.selected]].name
        editor.clear()
        runCommand("/join \(name)", server: server)
    }

    // MARK: Windows and scrolling

    func paneWindow(atRow row: Int) -> Window? {
        for layout in paneLayouts where row >= layout.top && row < layout.top + layout.height {
            return window(id: layout.windowID)
        }
        return nil
    }

    func scroll(_ window: Window, by rows: Int) {
        window.scrollOffset = max(0, window.scrollOffset &+ rows)
        if window.scrollOffset == 0 { window.unseenWhileScrolled = 0 }
        environment.requestRender()
    }

    /// Moves the nick list by `rows` names (positive is down); drawing clamps it.
    func scrollNicklist(_ window: Window, by rows: Int) {
        window.nicklistOffset = max(0, window.nicklistOffset &+ rows)
        environment.requestRender()
    }

    func scrollToBottom(_ window: Window) {
        window.scrollOffset = 0
        window.unseenWhileScrolled = 0
        environment.requestRender()
    }

    func focusNextActiveWindow() {
        guard let current = windows.firstIndex(where: { $0 === focusedWindow }) else { return }
        let best = windows.map(\.activity).max() ?? .none
        guard best > .none else { return }
        for step in 1...windows.count {
            let candidate = windows[(current + step) % windows.count]
            if candidate.activity == best {
                focus(candidate)
                return
            }
        }
    }

    func toggleNicklist() {
        let window = focusedWindow
        window.nicklistVisible = !(window.nicklistVisible ?? config.ui.nicklist)
    }

    /// Ctrl-X: the next channel or query in a merged window, or the next server in the status window.
    func cycleTarget() {
        let window = focusedWindow
        let targets = windowTargets(window).filter { !$0.isList || window.activeTarget == $0 }
        if targets.count > 1 || (targets.count == 1 && window.activeTarget != targets[0]) {
            let index = window.activeTarget.flatMap { targets.firstIndex(of: $0) } ?? -1
            window.activeTarget = targets[(index + 1) % targets.count]
            if let server = window.activeTarget?.server { window.server = server }
        } else if window.isStatus || targets.isEmpty, !serverOrder.isEmpty {
            let index = window.server.flatMap { serverOrder.firstIndex(of: $0) } ?? -1
            window.server = serverOrder[(index + 1) % serverOrder.count]
            if targets.isEmpty { window.activeTarget = nil }
        }
        requestModesForVisibleChannels()
        environment.requestRender()
    }

    // MARK: Paste

    func handlePaste(_ raw: String) {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { Self.cleanPastedLine(String($0)) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty else { return }
        if lines.count == 1 {
            completion = nil
            editor.insert(lines[0])
            return
        }
        // Several lines: what is already typed goes first.
        if !editor.isEmpty {
            lines[0] = editor.text + lines[0]
            editor.clear()
        }
        lines = lines.filter { !$0.isEmpty }
        guard let target = currentTarget, target.acceptsMessages else {
            error(outputBuffer, "Pasted \(lines.count) lines, but this window has no channel or query to send them to.")
            return
        }
        if lines.count > max(1, config.ui.pasteConfirmLines) {
            pendingPaste = (lines, target)
        } else {
            for line in lines { say(line, to: target) }
        }
    }

    func handlePasteConfirmation(_ press: KeyPress) {
        guard let paste = pendingPaste else { return }
        switch (press.key, press.modifiers) {
        case (.enter, []):
            pendingPaste = nil
            for line in paste.lines { say(line, to: paste.target) }
        case (.escape, []), (.character("c"), .control), (.character("g"), .control):
            pendingPaste = nil
            info(outputBuffer, "Paste of \(paste.lines.count) lines cancelled.")
        case (.character("e"), []):
            // Edit: put the first line in the input and drop the rest.
            pendingPaste = nil
            editor.setText(paste.lines[0])
        default:
            break
        }
        environment.requestRender()
    }

    /// Tabs become spaces; other control characters except formatting codes are dropped.
    nonisolated static func cleanPastedLine(_ line: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in line.unicodeScalars {
            switch scalar.value {
            case 0x09: out.append(contentsOf: "    ".unicodeScalars)
            case 0x02, 0x03, 0x04, 0x0F, 0x11, 0x16, 0x1D, 0x1E, 0x1F: out.append(scalar)
            case 0..<0x20, 0x7F, 0x80..<0xA0: continue
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    // MARK: Completion

    func complete(forward: Bool) {
        if var state = completion, state.textAfter == editor.text, !state.candidates.isEmpty {
            state.index = (state.index + (forward ? 1 : -1) + state.candidates.count) % state.candidates.count
            apply(&state)
            completion = state
            return
        }
        let range = editor.currentWordRange
        let word = String(editor.characters[range])
        let atStart = range.lowerBound == 0
        let candidates = completionCandidates(for: word, atStart: atStart)
        guard !candidates.isEmpty else { return }
        let suffix: String
        if word.hasPrefix("/") && atStart {
            suffix = " "
        } else if atStart, let first = candidates.first, !(currentServer?.isupport.isChannel(first) ?? false) {
            suffix = config.ui.completionSuffix
        } else {
            suffix = " "
        }
        var state = CompletionState(candidates: candidates, index: forward ? 0 : candidates.count - 1, range: range,
                                    suffix: suffix, textAfter: "")
        apply(&state)
        completion = state
    }

    private func apply(_ state: inout CompletionState) {
        let replacement = state.candidates[state.index] + state.suffix
        editor.replace(state.range, with: replacement)
        state.range = state.range.lowerBound..<(state.range.lowerBound + replacement.count)
        state.textAfter = editor.text
    }

    func completionCandidates(for word: String, atStart: Bool) -> [String] {
        guard !word.isEmpty else { return [] }
        if atStart, word.hasPrefix("/") {
            let prefix = word.dropFirst().lowercased()
            let names = Set(Self.commandNames).union(aliases.keys).sorted()
            return names.filter { $0.hasPrefix(prefix) }.map { "/" + $0 }
        }
        let server = currentServer
        let firstWord = editor.text.split(separator: " ").first.map { $0.lowercased() } ?? ""

        // Alias names after /unalias and /alias.
        if firstWord == "/unalias" || (firstWord == "/alias" && editor.text.split(separator: " ").count <= 2) {
            let prefix = word.lowercased().hasPrefix("-") ? String(word.lowercased().dropFirst()) : word.lowercased()
            let dash = word.hasPrefix("-") ? "-" : ""
            return aliases.keys.filter { $0.hasPrefix(prefix) }.sorted().map { dash + $0 }
        }

        // Options after /lastlog.
        if firstWord == "/lastlog", word.hasPrefix("-") {
            return LastlogRequest.optionNames.filter { $0.hasPrefix(word.lowercased()) }
        }

        // Options after /join.
        if firstWord == "/join" || firstWord == "/j", word.hasPrefix("-") {
            return ["-here"].filter { $0.hasPrefix(word.lowercased()) }
        }

        // Server names after server commands.
        if ["/connect", "/server", "/disconnect", "/reconnect"].contains(firstWord) {
            return serverOrder.filter { $0.lowercased().hasPrefix(word.lowercased()) }
        }
        // /window add patterns: complete buffer descriptions.
        if firstWord == "/window" || firstWord == "/win" || firstWord == "/w" {
            let options = ["new", "close", "add", "remove", "name", "list", "goto", "move", "show", "hide", "only",
                           "next", "prev", "nicklist", "target"]
            if editor.text.split(separator: " ").count <= 2 && !word.contains(":") {
                let matches = options.filter { $0.hasPrefix(word.lowercased()) }
                if !matches.isEmpty { return matches }
            }
            return buffers.keys.filter { $0.acceptsMessages || $0.isList }
                .map { id -> String in
                    switch id {
                    case .channel(let s, _): return "channel:\(s)/\(buffers[id]?.name ?? "")"
                    case .query(let s, _): return "query:\(s)/\(buffers[id]?.name ?? "")"
                    default: return id.description
                    }
                }
                .filter { $0.lowercased().hasPrefix(word.lowercased()) }
                .sorted()
        }

        guard let server else { return [] }
        let folded = server.fold(word)
        if let first = word.first, server.isupport.channelTypes.contains(first) {
            return server.channels.values.filter { $0.joined && server.fold($0.name).hasPrefix(folded) }
                .map(\.name)
                .sorted { $0.lowercased() < $1.lowercased() }
        }

        var nicks: [String] = []
        switch currentTarget {
        case .channel?:
            if let name = currentTarget.flatMap({ buffers[$0]?.name }), let channel = server.channel(name) {
                let members = channel.members.values.filter { server.fold($0.nick).hasPrefix(folded) && !server.isMe($0.nick) }
                // People who spoke recently come first.
                nicks = members.sorted { a, b in
                    switch (a.lastSpoke, b.lastSpoke) {
                    case let (x?, y?): return x > y
                    case (.some, nil): return true
                    case (nil, .some): return false
                    case (nil, nil): return server.fold(a.nick) < server.fold(b.nick)
                    }
                }.map(\.nick)
            }
        case .query?:
            if let name = currentTarget.flatMap({ buffers[$0]?.name }), server.fold(name).hasPrefix(folded) {
                nicks = [name]
            }
        default:
            break
        }
        if server.fold(server.nick).hasPrefix(folded) { nicks.append(server.nick) }
        if nicks.isEmpty {
            // Fall back to open queries and notify-list nicks.
            let queries = buffers.compactMap { id, buffer -> String? in
                if case .query(let s, _) = id, s == server.name, server.fold(buffer.name).hasPrefix(folded) { return buffer.name }
                return nil
            }
            nicks = queries.sorted() + notifyNicks.filter { server.fold($0).hasPrefix(folded) && !queries.contains($0) }
        }
        return nicks
    }
}
