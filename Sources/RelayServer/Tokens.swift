import Foundation

enum RelayTokens {
    /// Compares two tokens without the time taken saying where they differ. It may show that
    /// the lengths differ, which is no secret.
    static func matches(_ given: String, _ expected: String) -> Bool {
        let a = Array(given.utf8), b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// A new random token: 32 bytes from the system's secure generator, base64url without padding.
    static func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension RelaySettings {
    /// The token stored in `path` for a relay with none in its config, created with mode 0600
    /// in a 0700 directory when missing. Returns the token and whether it was just made.
    public static func generatedToken(at path: String) throws -> (token: String, created: Bool) {
        let manager = FileManager.default
        if let data = manager.contents(atPath: path) {
            // A file others can read is made private before its token is used.
            if let mode = (try? manager.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber,
               mode.intValue & 0o077 != 0 {
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
            let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.utf8.count >= minimumTokenLength else {
                throw RelayError("the token in \(path) is shorter than \(minimumTokenLength) characters; delete the file and swirc makes a new one")
            }
            return (token, false)
        }
        let directory = (path as NSString).deletingLastPathComponent
        try manager.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let token = RelayTokens.generate()
        // The directory may already exist and be readable by others, so the file is made
        // private while it is still empty, and only then gets the token.
        guard manager.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
            throw RelayError("cannot write \(path)")
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.write(contentsOf: Data((token + "\n").utf8))
        return (token, true)
    }

    /// The shortest token a relay accepts, from any source.
    public static let minimumTokenLength = 16
}

/// A relay failure with a message for the status window.
public struct RelayError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}
