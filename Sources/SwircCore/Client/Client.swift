import Foundation
import IRCNetwork
import IRCProtocol
import RelayProtocol
import RelayServer
import TerminalUI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Hooks from the client to the program around it.
public struct ClientEnvironment {
    /// Writes raw bytes to the terminal outside a frame (desktop notifications, bell).
    public var writeToTerminal: @MainActor (String) -> Void = { _ in }
    /// Asks for a redraw soon.
    public var requestRender: @MainActor () -> Void = {}
    /// Forgets what is on screen and redraws everything (Ctrl-L).
    public var invalidateScreen: @MainActor () -> Void = {}
    /// Ends the program with an exit code.
    public var quit: @MainActor (Int32) -> Void = { _ in }
    /// Suspends the process (Ctrl-Z).
    public var suspend: @MainActor () -> Void = {}
    /// Makes connections; tests replace it.
    public var makeConnection: @MainActor (ConnectionSettings) -> ServerConnection = { ServerConnection(settings: $0) }
    /// Where `/notify add`, `/ignore` and `/alias` are saved; nil disables saving.
    public var statePath: String? = PersistentState.defaultPath
    /// The config file /reload reads; nil when there is none to reload.
    public var configPath: String?
    /// The time source, replaceable in tests.
    public var now: @MainActor () -> Date = { Date() }

    public init() {}
}

/// The IRC client: servers, buffers, windows, commands and drawing. Lives on the main actor.
@MainActor
public final class Client {
    public internal(set) var config: Config
    /// The config as it was last read from or saved to the file; what differs from it is unsaved.
    var savedConfig: Config
    var environment: ClientEnvironment

    var servers: [String: ServerState] = [:]
    var serverOrder: [String] = []
    var buffers: [BufferID: Buffer] = [:]
    var windows: [Window] = []
    var panes: [Pane] = []
    var focusedPane = 0
    var paneLayouts: [PaneLayout] = []
    var nextWindowID = 1
    var lineSequence = 0
    /// The next buffer's `bid`.
    var nextBufferID = 1
    /// Relay front-ends listening for changes; nil while none are.
    var eventHub: CoreEventHub?
    /// Set while a relay front-end's command runs; the TUI's commands run without one.
    var commandContext: CommandContext?
    /// What each relay front-end says the user is doing there, by its client id.
    var frontEndPresence: [Int: FrontEndPresence] = [:]
    /// When the user last pressed a key, pasted or used the mouse in the terminal.
    var lastInputTime: Date?
    /// Windows shown in a pane when activity was last brought up to date.
    var shownWindowIDs: Set<Int> = []
    /// True while a line typed in the TUI runs.
    var runningTerminalInput = false
    /// The relays front-ends attach to, one per enabled `[[relay]]`.
    var relayServers: [RelayServer] = []
    /// The latest queued relay starts and stops; see `queueRelayWork`.
    var relayLifecycle: Task<Void, Never>?
    /// Tells front-ends which run their buffer and line ids belong to.
    let runID = Client.makeRunID()

    /// The input line of the focused window: the channel list has its own, every other window shares one.
    var editor: LineEditor {
        get { focusedChannelList?.editor ?? lineEditor }
        set {
            if let list = focusedChannelList { list.editor = newValue } else { lineEditor = newValue }
        }
    }
    var lineEditor = LineEditor()
    var completion: CompletionState?
    /// A paste waiting for the user to send or cancel it.
    var pendingPaste: PendingPaste?
    var terminalFocused = true
    var state: PersistentState
    var logger: LogWriter?
    /// True while log failures are being shown, so the lines that report them don't recurse.
    var reportingLogErrors = false
    var shuttingDown = false
    /// Set by /quit with a message.
    public internal(set) var quitMessage: String?
    /// Channels the user asked to join; their windows get focus when the JOIN arrives.
    var pendingJoinFocus: (server: String, channels: Set<String>)?
    /// Channels joined with /join -here, by the window that should show them, and whether the
    /// TUI typed it, so that the window gets focus when the JOIN arrives.
    var pendingJoinHere: [BufferID: (window: Int, focus: Bool)] = [:]
    /// When the latest desktop notifications went out, for `notify.desktop_per_minute`.
    var recentNotifications: [Date] = []
    /// Loaded scripts, with their handlers and commands.
    let scripts = Scripts()
    /// Notification events sent to front-ends in the last minute.
    var recentRelayNotifications: [Date] = []

