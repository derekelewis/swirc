import NIOHTTP1
@testable import RelayServer
import Testing

@Suite struct SettingsTests {
    @Test func addressesParse() {
        #expect(RelayAddress(parsing: "127.0.0.1:9440")?.description == "127.0.0.1:9440")
        #expect(RelayAddress(parsing: "localhost:9440")?.host == "127.0.0.1")
        #expect(RelayAddress(parsing: "[::1]:9440")?.description == "[::1]:9440")
        #expect(RelayAddress(parsing: "[fe80::1:2]:1")?.port == 1)
        #expect(RelayAddress(parsing: "192.168.1.10:65535")?.port == 65535)
        let invalid = [
            "", "9440", "127.0.0.1", "127.0.0.1:", "127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:-1", "127.0.0.1:94a0",
            "256.0.0.1:9440", "1.2.3:9440", "01.2.3.4:9440", "example.net:9440", "::1:9440", "[::1]9440", "[::1]:",
            "[127.0.0.1]:9440", "[1::2::3]:9440", "[1:2:3:4:5:6:7:8:9]:9440", "[::1%lo0]:9440", "127.0.0.1:９４４０",
        ]
        for text in invalid {
            #expect(RelayAddress(parsing: text) == nil, "\(text)")
        }
    }

    @Test func loopbackWildcardsAndClashes() {
        func address(_ text: String) -> RelayAddress { RelayAddress(parsing: text)! }
        #expect(address("127.0.0.1:1").isLoopback)
        #expect(address("127.9.8.7:1").isLoopback)
        #expect(address("[::1]:1").isLoopback)
        #expect(address("[0:0:0:0:0:0:0:1]:1").isLoopback)
        #expect(!address("192.168.1.10:1").isLoopback)
        #expect(!address("0.0.0.0:1").isLoopback)
        #expect(!address("[::]:1").isLoopback)
        #expect(address("0.0.0.0:1").isWildcard)
        #expect(address("[::]:1").isWildcard)
        #expect(!address("127.0.0.1:1").isWildcard)

        #expect(address("127.0.0.1:9440").clashes(with: address("127.0.0.1:9440")))
        #expect(!address("127.0.0.1:9440").clashes(with: address("127.0.0.1:9441")))
        #expect(!address("127.0.0.1:9440").clashes(with: address("192.168.1.10:9440")))
        #expect(address("0.0.0.0:9440").clashes(with: address("192.168.1.10:9440")))
        #expect(address("[::1]:9440").clashes(with: address("[::]:9440")))
    }

    @Test func scopesAreOrdered() {
        #expect(RelayScope.notify < .read)
        #expect(RelayScope.read < .full)
        #expect(RelayScope.allCases.sorted() == [.notify, .read, .full])
        #expect(RelaySession.requiredScope["input"] == .full)
        #expect(RelaySession.requiredScope["history"] == .read)
        #expect(RelaySession.requiredScope["read.mark"] == .read)
        #expect(RelaySession.requiredScope["sync"] == .notify)
        #expect(RelaySession.requiredScope["ping"] == nil)
    }

    @Test func originsAreCheckedBeforeTheUpgrade() {
        func head(_ origin: String?) -> HTTPRequestHead {
            var headers = HTTPHeaders([("Host", "localhost"), ("Sec-WebSocket-Protocol", "swirc.v1")])
            if let origin { headers.add(name: "Origin", value: origin) }
            return HTTPRequestHead(version: .http1_1, method: .GET, uri: "/relay", headers: headers)
        }
        let allowed = [RelaySettings.normalizedOrigin("https://IRC.example.net/")]
        #expect(allowed == ["https://irc.example.net"])
        #expect(RelayServer.refusal(for: head(nil), allowedOrigins: []) == nil)
        #expect(RelayServer.refusal(for: head("https://irc.example.net"), allowedOrigins: allowed) == nil)
        #expect(RelayServer.refusal(for: head("HTTPS://irc.example.net"), allowedOrigins: allowed) == nil)
        #expect(RelayServer.refusal(for: head("https://irc.example.net"), allowedOrigins: [])?.status == .forbidden)
        #expect(RelayServer.refusal(for: head("https://evil.example"), allowedOrigins: allowed)?.status == .forbidden)
        #expect(RelayServer.refusal(for: head("null"), allowedOrigins: allowed)?.status == .forbidden)
        #expect(RelayServer.upgradeHeaders(for: head("https://evil.example"), allowedOrigins: allowed) == nil)
    }

    @Test func listenerChangesNeedARestart() {
        let base = RelaySettings(name: "r", socketPath: "/tmp/r.sock", tokens: [.init(name: "web", value: "0123456789abcdef")])
        var tokens = base
        tokens.tokens = []
        tokens.allowedOrigins = ["https://x.example"]
        tokens.maxClients = 2
        #expect(!base.needsRestart(for: tokens))
        var moved = base
        moved.socketPath = "/tmp/other.sock"
        #expect(base.needsRestart(for: moved))
        var tcp = base
        tcp.listen = [RelayAddress(parsing: "127.0.0.1:9440")!]
        #expect(base.needsRestart(for: tcp))
        var tls = tcp
        tls.tls = .init(certificate: "/c", key: "/k")
        #expect(tcp.needsRestart(for: tls))
    }
}
