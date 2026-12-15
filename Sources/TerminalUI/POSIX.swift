#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The libc calls the terminal code needs that take pointers, behind safe signatures.
///
/// This is the only place in TerminalUI that hands libc a pointer. Each wrapper passes the address
/// of its own local, or of a span it was given, for the length of one call, so nothing outlives
/// the call and callers stay in safe Swift. Nothing here allocates or locks, so the wrappers are
/// safe to call from a signal handler.
enum POSIX {
    /// Writes all of `bytes` to `fd`, retrying after interrupted and partial writes.
    /// Returns false on any other error, with `errno` set.
    @discardableResult
    static func writeAll(_ fd: Int32, _ bytes: Span<UInt8>) -> Bool {
        var rest = bytes
        while !rest.isEmpty {
            // write(2) reads at most `count` bytes, all inside `rest`.
            let n = rest.withUnsafeBytes { unsafe write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return false
            }
            // Bounds-checked: a count larger than what was asked for traps instead of overrunning.
            rest = rest.extracting(droppingFirst: n)
        }
        return true
    }

    /// Reads up to `buffer.count` bytes into the start of `buffer`. Returns read(2)'s result:
    /// the number of bytes read, 0 at end of file, or -1 with `errno` set.
    static func readSome(_ fd: Int32, into buffer: inout [UInt8]) -> Int {
        // read(2) writes at most `count` bytes, all inside the array's storage.
        buffer.withUnsafeMutableBytes { unsafe read(fd, $0.baseAddress, $0.count) }
    }

    /// Waits up to `timeoutMilliseconds` (-1: forever) for `fd` to become readable. Returns
    /// poll(2)'s result: above 0 when readable, 0 on timeout, -1 with `errno` set.
    static func waitReadable(_ fd: Int32, timeoutMilliseconds: Int32) -> Int32 {
        var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return unsafe poll(&request, 1, timeoutMilliseconds)
    }

    /// The terminal settings of `fd`, or nil with `errno` set.
    static func terminalAttributes(_ fd: Int32) -> termios? {
        var state = termios()
        return unsafe tcgetattr(fd, &state) == 0 ? state : nil
    }

    /// Applies `state` to `fd` once pending output is written, discarding unread input.
    /// Returns false with `errno` set on failure.
    @discardableResult
    static func setTerminalAttributes(_ fd: Int32, _ state: termios) -> Bool {
        var state = state
        return unsafe tcsetattr(fd, TCSAFLUSH, &state) == 0
    }

    /// `state` switched to raw mode, still delivering input as soon as a byte arrives.
    static func rawMode(from state: termios) -> termios {
        var raw = state
        unsafe cfmakeraw(&raw)
        // c_cc is a C array of NCCS bytes, a tuple in Swift; VMIN and VTIME are indexes below NCCS.
        withUnsafeMutableBytes(of: &raw.c_cc) { cc in
            unsafe cc[Int(VMIN)] = 1
            unsafe cc[Int(VTIME)] = 0
        }
        return raw
    }

    /// The size of the terminal on `fd`, or nil with `errno` set.
    static func windowSize(_ fd: Int32) -> winsize? {
        var size = winsize()
        return unsafe ioctl(fd, UInt(TIOCGWINSZ), &size) == 0 ? size : nil
    }
}