    public init(config: Config, environment: ClientEnvironment = ClientEnvironment()) {
        self.config = config
        self.savedConfig = config
        self.environment = environment
        self.state = environment.statePath.map { PersistentState.load(path: $0) } ?? PersistentState()
        if config.logging.enabled {
            logger = LogWriter(directory: Config.expandPath(config.logging.directory),
                               stripFormatting: config.logging.stripFormatting)
        }
    }

    // MARK: Startup

    /// Creates the status window and configured windows, then connects autoconnect servers.
    public func start(autoconnect: Bool = true) {
        let status = Window(id: nextWindowID, name: "status", buffers: [.status], patterns: [], isStatus: true,
                            capacity: config.ui.scrollbackLines)
        status.activeTarget = nil
        nextWindowID += 1
        windows.append(status)
        panes = [Pane(windowID: status.id)]
        _ = ensureBuffer(.status, name: "status")

        for windowConfig in config.windows {
            let patterns = windowConfig.buffers.compactMap(BufferPattern.init(parsing:))
            let window = Window(id: nextWindowID, name: windowConfig.name, buffers: [], patterns: patterns, isStatus: false,
                                capacity: config.ui.scrollbackLines)
            nextWindowID += 1
            windows.append(window)
        }

        noteVisibleWindows()
        info(.status, "swirc \(swircVersion). Type /help for commands; Alt-1..9 switch windows; /quit exits.")
        for warning in config.warnings { error(.status, warning) }
        if config.servers.isEmpty {
            info(.status, "No servers configured. Use /connect irc.example.net to connect, /server add irc.example.net to set one up, or run swirc --sample-config for a config file template.")
        }

        for serverConfig in config.servers {
            let server = addServer(serverConfig)
            if serverConfig.autoconnect && autoconnect { connect(server) }
        }
        startRelays()
        loadConfiguredScripts()
        requestRender()
    }

    @discardableResult
    func addServer(_ serverConfig: ServerConfig) -> ServerState {
        let identity = config.resolvedIdentity(for: serverConfig)
        let server = ServerState(config: serverConfig, nick: identity.nick)
        servers[serverConfig.name] = server
        if !serverOrder.contains(serverConfig.name) { serverOrder.append(serverConfig.name) }
        // Front-ends hear of the server before its buffer.
        noteServerChange(server)
        _ = ensureBuffer(.server(serverConfig.name), name: serverConfig.name)
        if statusWindow.server == nil { statusWindow.server = serverConfig.name }
        server.rejoin = serverConfig.autojoin
        return server
    }

    /// Quits a server and closes its windows.
    func removeServer(_ server: ServerState) {
        // The new connection of a server added again under this name must not hear from this one.
        server.eventTask?.cancel()
        server.isonTask?.cancel()
        if let connection = server.connection {
            disconnect(server, message: nil)
            Task {
                try? await Task.sleep(for: .seconds(2.5)) // time for the QUIT to go out
                connection.shutdown()
            }
        }
        server.status = .disconnected
        dropQueries(server)
        tellScriptsDisconnected(server, reason: "The server was removed")
        servers[server.name] = nil
        serverOrder.removeAll { $0 == server.name }
        for window in windows where window.server == server.name { window.server = nil }
        statusWindow.server = statusWindow.server ?? serverOrder.first
        for id in buffers.keys.filter({ $0.server == server.name }) { removeBuffer(id) }
        noteVisibleWindows()
        requestRender()
    }

    /// Sends QUIT to every server and waits briefly for the links to close.
    public func shutdown(message: String? = nil) async {
        guard !shuttingDown else { return }
        shuttingDown = true
        // Run in its own task, which isn't cancelled along with the caller, so a cancelled caller
        // still gives servers time to see the QUIT and still closes the logs; otherwise the
        // sleep in quitAndClose returns at once and the loop spins. Don't switch this to
        // withTaskCancellationShield while macOS 26 is supported: even behind #available(macOS
        // 27, *), Swift 6.4.4 links it so that swirc doesn't launch on macOS 26.
        await Task { await quitAndClose(message: message) }.value
    }

