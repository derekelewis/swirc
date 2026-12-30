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

/// A paste of several lines waiting for the user to send or cancel it.
struct PendingPaste {
    let target: BufferID
    /// Text typed after the cursor when the paste came; it ends the last pasted line.
    private let tail: String
    /// The lines so far, cleaned, without empty lines. The first starts with the text that was
    /// typed before the cursor.
    private var body: [String] = []
    /// The last line has had no line break yet, so more pasted text continues it.
    private var open = false
    /// How many messages the lines make once long ones are split.
    var messageCount = 0

    /// A paste going to `target`, inserted at `cursor` in the typed `input`.
    init(target: BufferID, input: [Character] = [], cursor: Int = 0) {
        self.target = target
        let cursor = min(max(0, cursor), input.count)
        tail = String(input[cursor...])
        let head = String(input[..<cursor])
        if !head.isEmpty {
            body = [head]
            open = true
        }
    }

    /// The lines to send.
    var lines: [String] {
        guard !tail.isEmpty else { return body }
        if open, let last = body.last { return body.dropLast() + [last + tail] }
        return body + [tail]
    }

    /// Adds pasted text; it continues the last line if that has not ended yet.
    mutating func append(_ text: String) {
        let parts = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { Client.cleanPastedLine(String($0)) }
        for (index, part) in parts.enumerated() {
            if index == 0, open, !body.isEmpty {
                body[body.count - 1] += part
            } else if !part.isEmpty {
                body.append(part)
            }
        }
        if parts.count > 1 {
            open = !(parts.last?.isEmpty ?? true)
        } else if parts.first?.isEmpty == false {
            open = true
        }
    }
}

extension Client {
    /// Handles the events decoded from one burst of terminal input (see `InputReader`). In a
    /// terminal without bracketed paste, a burst of text that nobody could type that fast is
    /// taken as a paste, as is any more text while a paste waits for an answer.
    public func handleInput(burst events: [InputEvent]) {
        if config.ui.pasteDetectMilliseconds > 0, let text = PasteDetector.text(of: events),
           pendingPaste != nil || PasteDetector.isPaste(text) {
            lastInputTime = environment.now()
            handlePaste(text)
            requestRender()
            return
        }
        for event in events { handleInput(event) }
    }

    /// Handles one decoded terminal input event.
    public func handleInput(_ event: InputEvent) {
        switch event {
        case .key(let press):
            lastInputTime = environment.now()
            handleKey(press)
        case .paste(let text):
            lastInputTime = environment.now()
            handlePaste(text)
        case .mouseWheel(let up, let row, let column):
            lastInputTime = environment.now()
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
            if focused {
                focusedWindow.activity = .none
                markVisibleBuffersRead()
            }
        }
        requestRender()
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
            // A command typed in the channel list can be recalled in the other windows too.
            if focusedChannelList != nil { lineEditor.addHistory(line) }
            submit(line)
        case .edited, .unhandled:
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
        requestRender()
    }

    /// Moves the nick list by `rows` names (positive is down); drawing clamps it.
    func scrollNicklist(_ window: Window, by rows: Int) {
        window.nicklistOffset = max(0, window.nicklistOffset &+ rows)
        requestRender()
    }

    func scrollToBottom(_ window: Window) {
        window.scrollOffset = 0
        window.unseenWhileScrolled = 0
        requestRender()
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
        requestRender()
    }

    // MARK: Paste

    /// Takes a paste: one line goes into the input line at the cursor; several lines are sent to
    /// the current channel or query, after asking first when they make more messages than
    /// `ui.paste_confirm_lines`. Text that is already typed joins the paste where the cursor is.
    func handlePaste(_ raw: String) {
        completion = nil
        if pendingPaste != nil {
            // The rest of a paste that came in pieces, or another paste, while the question is up.
            pendingPaste?.append(raw)
            countPendingPasteMessages()
            return
        }
        // The paste on its own, without what is typed, decides between one line and several.
        var pasted = PendingPaste(target: .status)
        pasted.append(raw)
        guard pasted.lines.count > 1 else {
            if let line = pasted.lines.first { editor.insert(line) }
            return
        }
        guard let target = currentTarget, target.acceptsMessages else {
            error(outputBuffer, "Pasted \(pasted.lines.count) lines, but this window has no channel or query to send them to.")
            return
        }
        var paste = PendingPaste(target: target, input: editor.characters, cursor: editor.cursor)
        paste.append(raw)
        pendingPaste = paste
        countPendingPasteMessages()
        if pendingPaste!.messageCount <= max(1, config.ui.pasteConfirmLines) {
            sendPendingPaste()
        }
    }

    /// Counts the messages the waiting paste will be sent as, with long lines split as `say` does.
    func countPendingPasteMessages() {
        guard var paste = pendingPaste else { return }
        let lines = paste.lines
        if let server = paste.target.server.flatMap({ servers[$0] }), let name = buffers[paste.target]?.name {
            let budget = server.messageBudget(target: name)
            paste.messageCount = lines.reduce(0) { $0 + MessageSplitter.split($1, maxBytes: budget).count }
        } else {
            paste.messageCount = lines.count
        }
        pendingPaste = paste
    }

