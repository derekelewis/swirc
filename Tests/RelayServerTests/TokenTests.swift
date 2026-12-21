import Foundation
@testable import RelayServer
import Testing

@Suite struct TokenTests {
    func hex(_ bytes: [UInt8]) -> String {
        bytes.map { byte in
            let text = String(byte, radix: 16)
            return text.count == 1 ? "0" + text : text
        }.joined()
    }

    /// FIPS 180-4 examples, plus lengths on each side of the padding boundary.
    @Test func sha256MatchesKnownDigests() {
        let vectors: [(String, String)] = [
            ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
            (String(repeating: "a", count: 55), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"),
            (String(repeating: "a", count: 56), "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"),
            (String(repeating: "a", count: 63), "7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34"),
            (String(repeating: "a", count: 64), "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"),
            (String(repeating: "a", count: 119), "31eba51c313a5c08226adf18d4a359cfdfd8d2e816b13f4af952f7ea6584dcfb"),
            ("héllo ✓", "5657cdef8a85a584e0e961e6f8247cf5d3f8ed21496ed6fdbcfd43a761e94245"),
        ]
        for (message, digest) in vectors {
            #expect(hex(SHA256.hash(Array(message.utf8))) == digest, "\(message.prefix(20))")
        }
    }

    @Test func tokensMatchOnlyThemselves() {
        let token = "0123456789abcdef0123"
        #expect(RelayTokens.matches(token, token))
        #expect(!RelayTokens.matches(token, token + "x"))
        #expect(!RelayTokens.matches(String(token.dropLast()), token))
        #expect(!RelayTokens.matches("", token))
        #expect(!RelayTokens.matches(token.uppercased(), token))
    }

    @Test func generatedTokensAreLongAndURLSafe() {
        let first = RelayTokens.generate()
        let second = RelayTokens.generate()
        #expect(first.count == 43)
        #expect(first != second)
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(first.allSatisfy { alphabet.contains($0) })
    }

    @Test func tokenFilesAreMadeOnceAndKeptPrivate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-token-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/state/relay-local.token"

        let made = try RelaySettings.generatedToken(at: path)
        #expect(made.created)
        #expect(made.token.count == 43)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: directory + "/state")
        #expect((folder[.posixPermissions] as? NSNumber)?.intValue == 0o700)

        let again = try RelaySettings.generatedToken(at: path)
        #expect(again.token == made.token)
        #expect(!again.created)

        // A token the user wrote in by hand is used as it is, without its newline.
        try Data("my-own-token-0123456789\n".utf8).write(to: URL(fileURLWithPath: path))
        #expect(try RelaySettings.generatedToken(at: path).token == "my-own-token-0123456789")

        // A file others can read is made private before it is used.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        _ = try RelaySettings.generatedToken(at: path)
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        try Data("\n".utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: RelayError.self) { try RelaySettings.generatedToken(at: path) }
        try Data("too-short\n".utf8).write(to: URL(fileURLWithPath: path))
        #expect(throws: RelayError.self) { try RelaySettings.generatedToken(at: path) }
    }
}
