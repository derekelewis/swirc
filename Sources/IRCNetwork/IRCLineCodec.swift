import IRCProtocol
import NIOCore

/// Splits the inbound byte stream into IRC lines and parses them.
///
/// Lines are decoded as UTF-8 and fall back to Latin-1 when the bytes are not valid UTF-8,
/// which keeps older networks readable. Lines longer than `maximumLineLength` are dropped.
public struct IRCLineDecoder: ByteToMessageDecoder, Sendable {
    public typealias InboundOut = IRCMessage

    /// IRCv3 allows 8191 bytes of tags plus 512 bytes of message.
    public let maximumLineLength: Int
    private var discarding = false

    public init(maximumLineLength: Int = 16_384) {
        self.maximumLineLength = maximumLineLength
    }

    public mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard let newline = buffer.readableBytesView.firstIndex(of: UInt8(ascii: "\n")) else {
            if buffer.readableBytes > maximumLineLength {
                // Too long: throw the partial line away and skip to the next newline.
                buffer.moveReaderIndex(forwardBy: buffer.readableBytes)
                discarding = true
            }
            return .needMoreData
        }
        let length = newline - buffer.readerIndex
        let lineBytes = buffer.readBytes(length: length) ?? []
        buffer.moveReaderIndex(forwardBy: 1) // the newline

        if discarding {
            discarding = false
            return .continue
        }
        if let message = Self.parse(lineBytes) {
            context.fireChannelRead(wrapInboundOut(message))
        }
        return .continue
    }

    public mutating func decodeLast(context: ChannelHandlerContext, buffer: inout ByteBuffer, seenEOF: Bool) throws -> DecodingState {
        while try decode(context: context, buffer: &buffer) == .continue {}
        // A final line without a newline is still delivered.
        if buffer.readableBytes > 0, !discarding, let bytes = buffer.readBytes(length: buffer.readableBytes),
           let message = Self.parse(bytes) {
            context.fireChannelRead(wrapInboundOut(message))
        }
        return .needMoreData
    }

    static func parse(_ bytes: [UInt8]) -> IRCMessage? {
        var slice = bytes[...]
        while let last = slice.last, last == UInt8(ascii: "\r") || last == UInt8(ascii: "\n") { slice = slice.dropLast() }
        guard !slice.isEmpty else { return nil }
        let text = decodeText(slice)
        return IRCMessage(parsing: text)
    }

    /// UTF-8 when valid, otherwise ISO-8859-1.
    public static func decodeText(_ bytes: ArraySlice<UInt8>) -> String {
        // String(validating:as:) needs macOS 15. String(decoding:as:) repairs bad input
        // with U+FFFD, so the line was valid UTF-8 only if its bytes survive the round trip.
        let text = String(decoding: bytes, as: UTF8.self)
        if text.utf8.elementsEqual(bytes) { return text }
        var scalars = String.UnicodeScalarView()
        for byte in bytes { scalars.append(Unicode.Scalar(byte)) }
        return String(scalars)
    }
}

/// Serializes outbound messages and appends CR LF.
public struct IRCLineEncoder: MessageToByteEncoder, Sendable {
    public typealias OutboundIn = IRCMessage

    public init() {}

    public func encode(data: IRCMessage, out: inout ByteBuffer) throws {
        out.writeString(data.serialized)
        out.writeBytes([UInt8(ascii: "\r"), UInt8(ascii: "\n")])
    }
}
