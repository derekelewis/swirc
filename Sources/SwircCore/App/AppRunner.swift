import Dispatch
import Foundation
import TerminalUI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Runs the full-screen client: terminal setup, input, signals, drawing and shutdown.
@MainActor
public final class AppRunner {
    private let terminal = Terminal()
    private let renderer = Renderer()
    private var client: Client?
    private var renderScheduled = false
    private var signalSources: [DispatchSourceSignal] = []
    private var quitContinuation: CheckedContinuation<Int32, Never>?
    private var pendingExit: Int32?
    private var lastMinute = ""

    public init() {}

    /// Runs until the user quits; returns the exit code. `configPath` is the file /reload reads.
    public func run(config: Config, configPath: String? = nil, autoconnect: Bool = true) async throws -> Int32 {
        var environment = ClientEnvironment()
        environment.configPath = configPath
        environment.writeToTerminal = { [unowned self] text in self.terminal.write(text) }
        environment.requestRender = { [unowned self] in self.scheduleRender() }
        environment.invalidateScreen = { [unowned self] in
            self.renderer.invalidate()
            self.renderNow()
        }
        environment.quit = { [unowned self] code in self.finish(code) }
        environment.suspend = { [unowned self] in self.suspend() }

        try terminal.start()
        let client = Client(config: config, environment: environment)
        self.client = client
        installSignalHandlers()
        client.start(autoconnect: autoconnect)
        renderNow()

        let reader = InputReader(burstMilliseconds: Int32(config.ui.pasteDetectMilliseconds))
        let inputTask = Task { @MainActor [unowned self] in
            var decoder = KeyDecoder()
            for await chunk in reader.chunks {
                client.handleInput(burst: decoder.feed(chunk))
                // Follow /reload.
                reader.burstMilliseconds = Int32(client.config.ui.pasteDetectMilliseconds)
            }
            // The stream ends when standard input closes, or when run() cancels this task on its way out.
            if !Task.isCancelled { self.finish(0) }
        }
        let clockTask = Task { @MainActor [unowned self] in
            while true {
                do { try await Task.sleep(for: .seconds(1)) } catch { return } // cancelled by run()
                // Redraw when the clock or a reconnect countdown changes.
                let minute = Client.formatTime(Date(), format: "%H:%M")
                if minute != self.lastMinute || client.hasCountdown {
                    self.lastMinute = minute
                    self.scheduleRender()
                }
            }
        }

        // Every way out of run() says goodbye to the servers and leaves the terminal usable.
        defer {
            clockTask.cancel()
            inputTask.cancel()
            // Both hold unowned references to self: let them finish before run() returns.
            await clockTask.value
            await inputTask.value
            renderNow()
            await client.shutdown(message: client.quitMessage)
            for source in signalSources { source.cancel() }
            terminal.restore()
        }

        if let pendingExit { return pendingExit }
        return await withCheckedContinuation { quitContinuation = $0 }
    }

    private func finish(_ code: Int32) {
        if let continuation = quitContinuation {
            quitContinuation = nil
            continuation.resume(returning: code)
        } else if pendingExit == nil {
            pendingExit = code
        }
    }

    // MARK: Drawing

    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        Task { @MainActor [weak self] in
            // Coalesce bursts (a netsplit, a long /LIST) into one frame.
            try? await Task.sleep(for: .milliseconds(10))
            guard let self else { return }
            self.renderScheduled = false
            self.renderNow()
        }
    }

    private func renderNow() {
        guard let client else { return }
        let size = terminal.size()
        var grid = Grid(width: size.columns, height: size.rows)
        let cursor = client.draw(into: &grid)
        terminal.write(renderer.render(grid, cursor: cursor))
    }

    // MARK: Signals and suspend

    private func installSignalHandlers() {
        let handlers: [(Int32, @MainActor (AppRunner) -> Void)] = [
            (SIGWINCH, { runner in
                runner.renderer.invalidate()
                runner.renderNow()
            }),
            (SIGTERM, { $0.finish(0) }),
            (SIGHUP, { $0.finish(0) }),
            (SIGINT, { $0.finish(0) }),
            (SIGCONT, { runner in
                // Resumed by the shell after a stop we did not start (kill -STOP).
                try? runner.terminal.resume()
                runner.renderer.invalidate()
                runner.renderNow()
            }),
        ]
        for (number, action) in handlers {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self)
                }
            }
            source.resume()
            signalSources.append(source)
        }
        // A broken pipe on a server socket must not kill the client.
        signal(SIGPIPE, SIG_IGN)
    }

    private func suspend() {
        terminal.restore()
        // Stop until the shell resumes us with SIGCONT. The main actor may run on a dispatch
        // thread that blocks job-control signals, so unblock SIGTSTP here for the raise.
        // Each call gets the address of a local sigset_t for that call only.
        var stopSignal = sigset_t()
        unsafe sigemptyset(&stopSignal)
        unsafe sigaddset(&stopSignal, SIGTSTP)
        var previousMask = sigset_t()
        unsafe pthread_sigmask(SIG_UNBLOCK, &stopSignal, &previousMask)
        raise(SIGTSTP)
        unsafe pthread_sigmask(SIG_SETMASK, &previousMask, nil)
        try? terminal.resume()
        renderer.invalidate()
        renderNow()
    }
}

extension Client {
    /// True while a server is counting down to a reconnect (the bars show seconds).
    var hasCountdown: Bool {
        servers.values.contains { if case .waitingToReconnect = $0.status { return true } else { return false } }
    }
}