    /// Keys while a paste waits for an answer. They follow irssi: Ctrl-K sends, Ctrl-C cancels,
    /// Ctrl-P shows the lines and Ctrl-E puts them in the input line. Enter and typing do
    /// nothing, so a line break that arrives late from the paste itself cannot send it.
    func handlePasteConfirmation(_ press: KeyPress) {
        guard pendingPaste != nil else { return }
        switch (press.key, press.modifiers) {
        case (.character("k"), .control):
            sendPendingPaste()
        case (.escape, []), (.character("c"), .control), (.character("g"), .control):
            let count = pendingPaste!.lines.count
            pendingPaste = nil
            info(outputBuffer, "Paste of \(count) lines cancelled.")
        case (.character("p"), .control):
            previewPendingPaste()
        case (.character("e"), .control):
            // One line, to edit and send as a single message, or to clear.
            let text = pendingPaste!.lines.joined(separator: " ")
            pendingPaste = nil
            editor.setText(text)
        case (.pageUp, _), (.pageDown, _), (.home, .control), (.end, .control):
            // Scrolling, to read a preview.
            _ = handleGlobalKey(press)
        default:
            break
        }
        requestRender()
    }

    /// Sends the waiting paste, which ends the question. The text typed before the paste was
    /// part of it, so the input line is cleared, unless nothing can be sent.
    func sendPendingPaste() {
        guard let paste = pendingPaste else { return }
        pendingPaste = nil
        if let problem = sendProblem(paste.target) {
            error(outputBuffer, "\(problem): paste of \(paste.lines.count) lines not sent")
            return
        }
        editor.clear()
        for line in paste.lines { say(line, to: paste.target) }
    }

    /// Shows the waiting paste in the current window only, without logging it: an accidental
    /// paste can hold something private.
    func previewPendingPaste() {
        guard let paste = pendingPaste else { return }
        let lines = paste.lines
        let window = focusedWindow
        let shown = lines.prefix(Self.pastePreviewLines)
        printWindowOnly("Paste to \(label(for: paste.target)), \(lines.count) lines:", in: window)
        for line in shown { printWindowOnly("> " + line, in: window) }
        if lines.count > shown.count {
            printWindowOnly("… and \(lines.count - shown.count) more lines", in: window)
        }
        scrollToBottom(window)
    }

    /// The most lines Ctrl-P shows of a paste.
    static let pastePreviewLines = 200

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
        let suffix = completionSuffix(for: word, atStart: atStart, candidates: candidates, server: currentServer)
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

    /// What goes after a completed word: the nick suffix (": ") for a nick at the start of
    /// the line, otherwise a space.
    func completionSuffix(for word: String, atStart: Bool, candidates: [String], server: ServerState?) -> String {
        if word.hasPrefix("/") && atStart { return " " }
        if atStart, let first = candidates.first, !(server?.isupport.isChannel(first) ?? false) {
            return config.ui.completionSuffix
        }
        return " "
    }

    /// Candidates for `word` in the terminal's input line.
    func completionCandidates(for word: String, atStart: Bool) -> [String] {
        completionCandidates(for: word, atStart: atStart, line: editor.text, target: currentTarget, server: currentServer)
    }

    /// Candidates for `word` in input line `line`, typed in a window whose target is `target`.
    func completionCandidates(for word: String, atStart: Bool, line: String, target: BufferID?,
                              server: ServerState?) -> [String] {
        guard !word.isEmpty else { return [] }
        if atStart, word.hasPrefix("/") {
            let prefix = word.dropFirst().lowercased()
            let names = Set(Self.commandNames).union(aliases.keys).union(scripts.commands.keys).sorted()
            return names.filter { $0.hasPrefix(prefix) }.map { "/" + $0 }
        }
        let firstWord = line.split(separator: " ").first.map { $0.lowercased() } ?? ""

        // Alias names after /unalias and /alias.
        if firstWord == "/unalias" || (firstWord == "/alias" && line.split(separator: " ").count <= 2) {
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

        if firstWord == "/set" { return settingCandidates(for: word, line: line) }

        if firstWord == "/script" { return scriptCandidates(for: word, line: line) }

        if firstWord == "/server" { return serverCandidates(for: word, line: line) }

        // Server names after server commands.
        if ["/connect", "/disconnect", "/reconnect"].contains(firstWord) {
            return serverOrder.filter { $0.lowercased().hasPrefix(word.lowercased()) }
        }
        // /window add patterns: complete buffer descriptions.
        if firstWord == "/window" || firstWord == "/win" || firstWord == "/w" {
            let options = ["new", "close", "add", "remove", "name", "list", "goto", "move", "show", "hide", "only",
                           "next", "prev", "nicklist", "target"]
            if line.split(separator: " ").count <= 2 && !word.contains(":") {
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
        switch target {
        case .channel?:
            if let name = target.flatMap({ buffers[$0]?.name }), let channel = server.channel(name) {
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
            if let name = target.flatMap({ buffers[$0]?.name }), server.fold(name).hasPrefix(folded) {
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
