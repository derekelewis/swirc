import Foundation
import RelayProtocol
import IRCProtocol

/// Who a command runs for. The TUI runs commands without a context, so its focused window
/// decides the target; a relay front-end names the buffer, and the TUI's view stays as it is.
final class CommandContext {
    enum Origin: Equatable {
        case terminal
        /// A relay front-end, by its client id.
        case frontEnd(Int)
    }

    let origin: Origin
    /// The buffer the input was typed in.
    let target: BufferID
    /// Set when a command could not run from here; the front-end gets it as the answer.
    var refusal: InputRefusal?

    init(origin: Origin, target: BufferID) {
        self.origin = origin
        self.target = target
    }
}

/// Why input from a relay front-end was not run.
enum InputRefusal: Equatable {
    case noSuchBuffer
    /// The input would go out as more than `limit` IRC messages (long lines are split).
    case tooManyLines(limit: Int)
    /// A command line longer than `limit` bytes.
    case tooLong(limit: Int)
    /// The command changes what the terminal shows, so only the TUI can run it.
    case terminalOnly(command: String)

    var code: String {
        switch self {
        case .noSuchBuffer: return "no_such_buffer"
        case .tooManyLines: return "too_many_lines"
        case .tooLong: return "too_long"
        case .terminalOnly: return "terminal_only"
        }
    }

    var message: String {
        switch self {
        case .noSuchBuffer: return "That buffer is closed"
        case .tooManyLines(let limit):
            return "At most \(limit) messages can be sent at once; a long line counts once for each message it is split into"
        case .tooLong(let limit): return "A command can be at most \(limit) bytes"
        case .terminalOnly(let command): return "/\(command) changes what the terminal shows, so it only works there"
        }
    }
}

/// What a relay front-end reports about the user there.
struct FrontEndPresence: Equatable {
    /// The name the front-end gave when it logged in.
    var name: String?
    /// The front-end is on screen (a visible browser tab, a foreground app).
    var visible: Bool
    /// The buffer it shows, if any.
    var focused: BufferID?
    /// When the user last typed or clicked there.
    var lastInput: Date?
}

extension Client {
    /// Commands that change what the terminal shows. Front-ends keep their own layout, so these
    /// refuse them.
    static let terminalOnlyCommands: Set<String> = ["window", "win", "w", "close", "wc", "clear", "lastlog"]
    /// The most IRC messages one relay input may send, after long lines are split.
    static let frontEndInputLineLimit = 100
    /// The longest command line a relay input may run.
    static let frontEndCommandByteLimit = 4096

    /// True while a relay front-end's command runs.
    var isFrontEndCommand: Bool {
        if case .frontEnd? = commandContext?.origin { return true }
        return false
    }

    /// Runs input from relay front-end `client` as if it was typed in a TUI window whose target
    /// is `target`: one line can be a command (aliases included), several lines are always sent
    /// as messages, and `literal` sends even a line starting with / as a message. Output goes to
    /// `target`, or to a server buffer for commands about another server, and so do the
    /// server's replies that arrive later (see `replyBuffer(for:)`). The TUI's focus, panes and
    /// input line stay as they are. Input that would go out as more than
    /// `frontEndInputLineLimit` messages is refused whole, as the TUI asks before such a paste.
    @discardableResult
    func runFrontEndInput(_ text: String, in target: BufferID, from client: Int, literal: Bool = false) -> InputRefusal? {
        guard buffers[target] != nil else { return .noSuchBuffer }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { Self.cleanPastedLine(String($0)) }
            .filter { !$0.isEmpty }
        guard lines.count <= Self.frontEndInputLineLimit else { return .tooManyLines(limit: Self.frontEndInputLineLimit) }
        guard !lines.isEmpty else { return nil }
        let isCommand = lines.count == 1 && !literal && lines[0].hasPrefix("/") && !lines[0].hasPrefix("//")
        if isCommand {
            guard lines[0].utf8.count <= Self.frontEndCommandByteLimit else { return .tooLong(limit: Self.frontEndCommandByteLimit) }
        } else if messageCount(of: lines, in: target) > Self.frontEndInputLineLimit {
            return .tooManyLines(limit: Self.frontEndInputLineLimit)
        }
        let context = CommandContext(origin: .frontEnd(client), target: target)
        let outer = commandContext
        commandContext = context
        defer {
            commandContext = outer
            requestRender()
        }
        if lines.count == 1 && !literal {
            let line = lines[0]
            if line.hasPrefix("//") {
                sendText(String(line.dropFirst()))
            } else if line.hasPrefix("/") {
                runCommandLine(line)
            } else {
                sendText(line)
            }
        } else if !target.acceptsMessages {
            error(target, "\(lines.count) lines not sent: this buffer has no channel or query")
        } else if let problem = sendProblem(target) {
            error(target, "\(problem): \(lines.count) lines not sent")
        } else {
            for line in lines { say(line, to: target) }
        }
        return context.refusal
    }

