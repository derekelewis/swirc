#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Escape sequences that put the terminal into and out of full-screen application mode.
public enum TerminalModes {
    /// Alternate screen, bracketed paste, SGR mouse with wheel, focus reporting, hidden cursor.
    public static let enter = "\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?1000h\u{1B}[?1006h\u{1B}[?1004h\u{1B}[?25l\u{1B}[H\u{1B}[2J"
    public static let leave = "\u{1B}[?1004l\u{1B}[?1006l\u{1B}[?1000l\u{1B}[?2004l\u{1B}[0m\u{1B}[?25h\u{1B}[?1049l"
}

// State the crash handlers need; signal handlers cannot capture context.
nonisolated(unsafe) private var savedTerminalState: termios?
nonisolated(unsafe) private var fullscreenActive = false
nonisolated(unsafe) private var leaveBytes: [UInt8] = Array(TerminalModes.leave.utf8)

/// Restores the terminal from inside a signal handler or exit handler (async-signal-safe calls only).
private func emergencyRestore() {
    if fullscreenActive {
        leaveBytes.withUnsafeBytes { buffer in
            _ = write(STDOUT_FILENO, buffer.baseAddress, buffer.count)
        }
        fullscreenActive = false
    }
    if var state = savedTerminalState {
        _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &state)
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
        var state = termios()
        guard tcgetattr(STDIN_FILENO, &state) == 0 else {
            throw TerminalError.system("tcgetattr failed: errno \(errno)")
        }
        if savedTerminalState == nil { savedTerminalState = state }
        try enableRawMode()
        Terminal.installExitHandlers()
        write(TerminalModes.enter)
        fullscreenActive = true
    }

    /// Re-enters raw and full-screen mode, for example after the process resumes from Ctrl-Z.
    public func resume() throws {
        try enableRawMode()
        write(TerminalModes.enter)
        fullscreenActive = true
    }

    private func enableRawMode() throws {
        guard var raw = savedTerminalState else { return }
        cfmakeraw(&raw)
        // Keep output post-processing off (we position everything explicitly) but read byte by byte.
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            cc[Int(VMIN)] = 1
            cc[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else {
            throw TerminalError.system("tcsetattr failed: errno \(errno)")
        }
    }

    /// Leaves full-screen mode and restores the original terminal settings.
    public func restore() {
        emergencyRestore()
    }

    /// Rows and columns; falls back to 24x80.
    public func size() -> (rows: Int, columns: Int) {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &ws) == 0, ws.ws_row > 0, ws.ws_col > 0 {
            return (Int(ws.ws_row), Int(ws.ws_col))
        }
        return (24, 80)
    }

    /// Writes all of `text` to standard output.
    public func write(_ text: String) {
        var bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeMutableBytes { buffer in
                Glibc_or_Darwin_write(STDOUT_FILENO, buffer.baseAddress! + offset, buffer.count - offset)
            }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            offset += n
        }
    }

    nonisolated(unsafe) private static var handlersInstalled = false

    private static func installExitHandlers() {
        guard !handlersInstalled else { return }
        handlersInstalled = true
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

@inline(__always)
private func Glibc_or_Darwin_write(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
