import Foundation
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
public final class InputReader: Sendable {
    public let chunks: AsyncStream<[UInt8]>

    public init(escapeTimeoutMilliseconds: Int32 = 25) {
        let (stream, continuation) = AsyncStream.makeStream(of: [UInt8].self, bufferingPolicy: .unbounded)
        self.chunks = stream
        let thread = Thread {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, -1)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    break
                }
                if n == 0 { break }
                var chunk = Array(buffer[0..<n])
                // A trailing ESC may be the first byte of a sequence that has not arrived yet.
                while chunk.last == 0x1B {
                    var more = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    guard poll(&more, 1, escapeTimeoutMilliseconds) > 0 else { break }
                    let m = read(STDIN_FILENO, &buffer, buffer.count)
                    guard m > 0 else { break }
                    chunk.append(contentsOf: buffer[0..<m])
                }
                continuation.yield(chunk)
            }
            continuation.finish()
        }
        thread.name = "swirc-input"
        thread.start()
    }
}
