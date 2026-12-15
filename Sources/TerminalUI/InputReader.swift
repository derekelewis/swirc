import Foundation
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Reads standard input on a dedicated thread and delivers raw byte chunks.
///
/// When a chunk ends in a lone ESC the reader waits briefly for more bytes, so the Esc key can
/// be told apart from the start of an escape sequence or an Alt combination.
///
/// When a chunk could be the start of a paste (a line break or a run of text, rather than one
/// key), the reader keeps reading for as long as more bytes follow within the burst window, and
/// delivers everything as one chunk. That lets a paste be recognised in terminals that do not
/// mark pastes with bracketed paste mode: see `PasteDetector`.
public final class InputReader: Sendable {
    public let chunks: AsyncStream<[UInt8]>
    private let burstWindow: Atomic<Int32>

    /// The most bytes one burst collects; a longer paste arrives as several chunks.
    static let maxBurstBytes = 1 << 20

    /// - Parameters:
    ///   - fileDescriptor: where to read; standard input unless a test supplies a pipe.
    ///   - burstMilliseconds: how close together bytes must arrive to be delivered as one
    ///     burst (0: never wait for more). Can be changed later with `burstMilliseconds`.
    public init(fileDescriptor fd: Int32 = STDIN_FILENO, escapeTimeoutMilliseconds: Int32 = 25,
                burstMilliseconds: Int32 = 0) {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self, bufferingPolicy: .unbounded)
        self.chunks = stream
        self.burstWindow = Atomic(max(0, burstMilliseconds))
        let thread = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let ready = POSIX.waitReadable(fd, timeoutMilliseconds: -1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                let n = POSIX.readSome(fd, into: &buffer)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    break
                }
                if n == 0 { break }
                var chunk = Array(buffer[0..<n])
                // A trailing ESC may be the first byte of a sequence that has not arrived yet.
                while chunk.last == 0x1B, Self.readMore(fd, into: &chunk, buffer: &buffer, waiting: escapeTimeoutMilliseconds) {}
                // Possibly a paste: collect the rest of it while it keeps coming.
                let window = burstWindow.load(ordering: .relaxed)
                if window > 0, Self.mayStartPaste(chunk, filledBuffer: n == buffer.count) {
                    while chunk.count < Self.maxBurstBytes, Self.readMore(fd, into: &chunk, buffer: &buffer, waiting: window) {}
                    while chunk.last == 0x1B, Self.readMore(fd, into: &chunk, buffer: &buffer, waiting: escapeTimeoutMilliseconds) {}
                }
                continuation.yield(chunk)
            }
            continuation.finish()
        }
        thread.name = "swirc-input"
        thread.start()
    }

    /// How close together, in milliseconds, bytes must arrive to be delivered as one burst.
    /// 0 delivers each read as it comes.
    public var burstMilliseconds: Int32 {
        get { burstWindow.load(ordering: .relaxed) }
        set { burstWindow.store(max(0, newValue), ordering: .relaxed) }
    }

    /// Whether `chunk` could be the start of a paste rather than a single key: more than one
    /// byte with a line break in it, a read that filled the whole buffer, or a run of text
    /// without escape sequences that is longer than any one key sends.
    static func mayStartPaste(_ chunk: [UInt8], filledBuffer: Bool) -> Bool {
        guard chunk.count > 1 else { return false }
        if filledBuffer || chunk.contains(0x0D) || chunk.contains(0x0A) { return true }
        // Escape sequences (arrows, mouse wheel reports) are left alone so they are not delayed.
        return chunk.count >= 16 && !chunk.contains(0x1B)
    }

    /// Appends whatever arrives on `fd` within `timeout` milliseconds to `chunk`. False when
    /// nothing arrived in time, or the input ended or failed.
    private static func readMore(_ fd: Int32, into chunk: inout [UInt8], buffer: inout [UInt8], waiting timeout: Int32) -> Bool {
        guard POSIX.waitReadable(fd, timeoutMilliseconds: timeout) > 0 else { return false }
        let m = POSIX.readSome(fd, into: &buffer)
        guard m > 0 else { return false }
        chunk.append(contentsOf: buffer[0..<m])
        return true
    }
}