    private func quitAndClose(message: String?) async {
        await stopRelays()
        for server in servers.values where server.connection != nil {
            server.userRequestedDisconnect = true
            server.connection?.disconnect(quitMessage: message ?? server.config.quitMessage ?? config.quitMessage)
        }
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline, servers.values.contains(where: { $0.status != .disconnected && $0.connection != nil }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        for server in servers.values {
            server.isonTask?.cancel()
            server.connection?.shutdown()
        }
        unloadAllScripts()
        logger?.closeAll()
    }

    // MARK: Windows

    var statusWindow: Window { windows[0] }

    var focusedWindow: Window {
        let id = panes[min(focusedPane, panes.count - 1)].windowID
        return windows.first { $0.id == id } ?? statusWindow
    }

    func window(id: Int) -> Window? { windows.first { $0.id == id } }

    func windowNumber(_ window: Window) -> Int { (windows.firstIndex { $0 === window } ?? 0) + 1 }

    func isVisible(_ window: Window) -> Bool { panes.contains { $0.windowID == window.id } }

    /// Windows that show `id`.
    func windows(containing id: BufferID) -> [Window] {
        let name = buffers[id]?.name ?? ""
        return windows.filter { $0.contains(id, displayName: name) }
    }

    /// Makes a window for `id` unless one already shows it.
    func ensureWindow(for id: BufferID) {
        guard windows(containing: id).isEmpty else { return }
        if config.ui.autoWindows || id.isList {
            let window = Window(id: nextWindowID, name: nil, buffers: [id], patterns: [], isStatus: false,
                                capacity: config.ui.scrollbackLines)
            nextWindowID += 1
            windows.append(window)
            backfill(window)
        } else {
            statusWindow.buffers.append(id)
            backfill(statusWindow)
        }
    }

    /// Fills a new window's view from the buffers it shows.
    func backfill(_ window: Window) {
        var lines: [Line] = []
        for (id, buffer) in buffers where window.contains(id, displayName: buffer.name) {
            lines.append(contentsOf: buffer.lines.elements)
        }
        lines.sort { $0.seq < $1.seq }
        window.lines.removeAll()
        for line in lines.suffix(window.lines.capacity) { window.lines.append(line) }
        if window.activeTarget == nil {
            window.activeTarget = windowTargets(window).first
        }
    }

    /// Buffers a window shows that accept messages, for Ctrl-X cycling.
    func windowTargets(_ window: Window) -> [BufferID] {
        let ids = buffers.keys.filter { id in
            (id.acceptsMessages || id.isList) && window.contains(id, displayName: buffers[id]!.name)
        }
        return ids.sorted { (buffers[$0]?.name.lowercased() ?? "", $0.description) < (buffers[$1]?.name.lowercased() ?? "", $1.description) }
    }

    /// Shows `window` in the focused pane, or focuses the pane already showing it.
    func focus(_ window: Window) {
        if let index = panes.firstIndex(where: { $0.windowID == window.id }) {
            focusedPane = index
        } else {
            panes[focusedPane].windowID = window.id
        }
        window.activity = .none
        completion = nil
        noteVisibleWindows()
        markVisibleBuffersRead()
        requestModesForVisibleChannels()
        requestRender()
    }

    func focusWindow(number: Int) {
        guard number >= 1, number <= windows.count else { return }
        focus(windows[number - 1])
    }

    /// Closes a window. Closing a merged window closes the view, not the conversations: each
    /// channel or query that no other window shows gets a window of its own again (or goes to the
    /// status window when `auto_windows` is off), with its scrollback. A channel list that no
    /// other window shows is closed. Returns the channels and queries that got a new home.
    @discardableResult
    func closeWindow(_ window: Window) -> [BufferID] {
        guard !window.isStatus, let index = windows.firstIndex(where: { $0 === window }) else { return [] }
        let shown = windowTargets(window)
        windows.remove(at: index)
        // Panes that showed it fall back to a neighbour, or go away when others remain.
        for i in panes.indices.reversed() where panes[i].windowID == window.id {
            if panes.count > 1 {
                panes.remove(at: i)
                if focusedPane >= panes.count { focusedPane = panes.count - 1 }
            } else {
                panes[i].windowID = windows[max(0, index - 1)].id
            }
        }
        var rehomed: [BufferID] = []
        for id in shown where windows(containing: id).isEmpty {
            if id.isList {
                removeBuffer(id)
            } else {
                ensureWindow(for: id)
                rehomed.append(id)
            }
        }
        noteVisibleWindows()
        requestRender()
        return rehomed
    }

    // MARK: Buffers and lines

    @discardableResult
    func ensureBuffer(_ id: BufferID, name: String) -> Buffer {
        if let buffer = buffers[id] { return buffer }
        // Every line so far is older than the buffer, so its marker starts after them.
        let buffer = Buffer(id: id, bid: nextBufferID, name: name, capacity: config.ui.scrollbackLines,
                            readSeq: lineSequence)
        nextBufferID += 1
        buffers[id] = buffer
        // The newest logged lines come first, already read.
        let replayed = replayLog(into: buffer)
        noteBufferChange(buffer)
        if eventHub != nil {
            for line in replayed { emit(.line(relayLine(line, bid: buffer.bid))) }
        }
        // A window that already shows the buffer gets them now; a new one is filled from it.
        for window in windows(containing: id) {
            for line in replayed { show(line, in: window) }
        }
        ensureWindow(for: id)
        // Configured windows pick up matching buffers as they appear.
        for window in windows where window.activeTarget == nil && window.contains(id, displayName: name) && (id.acceptsMessages || id.isList) {
            window.activeTarget = id
        }
        return buffer
    }

    func removeBuffer(_ id: BufferID) {
        if let removed = buffers.removeValue(forKey: id) { noteBufferClosed(removed.bid) }
        var emptied: [Window] = []
        for window in windows {
            let showed = window.buffers.contains(id)
            window.buffers.removeAll { $0 == id }
            if window.activeTarget == id { window.activeTarget = windowTargets(window).first }
            if showed, !window.isStatus, window.patterns.isEmpty, window.buffers.isEmpty { emptied.append(window) }
        }
        // Automatic windows that showed only this buffer close with it. A window made with
        // /window new and not filled yet stays.
        for window in emptied { closeWindow(window) }
    }

    /// Renames a buffer in place (a query whose nick changed).
    func renameBuffer(_ old: BufferID, to new: BufferID, name: String) {
        guard let buffer = buffers.removeValue(forKey: old), buffers[new] == nil else { return }
        let renamed = Buffer(id: new, bid: buffer.bid, name: name, capacity: buffer.lines.capacity,
                             readSeq: buffer.readSeq, readTime: buffer.readTime)
        renamed.lines = buffer.lines
        renamed.droppedThroughSeq = buffer.droppedThroughSeq
        renamed.unread = buffer.unread
        buffers[new] = renamed
        noteBufferChange(renamed)
        for window in windows {
            if let i = window.buffers.firstIndex(of: old) { window.buffers[i] = new }
            if window.activeTarget == old { window.activeTarget = new }
        }
    }

    func label(for id: BufferID) -> String {
        let name = buffers[id]?.name ?? id.description
        let multipleServers = servers.count > 1
        switch id {
        case .channel(let s, _), .query(let s, _):
            return multipleServers ? "\(s)/\(name)" : name
        default:
            return name
        }
    }

    func timestamp(_ date: Date) -> String {
        Self.formatTime(date, format: config.ui.timestampFormat)
    }

    nonisolated static func formatTime(_ date: Date, format: String) -> String {
        guard !format.isEmpty else { return "" }
        // Dates can come from servers. time_t() traps on NaN, infinity or a value out of range,
        // and localtime_r fails for years it can't represent: show "?" instead.
        guard let seconds = Int64(exactly: date.timeIntervalSince1970.rounded(.down)) else { return "?" }
        var time = time_t(seconds)
        // tm has a pointer field (tm_zone), so Swift counts the type as unsafe. localtime_r and
        // strftime get these locals' addresses for one call each, and strftime writes at most
        // buffer.count bytes.
        var parts = unsafe tm()
        guard unsafe localtime_r(&time, &parts) != nil else { return "?" }
        var buffer = [CChar](repeating: 0, count: 128)
        let n = unsafe strftime(&buffer, buffer.count, format, &parts)
        // CChar is signed on some platforms and unsigned on others; read it as bytes.
        return String(decoding: buffer[..<n].lazy.map { UInt8(truncatingIfNeeded: $0) }, as: UTF8.self)
    }

    /// Appends a line to a buffer and every window that shows it.
    func addLine(_ id: BufferID, kind: LineKind, nick: String? = nil, prefix: String = "", text: String,
                 time: Date? = nil, highlight: Bool = false, own: Bool = false, activity: Activity? = nil,
                 bufferName: String? = nil) {
        let buffer = ensureBuffer(id, name: bufferName ?? defaultName(for: id))
        lineSequence += 1
        let when = time ?? environment.now()
        let level: Activity = own ? .none : (activity ?? Self.defaultActivity(kind: kind, highlight: highlight, own: own))
        let line = Line(seq: lineSequence, time: when, timestamp: timestamp(when), kind: kind, nick: nick, prefix: prefix,
                        text: text, highlight: highlight, own: own, source: id, label: label(for: id), level: level)
        if let dropped = buffer.lines.append(line) {
            buffer.droppedThroughSeq = max(buffer.droppedThroughSeq, dropped.seq)
        }
        // A new line is always after the read marker.
        buffer.unread.add(level.relayLevel)
        if eventHub != nil { emit(.line(relayLine(line, bid: buffer.bid))) }
        if let server = id.server, let state = servers[server], !state.config.log {
            // Logging is off for this server.
        } else {
            line.logPosition = logger?.write(line, buffer: id, name: buffer.name, arrived: environment.now())
            reportLogErrors()
        }

        for window in windows(containing: id) {
            show(line, in: window)
            if !isVisible(window), level > window.activity {
                window.activity = level
            }
        }
        requestRender()
    }

    /// Appends a line to a window, keeping the view still while the user reads history.
    func show(_ line: Line, in window: Window) {
        let previous = window.lines.last
        window.lines.append(line)
        guard window.scrollOffset > 0 else { return }
        window.unseenWhileScrolled += 1
        let rows = LineLayout.rows(for: line, width: max(10, window.layoutWidth), labeled: window.isMerged,
                                   casemapping: casemapping(for: line.source)).count
        window.scrollOffset += rows + (dayChange(before: line, after: previous) == nil ? 0 : 1)
    }

    nonisolated static func defaultActivity(kind: LineKind, highlight: Bool, own: Bool) -> Activity {
        if own { return .none }
        if highlight { return .highlight }
        switch kind {
        case .message, .action, .notice: return .messages
        case .notify, .highlightCopy: return .highlight
        default: return .events
        }
    }

    func defaultName(for id: BufferID) -> String {
        switch id {
        case .status: return "status"
        case .server(let s): return s
        case .channel(_, let n): return n
        case .query(_, let n): return n
        case .channelList(let s): return "list:\(s)"
        }
    }

    func casemapping(for id: BufferID) -> Casemapping {
        id.server.flatMap { servers[$0]?.casemapping } ?? .rfc1459
    }

    func info(_ id: BufferID, _ text: String, time: Date? = nil) {
        addLine(id, kind: .info, text: text, time: time)
    }

    func error(_ id: BufferID, _ text: String) {
        addLine(id, kind: .error, text: text)
    }

    /// Shows new log file failures in the status window. Showing one logs it too, which can
    /// fail for the status log; that failure is picked up by the same loop, once.
    func reportLogErrors() {
        guard !reportingLogErrors, let logger else { return }
        reportingLogErrors = true
        defer { reportingLogErrors = false }
        while let message = logger.nextError() {
            error(.status, message)
        }
    }

    // MARK: Context

    /// The buffer typed text goes to: the relay command's buffer, or the focused window's target.
    /// Nil once a relay command's buffer is closed (by its own /part, say), so that later
    /// output does not open it again.
    var currentTarget: BufferID? {
        if let commandContext { return buffers[commandContext.target] != nil ? commandContext.target : nil }
        return focusedWindow.activeTarget
    }

    /// The channel list the focused window shows, if it shows one.
    var focusedChannelList: ChannelListState? {
        guard case .channelList(let server)? = focusedWindow.activeTarget else { return nil }
        return servers[server]?.channelList
    }

    /// The server commands apply to: the relay command's, or the focused window's.
    var currentServer: ServerState? {
        if let commandContext {
            if let name = commandContext.target.server, let state = servers[name] { return state }
            return serverOrder.first.flatMap { servers[$0] }
        }
        if let server = currentTarget?.server, let state = servers[server] { return state }
        if let name = focusedWindow.server, let state = servers[name] { return state }
        for id in focusedWindow.buffers { if let s = id.server, let state = servers[s] { return state } }
        return serverOrder.first.flatMap { servers[$0] }
    }

    /// How long replies to a relay front-end's command keep going to its buffer.
    static let frontEndReplyWindow: TimeInterval = 60

    /// Where replies to commands (WHOIS, errors) go for `server`: the buffer the command came
    /// from. Replies arrive after the command has run, so a relay front-end's buffer is
    /// remembered per server until the TUI sends a command there.
    func replyBuffer(for server: ServerState) -> BufferID {
        if commandContext == nil, let replies = server.frontEndReplies {
            if replies.until > environment.now(), buffers[replies.target] != nil { return replies.target }
            server.frontEndReplies = nil
        }
        if let target = currentTarget, target.server == server.name { return target }
        return .server(server.name)
    }

    /// Notes who sent a command to `server`, for `replyBuffer(for:)`.
    func noteCommandSent(to server: ServerState) {
        if isFrontEndCommand, let context = commandContext {
            let target = context.target.server == server.name && buffers[context.target] != nil
                ? context.target : BufferID.server(server.name)
            server.frontEndReplies = (target, environment.now().addingTimeInterval(Self.frontEndReplyWindow))
        } else if runningTerminalInput {
            server.frontEndReplies = nil
        }
    }

    // MARK: Connections

    func connect(_ server: ServerState) {
        if server.connection == nil {
            do {
                let settings = try connectionSettings(for: server)
                let connection = environment.makeConnection(settings)
                server.connection = connection
                server.eventTask = Task { [weak self] in
                    for await event in connection.events {
                        self?.handle(event, server: server.name)
                    }
                }
            } catch {
                self.error(.server(server.name), "Cannot connect to \(server.name): \(error)")
                return
            }
        } else {
            do {
                server.connection?.update(settings: try connectionSettings(for: server))
            } catch {
                self.error(.server(server.name), "\(error); trying with the settings \(server.name) had")
            }
        }
        server.userRequestedDisconnect = false
        server.status = .connecting
        server.connection?.connect()
    }

    func connectionSettings(for server: ServerState) throws -> ConnectionSettings {
        let identity = config.resolvedIdentity(for: server.config)
        var sasl: SASLConfiguration?
        if let saslConfig = server.config.sasl {
            switch saslConfig.mechanism {
            case .plain:
                let password = try saslConfig.password?.resolve() ?? ""
                sasl = SASLConfiguration(mechanism: .plain(username: saslConfig.username ?? identity.nick, password: password),
                                         required: saslConfig.required)
            case .external:
                sasl = SASLConfiguration(mechanism: .external, required: saslConfig.required)
            }
        }
        let session = SessionConfiguration(
            nick: identity.nick, alternateNicks: identity.alternateNicks, user: identity.user,
            realname: identity.realname, password: try server.config.password?.resolve(), sasl: sasl
        )
        var settings = ConnectionSettings(
            host: server.config.host, port: server.config.port, useTLS: server.config.tls,
            verifyCertificate: server.config.tlsVerify,
            clientCertificatePath: server.config.tlsClientCertificate.map(Config.expandPath),
            clientKeyPath: server.config.tlsClientKey.map(Config.expandPath),
            session: session
        )
        settings.reconnect = server.config.reconnect
        return settings
    }

    func disconnect(_ server: ServerState, message: String?) {
        server.userRequestedDisconnect = true
        server.connection?.disconnect(quitMessage: message ?? server.config.quitMessage ?? config.quitMessage)
    }

    /// Sends a message on `server` if it is connected; otherwise says so and returns false. A WHO
    /// or WHOIS is noted as the user's own unless `noting` is false.
    @discardableResult
    func send(_ server: ServerState, _ message: IRCMessage, noting: Bool = true) -> Bool {
        guard let connection = server.connection, server.status == .connected || server.status == .registering else {
            error(replyBuffer(for: server), "Not connected to \(server.name)")
            return false
        }
        noteCommandSent(to: server)
        switch message.command {
        case "JOIN": server.noteJoinSent(message)
        case "AWAY": server.awayMessage = message.param(0).flatMap { $0.isEmpty ? nil : $0 }
        case "WHO", "WHOIS": if noting { noteQuery(message, server) }
        default: break
        }
        connection.send(message)
        return true
    }
}

/// The version that `--version`, the status bar and CTCP VERSION report. Bump it for each release.
public let swircVersion = "0.5.0"
