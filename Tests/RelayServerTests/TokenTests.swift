import Foundation
@testable import RelayServer
import Testing

@Suite struct TokenTests {
    @Test func tokensMatchOnlyThemselves() {
        let token = "0123456789abcdef0123"
        #expect(RelayTokens.matches(token, token))
        #expect(!RelayTokens.matches(token, token + "x"))
        #expect(!RelayTokens.matches(String(token.dropLast()), token))
        #expect(!RelayTokens.matches("", token))
        #expect(!RelayTokens.matches(token.uppercased(), token))
        #expect(!RelayTokens.matches("1123456789abcdef0123", token))
        #expect(!RelayTokens.matches("0123456789abcdef0124", token))
        // Two differences that would cancel out if the bytes were summed or XORed together.
        #expect(!RelayTokens.matches("1023456789abcdef0123", token))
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
