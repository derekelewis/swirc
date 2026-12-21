import Foundation
import IRCTestServer
import Testing
@testable import SwircCore

@Suite(.serialized) @MainActor struct ReloadTests {
    /// A config file in a fresh temporary directory.
    final class ConfigFile {
        let directory = NSTemporaryDirectory() + "swirc-reload-\(UUID().uuidString)"
        var path: String { directory + "/config.toml" }

        init() {
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }

        func write(_ text: String) {
            _ = FileManager.default.createFile(atPath: path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
        }

        deinit { try? FileManager.default.removeItem(atPath: directory) }
    }

    func makeOfflineClient(file: ConfigFile, text: String) throws -> Client {
        file.write(text)
        var environment = ClientEnvironment()
        environment.statePath = nil
        environment.configPath = file.path
        let client = Client(config: try Config.load(path: file.path), environment: environment)
        client.start(autoconnect: false)
        return client
    }

    func texts(_ client: Client, after count: Int = 0) -> [String] {
        client.lines(.status).dropFirst(count).map(\.text)
    }

    @Test func appliesAliasesDisplayNotifyAndLogging() throws {
        let file = ConfigFile()
        let client = try makeOfflineClient(file: file, text: """
        [ui]
        timestamp_format = "%H:%M"
        scrollback_lines = 1000
        [logging]
        enabled = false
        """)
        for i in 0..<300 { client.type("/echo line \(i)") }
        let firstLine = try #require(client.lines(.status).first)
        #expect(firstLine.timestamp.count == 5)

        file.write("""
        quit_message = "bye"
        [ui]
        timestamp_format = "%H:%M:%S"
        scrollback_lines = 200
        [logging]
        enabled = false
        [notify]
        nicks = ["carol"]
        [aliases]
        hi = "/echo hello $0"
        [ctcp]
        version = true
        """)
        client.type("/reload")
        let report = texts(client).suffix(7)
        #expect(report.contains { $0.hasPrefix("Reloaded \(file.path):") })
        #expect(report.contains("  CTCP VERSION is answered"))
        #expect(client.config.ctcp.version)
        #expect(report.contains("  Aliases updated (/alias lists them)"))
        #expect(report.contains("  Display settings updated"))
        #expect(report.contains("  Notify list: carol"))
        #expect(report.contains("  Quit message: bye"))

        // Existing lines get the new timestamp format and the scrollback shrinks to fit.
        #expect(client.lines(.status).count <= 200)
        #expect(client.lines(.status).allSatisfy { $0.timestamp.count == 8 })
        #expect(client.statusWindow.lines.count <= 200)
        #expect(client.notifyNicks == ["carol"])
        #expect(client.config.quitMessage == "bye")

        client.type("/hi there")
        #expect(texts(client).last == "hello there")

        // The same file again changes nothing.
        client.type("/reload")
        #expect(texts(client).last == "Reloaded \(file.path): nothing changed.")
    }

    @Test func aFileWithAnErrorChangesNothing() throws {
        let file = ConfigFile()
        let client = try makeOfflineClient(file: file, text: "[aliases]\nhi = \"/echo hi\"\n")
        file.write("[aliases]\nhi = \"/echo changed\"\n[ui]\nnicklst = true\n")
        let before = client.lines(.status).count
        client.type("/reload")
        let lines = client.lines(.status).dropFirst(before)
        #expect(lines.first?.kind == .error)
        #expect(lines.first?.text.contains("nicklst") == true)
        #expect(client.aliases["hi"] == "/echo hi")
    }

    @Test func needsAFile() throws {
        var environment = ClientEnvironment()
        environment.statePath = nil
        var config = Config()
        config.logging.enabled = false
        let client = Client(config: config, environment: environment)
        client.start(autoconnect: false)
        client.type("/reload")
        #expect(client.lines(.status).last?.kind == .error)

        let file = ConfigFile()
        client.environment.configPath = file.path
        client.type("/reload")
        #expect(client.lines(.status).last?.text.contains("No config file") == true)

        // A file made after startup is picked up.
        file.write("[aliases]\nhi = \"/echo hi\"\n")
        client.type("/reload")
        #expect(client.aliases["hi"] == "/echo hi")
    }

    @Test func connectionSettingsOnlyCountWhatOpensAConnection() {
        var a = ServerConfig(name: "x", host: "irc.example.net")
        var b = a
        b.channels = ["#new"]
        b.perform = ["/echo hi"]
        b.log = false
        b.quitMessage = "bye"
        #expect(!Client.connectionSettingsDiffer(a, b))
        b.port = 7000
        #expect(Client.connectionSettingsDiffer(a, b))
        a.identity.realname = "Someone"
        #expect(Client.connectionSettingsDiffer(a, ServerConfig(name: "x", host: "irc.example.net")))
    }