    /// How many messages `lines` go out as in `target`, with long lines split as `say` does.
    func messageCount(of lines: [String], in target: BufferID) -> Int {
        guard let server = target.server.flatMap({ servers[$0] }), let name = buffers[target]?.name else { return lines.count }
        let budget = server.messageBudget(target: name)
        return lines.reduce(0) { count, line in
            let text = line.hasPrefix("//") && lines.count == 1 ? String(line.dropFirst()) : line
            return count + MessageSplitter.split(text, maxBytes: budget).count
        }
    }

    /// Drops channels from the TUI's pending /join focus, so their JOIN leaves the focus alone.
    func forgetPendingJoinFocus(_ server: ServerState, _ names: [String]) {
        guard var pending = pendingJoinFocus, pending.server == server.name else { return }
        for name in names { pending.channels.remove(server.fold(name)) }
        pendingJoinFocus = pending.channels.isEmpty ? nil : pending
    }

    /// Refuses a command that only the terminal can run, when a front-end runs it. Returns
    /// whether it was refused.
    func refuseIfTerminalOnly(_ command: String) -> Bool {
        guard isFrontEndCommand else { return false }
        commandContext?.refusal = .terminalOnly(command: command)
        return true
    }

    /// Closes a buffer the way a front-end asks to: a joined channel is parted (the PART reply
    /// removes it), and other channels, queries and lists are removed. Windows change only as
    /// removing a buffer already makes them.
    func closeBuffer(_ id: BufferID) {
        switch id {
        case .channel(let serverName, let folded):
            if let server = servers[serverName], let name = buffers[id]?.name, server.channel(name)?.joined == true,
               server.status == .connected {
                send(server, IRCMessage("PART", name))
                return
            }
            servers[serverName]?.channels.removeValue(forKey: folded)
            removeBuffer(id)
        case .query, .channelList:
            removeBuffer(id)
        case .status, .server:
            break
        }
        requestRender()
    }

    // MARK: Presence

    /// Records what relay front-end `client` says the user is doing there.
    func updatePresence(of client: Int, name: String? = nil, visible: Bool, focused: BufferID?, lastInputAgo: Duration?) {
        let lastInput = lastInputAgo.map { environment.now().addingTimeInterval(-Double($0.components.seconds)) }
        frontEndPresence[client] = FrontEndPresence(name: name, visible: visible, focused: focused, lastInput: lastInput)
        requestRender()
    }

    /// Forgets a front-end that went away.
    func removePresence(of client: Int) {
        guard frontEndPresence.removeValue(forKey: client) != nil else { return }
        requestRender()
    }

    /// Whether the user is looking at swirc anywhere: the terminal has focus or a front-end
    /// is visible.
    var userIsPresent: Bool {
        terminalFocused || frontEndPresence.values.contains { $0.visible }
    }

    /// Presence as front-ends see it.
    func relayPresence() -> Relay.Presence {
        let now = environment.now()
        func ago(_ date: Date?) -> Int? { date.map { max(0, Int(now.timeIntervalSince($0))) } }
        let clients = frontEndPresence.keys.sorted().compactMap { id -> Relay.Presence.FrontEnd? in
            guard let presence = frontEndPresence[id] else { return nil }
            return Relay.Presence.FrontEnd(clientId: id, name: presence.name, visible: presence.visible,
                                           focused: presence.focused.flatMap { buffers[$0]?.bid },
                                           lastInputAgo: ago(presence.lastInput))
        }
        return Relay.Presence(present: userIsPresent,
                              tui: Relay.Presence.Terminal(focused: terminalFocused, lastInputAgo: ago(lastInputTime)),
                              clients: clients)
    }

    /// Whether a visible front-end shows buffer `id`.
    func isReadingInFrontEnd(_ id: BufferID) -> Bool {
        frontEndPresence.values.contains { $0.visible && $0.focused == id }
    }
}
