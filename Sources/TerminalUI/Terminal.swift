#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// Escape sequences that put the terminal into and out of full-screen application mode.
public enum TerminalModes {
    /// Alternate screen, bracketed paste, SGR mouse with wheel, focus reporting, hidden cursor.
    public static let enter = "\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[?1004h\u{1B}[?25l\u{1B}[H\u{1B}[2J"
    public static let leave = "\u{1B}[?1004l\u{1B}[?1006l\u{1B}[?1000l\u{1B}[?2004l\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l"
}

// State the crash handlers need; signal handlers cannot capture context.

/// The settings to restore. Written once by `Terminal.start()`, before any handler that reads it
/// is installed, and never again, so the unsynchronized reads in handlers are fine.
nonisolated(unsafe) private var savedTerminalState: termios?
/// True while the terminal is in full-screen mode. Lock-free, so a signal handler may use it.
private let fullscreenActive = Atomic<Bool>(false)
private let leaveBytes: [UInt8] = Array(TerminalModes.leave.utf8)

/// Restores the terminal from inside a signal handler or exit handler (async-signal-safe calls only).
private func emergencyRestore() {
    if fullscreenActive.exchange(false, ordering: .sequentiallyConsistent) {
        POSIX.writeAll(STDOUT_FILENO, leaveBytes.span)
    }
    if let state = unsafe savedTerminalState {
        POSIX.setTerminalAttributes(STDIN_FILENO, state)
    }
}

/// The controlling terminal: raw mode, size and output.
public final class Terminal {
    public enum TerminalError: Error, CustomStringConvertible {
        case notATerminal
        case system(String)

        public var description: String {
            switch self {
            case .notATerminal: return "standard input is not a terminal"
            case .system(let message): return message
            }
        }
    }

    public init() {}

    public static var isInteractive: Bool {
        isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
    }

    /// Switches the terminal to raw mode and full-screen mode. Restored by `restore()`,
    /// at exit, and on fatal signals.
    public func start() throws {
        guard Terminal.isInteractive else { throw TerminalError.notATerminal }
        guard let state = POSIX.terminalAttributes(STDIN_FILENO) else {
            throw TerminalError.system("tcgetattr failed: errno \(errno)")
        }
        // The only write, and it happens before the handlers that read it are installed.
        if unsafe savedTerminalState == nil { unsafe savedTerminalState = state }
        // Globals are created on first use; create these now rather than inside a signal handler.
        _ = leaveBytes.count
        _ = fullscreenActive.load(ordering: .sequentiallyConsistent)
        try enableRawMode()
        Terminal.installExitHandlers()
        write(TerminalModes.enter)
        fullscreenActive.store(true, ordering: .sequentiallyConsistent)
    }

    /// Re-enters raw and full-screen mode, for example after the process resumes from Ctrl-Z.
    public func resume() throws {
        try enableRawMode()
        write(TerminalModes.enter)
        fullscreenActive.store(true, ordering: .sequentiallyConsistent)
    }

    private func enableRawMode() throws {
        guard let saved = unsafe savedTerminalState else { return }
        // Keep output post-processing off (we position everything explicitly) but read byte by byte.
        guard POSIX.setTerminalAttributes(STDIN_FILENO, POSIX.rawMode(from: saved)) else {
            throw TerminalError.system("tcsetattr failed: errno \(errno)")
        }
    }

    /// Leaves full-screen mode and restores the original terminal settings.
    public func restore() {
        emergencyRestore()
    }

    /// Rows and columns; falls back to 24x80.
    public func size() -> (rows: Int, columns: Int) {
        if let size = POSIX.windowSize(STDOUT_FILENO), size.ws_row > 0, size.ws_col > 0 {
            return (Int(size.ws_row), Int(size.ws_col))
        }
        return (24, 80)
    }

    /// Writes all of `text` to standard output.
    public func write(_ text: String) {
        let bytes = Array(text.utf8)
        POSIX.writeAll(STDOUT_FILENO, bytes.span)
    }

    private static let handlersInstalled = Atomic<Bool>(false)

    private static func installExitHandlers() {
        guard !handlersInstalled.exchange(true, ordering: .sequentiallyConsistent) else { return }
        atexit { emergencyRestore() }
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP] {
            signal(sig) { received in
                emergencyRestore()
                signal(received, SIG_DFL)
                raise(received)
            }
        }
    }
}