    @Test func serversChannelsAndWindows() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let file = ConfigFile()
        func configText(channels: String, realname: String = "Test Me", extra: String = "") -> String {
            """
            [identity]
            nick = "me"
            user = "me"
            realname = "\(realname)"
            [logging]
            enabled = false
            [notify]
            desktop = "osc777"
            [[servers]]
            name = "test"
            host = "127.0.0.1"
            port = \(server.port)
            tls = false
            reconnect = false
            channels = [\(channels)]
            \(extra)
            """
        }
        file.write(configText(channels: "\"#a\""))
        let (client, _) = makeClient(port: server.port, channels: ["#a"]) { config in
            config = try! Config.load(path: file.path)
        }
        defer { await client.shutdown() }
        client.environment.configPath = file.path
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        #expect(client.windows.count == 2)

        // A channel added to the list is joined now, a new server connects, a new window is made
        // and claims the new channel.
        file.write(configText(channels: "\"#a\", \"#c\"", extra: """
        [[servers]]
        name = "second"
        host = "127.0.0.1"
        port = \(server.port)
        tls = false
        reconnect = false
        nick = "me2"
        [[windows]]
        name = "chat"
        buffers = ["channel:test/#c"]
        """))
        var before = client.lines(.status).count
        client.type("/reload")
        var report = texts(client, after: before)
        #expect(report.contains("  test: joining #c"))
        #expect(report.contains("  Added server second, connecting"))
        #expect(report.contains { $0.hasPrefix("  Added window 3: chat") })
        #expect(await eventually { client.servers["test"]?.channel("#c")?.joined == true })
        #expect(await eventually { client.servers["second"]?.status == .connected })
        #expect(await server.state.registeredNicks.contains("me2"))
        let c = BufferID.channel(server: "test", name: "#c")
        #expect(client.windows(containing: c).map(\.name) == ["chat"])

        // Identity changes are kept for the next connection, which is not dropped.
        file.write(configText(channels: "\"#a\", \"#c\"", realname: "New Name"))
        before = client.lines(.status).count
        client.type("/reload")
        report = texts(client, after: before)
        #expect(report.contains("  test: new connection settings apply when it reconnects (/reconnect test)"))
        #expect(report.contains("  second is no longer in the config file; it stays connected until /disconnect second"))
        #expect(client.servers["test"]?.status == .connected)
        #expect(client.servers["second"]?.status == .connected)
        #expect(client.config.resolvedIdentity(for: client.servers["test"]!.config).realname == "New Name")
    }

    @Test func changedChannelKeysAreUsedForTheNextJoin() throws {
        let file = ConfigFile()
        func configText(_ channels: [String]) -> String {
            """
            [logging]
            enabled = false
            [[servers]]
            name = "test"
            host = "127.0.0.1"
            port = 1
            tls = false
            channels = \(channels)
            """
        }
        let client = try makeOfflineClient(file: file, text: configText(["#a oldkey", "#b bkey", "#c"]))
        let server = try #require(client.servers["test"])
        server.setChannelKey("#b", "from-mode")
        file.write(configText(["#a newkey", "#b bkey", "#c ckey"]))
        client.type("/reload")
        #expect(server.channelKey("#a") == "newkey")
        #expect(server.channelKey("#b") == "from-mode")
        #expect(server.channelKey("#c") == "ckey")
    }

    @Test func notifyChangesReachConnectedServers() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let file = ConfigFile()
        func configText(nicks: String) -> String {
            """
            [identity]
            nick = "me"
            [logging]
            enabled = false
            [notify]
            nicks = [\(nicks)]
            [[servers]]
            name = "test"
            host = "127.0.0.1"
            port = \(server.port)
            tls = false
            reconnect = false
            """
        }
        file.write(configText(nicks: "\"carol\""))
        let (client, _) = makeClient(port: server.port, channels: []) { config in
            config = try! Config.load(path: file.path)
        }
        defer { await client.shutdown() }
        client.environment.configPath = file.path
        client.start()
        #expect(await received(server, "MONITOR + carol"))

        file.write(configText(nicks: "\"dave\""))
        client.type("/reload")
        #expect(await received(server, "MONITOR + dave"))
        #expect(await received(server, "MONITOR - carol"))
        #expect(client.notifyNicks == ["dave"])
    }
}
