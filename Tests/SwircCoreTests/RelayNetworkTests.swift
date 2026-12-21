import Foundation
import IRCTestServer
import NIOCore
import NIOPosix
import RelayProtocol
@testable import RelayServer
import Testing
@testable import SwircCore

/// Relays on TCP and TLS, origins, token scopes, the login limit and `/reload`.
@Suite(.serialized) @MainActor struct RelayNetworkTests {
    let a = BufferID.channel(server: "test", name: "#a")
    let token = "test-token-0123456789abcdef"

    func started(_ server: TestIRCServer, configure: (inout Config) -> Void = { _ in }) async -> Client {
        let (client, _) = makeClient(port: server.port, configure: configure)
        client.start()
        _ = await eventually { client.servers["test"]?.channel("#b")?.joined == true }
        return client
    }

    func socketPath(_ name: String = "r") -> (path: String, directory: String) {
        let directory = "/tmp/sr-" + UUID().uuidString.prefix(8).lowercased()
        return (directory + "/\(name).sock", directory)
    }

    /// A loopback port nothing listens on right now.
    func freePort() async throws -> Int {
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = probe.localAddress?.port ?? 0
        try await probe.close()
        return port
    }

    func startRelay(for client: Client, _ configure: (inout RelaySettings) -> Void) async throws -> RelayServer {
        var settings = RelaySettings(name: "net", socketPath: nil, tokens: [.init(name: "web", value: token)])
        settings.closeTimeout = .milliseconds(300)
        configure(&settings)
        let relay = RelayServer(settings: settings, host: client)
        try await relay.start()
        client.relayServers.append(relay)
        return relay
    }

    func auth(_ id: Int = 1, token: String? = nil) -> String {
        #"{"id":\#(id),"type":"auth","token":"\#(token ?? self.token)","client":{"name":"test-web","version":"1.0"}}"#
    }

    /// Writes the test certificate and key into `directory`.
    func tlsFiles(in directory: String) throws -> RelaySettings.TLSFiles {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let files = RelaySettings.TLSFiles(certificate: directory + "/relay.crt", key: directory + "/relay.key")
        try Data(TestCertificate.certificate.utf8).write(to: URL(fileURLWithPath: files.certificate))
        try Data(TestCertificate.key.utf8).write(to: URL(fileURLWithPath: files.key))
        return files
    }

    // MARK: Listeners

    @Test func tcpAndTLSListeners() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let plainPort = try await freePort()
        let plain = try await startRelay(for: client) { $0.listen = [RelayAddress(parsing: "127.0.0.1:\(plainPort)")!] }
        #expect(plain.listeners == ["ws://127.0.0.1:\(plainPort)"])
        let (web, hello) = try await RelayTestClient.attach(to: .tcp(host: "127.0.0.1", port: plainPort), token: token)
        defer { await web.close() }
        #expect(hello["relay"] == .string("net"))
        #expect(plain.clients.first?.peer.hasPrefix("127.0.0.1:") == true)

        let tlsPort = try await freePort()
        let files = try tlsFiles(in: directory)
        let secure = try await startRelay(for: client) {
            $0.name = "secure"
            $0.listen = [RelayAddress(parsing: "127.0.0.1:\(tlsPort)")!]
            $0.tls = files
        }
        #expect(secure.listeners == ["wss://127.0.0.1:\(tlsPort)"])
        let (encrypted, _) = try await RelayTestClient.attach(to: .tls(host: "127.0.0.1", port: tlsPort), token: token)
        defer { await encrypted.close() }
        web.send(#"{"id":3,"type":"ping"}"#)
        #expect(await web.response(to: 3)?["ok"] == .bool(true))
        encrypted.send(#"{"id":3,"type":"ping"}"#)
        #expect(await encrypted.response(to: 3)?["ok"] == .bool(true))
        // Plain WebSocket on the TLS port goes nowhere.
        await #expect(throws: (any Error).self) {
            _ = try await RelayTestClient.connect(to: .tcp(host: "127.0.0.1", port: tlsPort))
        }

        // A plain listener on an address others can reach is refused before it opens.
        let open = RelayServer(settings: RelaySettings(name: "open", socketPath: nil, listen: [RelayAddress(parsing: "0.0.0.0:\(try await freePort())")!],
                                                       tokens: [.init(name: "web", value: token)]), host: client)
        await #expect(throws: RelayError.self) { try await open.start() }

        // Unreadable TLS files are reported.
        let broken = RelayServer(settings: RelaySettings(name: "broken", socketPath: nil, listen: [RelayAddress(parsing: "127.0.0.1:\(try await freePort())")!],
                                                         tls: .init(certificate: directory + "/missing.crt", key: files.key),
                                                         tokens: [.init(name: "web", value: token)]), host: client)
        await #expect(throws: RelayError.self) { try await broken.start() }

        // A busy port fails the whole relay, and its socket is not left behind.
        let busy = RelayServer(settings: RelaySettings(name: "busy", socketPath: path, listen: [RelayAddress(parsing: "127.0.0.1:\(plainPort)")!],
                                                       tokens: [.init(name: "web", value: token)]), host: client)
        await #expect(throws: RelayError.self) { try await busy.start() }
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(busy.listeners.isEmpty)
    }

    @Test func originsAreChecked() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client) {
            $0.socketPath = path
            $0.allowedOrigins = ["https://irc.example.net"]
        }
        defer { await relay.stop(reason: "done") }

        await #expect(throws: HTTPStatusError(status: .forbidden)) {
            _ = try await RelayTestClient.connect(to: .unix(path), origin: "https://evil.example")
        }
        let refused = try await rawExchange(path: path, "GET /relay HTTP/1.1\r\nHost: x\r\nOrigin: https://evil.example\r\nSec-WebSocket-Protocol: swirc.v1\r\n\r\n")
        #expect(refused.hasPrefix("HTTP/1.1 403"))
        #expect(refused.contains("allowed_origins"))

        let browser = try await RelayTestClient.connect(to: .unix(path), origin: "https://IRC.example.net")
        #expect(await browser.message()?["type"] == .string("hello"))
        await browser.close()
        // A program that is not a browser sends no Origin and is let in.
        let program = try await RelayTestClient.connect(to: .unix(path))
        #expect(await program.message()?["type"] == .string("hello"))
        await program.close()

        // Origins change without a restart.
        var settings = relay.settings
        settings.allowedOrigins = []
        relay.update(settings)
        await #expect(throws: HTTPStatusError(status: .forbidden)) {
            _ = try await RelayTestClient.connect(to: .unix(path), origin: "https://irc.example.net")
        }
    }

    // MARK: Scopes

    @Test func scopesLimitWhatTokensDo() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let readToken = "read-token-0123456789abcdef"
        let notifyToken = "notify-token-0123456789abcd"
        let relay = try await startRelay(for: client) {
            $0.socketPath = path
            $0.tokens = [
                .init(name: "web", value: token),
                .init(name: "dash", value: readToken, scope: .read),
                .init(name: "push", value: notifyToken, scope: .notify),
            ]
        }
        defer { await relay.stop(reason: "done") }
        let bidA = try #require(client.buffers[a]?.bid)
        client.info(a, "already here")

        // read: sees lines and history, marks read, cannot send.
        let reader = try await RelayTestClient.connect(path: path)
        defer { await reader.close() }
        _ = await reader.message()
        reader.send(auth(token: readToken))
        #expect(await reader.response(to: 1)?["scope"] == .string("read"))
        reader.send(#"{"id":2,"type":"sync"}"#)
        let readerSync = await reader.messages(through: 2)
        #expect(readerSync.contains { $0["type"] == .string("lines") && $0["bid"] == .int(bidA) })
        reader.send(#"{"id":3,"type":"history","bid":\#(bidA),"limit":1}"#)
        #expect(await reader.response(to: 3)?["ok"] == .bool(true))

        // notify: buffers without lines, and read markers.
        let pusher = try await RelayTestClient.connect(path: path)
        defer { await pusher.close() }
        _ = await pusher.message()
        pusher.send(auth(token: notifyToken))
        #expect(await pusher.response(to: 1)?["scope"] == .string("notify"))
        pusher.send(#"{"id":2,"type":"sync","lines":50}"#)
        let pusherSync = await pusher.messages(through: 2)
        #expect(pusherSync.contains { $0["type"] == .string("buffer") && $0["buffer"]?["bid"] == .int(bidA) })
        #expect(!pusherSync.contains { $0["type"] == .string("lines") })

        await server.state.broadcast(":bob!b@h PRIVMSG #a :secret plans")
        let readerLine = await reader.message { $0["type"] == .string("line") && $0["line"]?["bid"] == .int(bidA) }
        #expect(readerLine?["line"]?["text"] == .string("secret plans"))
        let last = client.lineSequence
        reader.send(#"{"id":4,"type":"read.mark","bid":\#(bidA),"line":\#(last)}"#)
        #expect(await reader.messages(through: 4).last?["ok"] == .bool(true))
        // The notify front-end never saw the line, only the read marker moving.
        let seen = await pusher.message { $0["type"] == .string("buffer.read") }
        #expect(seen?["read"]?["line"] == .int(last))
        let pushed = pusher.inbox.withLockedValue { $0.frames.map { String(buffer: $0.unmaskedData) } }
        #expect(!pushed.contains { $0.contains("secret plans") })

        // Going past the scope closes the connection with 4003.
        reader.send(#"{"id":5,"type":"input","bid":\#(bidA),"text":"hi"}"#)
        #expect(await reader.closeCode() == 4003)
        pusher.send(#"{"id":3,"type":"history","bid":\#(bidA)}"#)
        #expect(await pusher.closeCode() == 4003)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!(await server.state.receivedLines.contains("PRIVMSG #a :hi")))
    }

    // MARK: Logins

    @Test func failedLoginsAreLimited() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let client = await started(server)
        defer { await client.shutdown() }
        let (path, directory) = socketPath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let relay = try await startRelay(for: client) {
            $0.socketPath = path
            $0.loginFailureLimit = 3
            $0.loginFailureWindow = .milliseconds(600)
        }
        defer { await relay.stop(reason: "done") }

        func login(_ token: String) async throws -> (code: UInt16?, ok: Bool) {
            let web = try await RelayTestClient.connect(path: path)
            defer { Task { await web.close() } }
            _ = await web.message()
            web.send(auth(token: token))
            if let response = await web.response(to: 1) { return (nil, response["ok"] == .bool(true)) }
            return (await web.closeCode(), false)
        }
        for _ in 1...3 {
            #expect(try await login("wrong-token-0123456789abc").code == 4001)
        }
        // Now even the right token is refused for a while.
        #expect(try await login(token).code == 4001)
        #expect(client.lines(.status).contains { $0.text.contains("3 failed logins") && $0.text.contains("refusing logins") })
        try await Task.sleep(for: .milliseconds(700))
        #expect(try await login(token).ok)
    }

    // MARK: Reload

    @Test func reloadAppliesRelayChanges() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (path, directory) = socketPath("one")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var one = RelayConfig(name: "one", socket: path)
        one.tokens = [RelayTokenConfig(name: "web", secret: .plain(token))]
        let client = await started(server) { $0.relays = [one] }
        defer { await client.shutdown() }
        #expect(await eventually { client.relayServers.first?.listeners == ["unix:" + path] })

        func reload(_ relays: [RelayConfig]) -> [String] {
            var next = client.config
            next.relays = relays
            return client.apply(next)
        }

        // Nothing relay-related changed: nothing happens.
        #expect(reload([one]).isEmpty)

        // A token's scope changes: its front-ends are told to log in again.
        var (web, _) = try await RelayTestClient.attach(path: path, token: token)
        one.tokens[0].scope = .read
        #expect(reload([one]) == ["Relay one updated"])
        #expect(await web.closeCode() == 4003)
        await web.close()

        // A token's secret changes: its front-ends are disconnected.
        (web, _) = try await RelayTestClient.attach(path: path, token: token)
        one.tokens[0].secret = .plain("another-token-0123456789")
        #expect(reload([one]) == ["Relay one updated"])
        #expect(await web.closeCode() == 4001)
        await web.close()

        // A new relay starts.
        let twoPath = directory + "/two.sock"
        var two = RelayConfig(name: "two", socket: twoPath)
        two.tokens = [RelayTokenConfig(name: "web", secret: .plain(token))]
        #expect(reload([one, two]) == ["Relay two starting"])
        #expect(await eventually { client.relayServers.contains { $0.name == "two" && !$0.listeners.isEmpty } })

        // A moved socket restarts the relay on the new path.
        let movedPath = directory + "/moved.sock"
        one.socket = movedPath
        (web, _) = try await RelayTestClient.attach(path: path, token: "another-token-0123456789")
        #expect(reload([one, two]) == ["Relay one restarting on its new listeners"])
        #expect(await web.closeCode() == 1001)
        await web.close()
        #expect(await eventually { client.relayServers.first { $0.name == "one" }?.listeners == ["unix:" + movedPath] })
        #expect(await eventually { !FileManager.default.fileExists(atPath: path) })

        // Removed and switched-off relays stop.
        one.enabled = false
        #expect(Set(reload([one])) == ["Relay one stopped", "Relay two stopped"])
        #expect(client.relayServers.isEmpty)
        #expect(await eventually { !FileManager.default.fileExists(atPath: movedPath) && !FileManager.default.fileExists(atPath: twoPath) })
    }

    // MARK: Config

    @Test func networkRelayConfigIsChecked() throws {
        let good = try Config.parse("""
        [[relay]]
        name = "lan"
        listen = ["192.168.1.10:9440", "[::1]:9441", "localhost:9442"]
        tls_certificate = "~/relay.crt"
        tls_key = "~/relay.key"
        allowed_origins = ["https://IRC.example.net/"]

        [[relay.tokens]]
        name = "dash"
        token_env = "X"
        scope = "read"

        [[relay.tokens]]
        name = "push"
        token_env = "Y"
        scope = "notify"

        [[relay]]
        name = "tunnel"
        listen = ["127.0.0.1:9443"]
        """)
        #expect(good.relays[0].listen.map(\.description) == ["192.168.1.10:9440", "[::1]:9441", "127.0.0.1:9442"])
        #expect(good.relays[0].allowedOrigins == ["https://irc.example.net"])
        #expect(good.relays[0].tokens.map(\.scope) == [.read, .notify])
        #expect(good.relays[1].tlsCertificate == nil)

        func problem(_ text: String) -> String? {
            do {
                _ = try Config.parse(text)
                return nil
            } catch {
                return "\(error)"
            }
        }
        let head = "[[relay]]\nname = \"a\"\n"
        #expect(problem(head)?.contains("set socket") == true)
        #expect(problem(head + "listen = [\"example.net:9440\"]")?.contains("not an IP address and port") == true)
        #expect(problem(head + "listen = [\"127.0.0.1:0\"]")?.contains("not an IP address and port") == true)
        #expect(problem(head + "listen = [\"::1:9440\"]")?.contains("not an IP address and port") == true)
        #expect(problem(head + "listen = [\"0.0.0.0:9440\"]")?.contains("not a loopback address") == true)
        #expect(problem(head + "listen = [\"127.0.0.1:9440\", \"127.0.0.1:9440\"]")?.contains("clashes") == true)
        #expect(problem(head + "listen = [\"127.0.0.1:9440\"]\ntls_certificate = \"x\"")?.contains("both tls_certificate and tls_key") == true)
        #expect(problem(head + "socket = \"/tmp/a.sock\"\ntls_certificate = \"x\"\ntls_key = \"y\"")?.contains("needs no TLS") == true)
        #expect(problem(head + "listen = [\"127.0.0.1:9440\"]\nallowed_origins = [\"irc.example.net\"]")?.contains("is not an origin") == true)
        #expect(problem(head + "listen = [\"127.0.0.1:9440\"]\nallowed_origins = [\"https://irc.example.net/app\"]")?.contains("is not an origin") == true)
        #expect(problem(head + "listen = [\"127.0.0.1:9440\"]\n[[relay.tokens]]\nname = \"t\"\ntoken_env = \"X\"\nscope = \"admin\"")?.contains("full, read or notify") == true)
        #expect(problem(head + "listen = [\"0.0.0.0:9440\"]\ntls_certificate = \"x\"\ntls_key = \"y\"\n[[relay]]\nname = \"b\"\nlisten = [\"127.0.0.1:9440\"]")?.contains("clashes") == true)
    }
}

/// A self-signed P-256 certificate for 127.0.0.1 and localhost, valid until 2126, made for
/// these tests only.
enum TestCertificate {
    static let certificate = """
    -----BEGIN CERTIFICATE-----
    MIIBqTCCAU+gAwIBAgIURnUyOprybfWmD1SEY06GFyWIL2kwCgYIKoZIzj0EAwIw
    GzEZMBcGA1UEAwwQc3dpcmMgcmVsYXkgdGVzdDAgFw0yNjEyMjExMjE4NTRaGA8y
    MTI2MTEyNzEyMTg1NFowGzEZMBcGA1UEAwwQc3dpcmMgcmVsYXkgdGVzdDBZMBMG
    ByqGSM49AgEGCCqGSM49AwEHA0IABBtAmXK0hL+1kNvwKBWhL4r03BWXEExccAmf
    Qd+zI+sv8vNUpiFU2DucgZuzwk1ir9mZ3BqrYN/DkIWjbrSmVFKjbzBtMB0GA1Ud
    DgQWBBT5R06P3uAuUADjZ6hMN1mBIlxN6DAfBgNVHSMEGDAWgBT5R06P3uAuUADj
    Z6hMN1mBIlxN6DAPBgNVHRMBAf8EBTADAQH/MBoGA1UdEQQTMBGHBH8AAAGCCWxv
    Y2FsaG9zdDAKBggqhkjOPQQDAgNIADBFAiEApyyCKshXcCUIepJBz4+Se5Xajqjo
    WwRTSgTKx3ykJwgCIHW3rCHnxQeNB+ocgUcRRUeLV3qBXykBXoYyQLED6Fsw
    -----END CERTIFICATE-----

    """
    static let key = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgmqEhmYe1XBiWGI0O
    ljSQwYJtYf+dE6RjEykcdigUPaWhRANCAAQbQJlytIS/tZDb8CgVoS+K9NwVlxBM
    XHAJn0HfsyPrL/LzVKYhVNg7nIGbs8JNYq/Zmdwaq2Dfw5CFo260plRS
    -----END PRIVATE KEY-----

    """
}
