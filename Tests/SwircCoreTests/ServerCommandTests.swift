import Foundation
import IRCTestServer
import Testing
@testable import SwircCore

@Suite(.serialized) @MainActor struct ServerCommandTests {
    typealias ConfigFile = ReloadTests.ConfigFile

    let text = """
    # mine
    [logging]
    enabled = false

    # the big one
    [[servers]]
    name = "libera"
    host = "irc.libera.chat"
    autoconnect = false

    [[servers]]
    name = "oftc"
    host = "irc.oftc.net"
    autoconnect = false
    # nick = "maybe"
    """

    func makeClient(_ file: ConfigFile, _ text: String? = nil) throws -> Client {
        try ReloadTests().makeOfflineClient(file: file, text: text ?? self.text)
    }

    func run(_ client: Client, _ command: String) -> [String] {
        let before = client.lines(.status).count
        client.type(command)
        return client.lines(.status).dropFirst(before).map(\.text)
    }

    func contents(_ file: ConfigFile) throws -> String { try String(contentsOfFile: file.path, encoding: .utf8) }

    @Test func addsModifiesAndSaves() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        #expect(run(client, "/server add work irc.example.net 6667 -noauto")
            == ["Added work: irc.example.net, port 6667 without TLS. /connect work connects, /save keeps it for next time."])
        #expect(client.servers["work"]?.status == .disconnected)
        #expect(run(client, "/server modify work channels #a \"#b key\"") == ["servers.work.channels = #a \"#b key\"  (/save to keep it)",
                                                                              "  work: #a, #b will be joined when it connects"])
        _ = run(client, "/server modify WORK nick me")
        #expect(client.servers["work"]?.config.identity.nick == "me")
        _ = run(client, "/server modify work -default nick")
        #expect(client.servers["work"]?.config.identity.nick == nil)
        _ = run(client, "/server modify oftc host irc6.oftc.net")
        #expect(run(client, "/server modify work").contains { $0.hasPrefix("servers.work.channels ") && $0.hasSuffix("(not saved)") })
        #expect(try contents(file) == text)

        #expect(run(client, "/save") == ["Saved to \(file.path): servers.oftc.host, work (added)"])
        #expect(try contents(file) == text.replacing("irc.oftc.net", with: "irc6.oftc.net") + """


        [[servers]]
        name = "work"
        host = "irc.example.net"
        tls = false
        autoconnect = false
        channels = ["#a", "#b key"]

        """)
        #expect(run(client, "/save") == ["Nothing to save: no settings or servers were changed."])
        #expect(run(client, "/reload") == ["Reloaded \(file.path): nothing changed."])
    }

    @Test(arguments: [
        ("irc.libera.chat", "libera", "irc.libera.chat", 6697, true),
        ("irc.libera.chat -notls", "libera", "irc.libera.chat", 6667, false),
        ("x h 7000", "x", "h", 7000, true),
        ("x h/7000 -notls", "x", "h", 7000, false),
        ("x h 6667 -tls", "x", "h", 6667, true),
        ("localhost 6668", "localhost", "localhost", 6668, true),
    ])
    func readsAddresses(typed: String, name: String, host: String, port: Int, tls: Bool) throws {
        let client = try makeClient(ConfigFile(), "[logging]\nenabled = false\n")
        _ = run(client, "/server add \(typed)")
        let server = try #require(client.config.servers.first)
        #expect((server.name, server.host, server.port, server.tls) == (name, host, port, tls))
        #expect(server.autoconnect)
    }

    @Test func refusesWithoutChangingOrRepeatingAPassword() throws {
        let client = try makeClient(ConfigFile())
        let before = client.config
        for (command, expected) in [
            ("/server add", "Usage:"),
            ("/server add work", "work needs an address"),
            ("/server add libera irc.example.net", "libera is set up already"),
            ("/server add irc.libera.chat", "libera is set up already"),
            ("/server add x h 6697 hunter2", "Usage:"),
            ("/server add x h -password=hunter2", "Usage:"),
            ("/server add x h 99999", "servers.x.port: 99999 is outside"),
            ("/server add a/b h", "must not contain"),
            ("/server modify", "Usage:"),
            ("/server modify nowhere nick x", "No server nowhere"),
            ("/server modify libera bogus x", "No setting servers.libera.bogus"),
            ("/server modify libera port 0", "servers.libera.port"),
            ("/server remove", "Usage:"),
            ("/server remove nowhere", "No server nowhere"),
        ] {
            let shown = run(client, command)
            #expect(shown.first?.contains(expected) == true, "\(command): \(shown)")
            #expect(client.lines(.status).last?.kind == .error)
            #expect(!shown.contains { $0.contains("hunter2") })
        }
        #expect(client.config == before)
        #expect(client.serverOrder == ["libera", "oftc"])
    }

    @Test func removesAndReloadBringsBack() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        // The server after the one that goes keeps its own changes.
        _ = run(client, "/set servers.oftc.nick me")
        #expect(run(client, "/server remove Libera")
            == ["Removed libera. /save takes it out of the config file; /reload brings it back."])
        #expect(client.serverOrder == ["oftc"])
        #expect(client.buffers[.server("libera")] == nil)
        #expect(run(client, "/set servers.oftc.nick") == ["servers.oftc.nick = me  (not saved)"])
        #expect(run(client, "/reload").contains("  Went back to the file for unsaved changes: servers.oftc.nick, libera (removed)"))
        #expect(client.serverOrder == ["oftc", "libera"])

        _ = run(client, "/set servers.oftc.nick me")
        _ = run(client, "/server del libera")
        #expect(run(client, "/save") == ["Saved to \(file.path): servers.oftc.nick, libera (removed)"])
        #expect(try contents(file) == text
            .replacing("[[servers]]\nname = \"libera\"\nhost = \"irc.libera.chat\"\nautoconnect = false\n", with: "")
            .replacing("# nick =", with: "nick = \"me\"\n# nick ="))
        // One that was never saved leaves nothing to save.
        _ = run(client, "/server add x h")
        #expect(run(client, "/server remove x") == ["Removed x."])
        #expect(run(client, "/save") == ["Nothing to save: no settings or servers were changed."])
    }

    @Test func aServerReplacedUnderTheSameNameIsSaved() throws {
        let file = ConfigFile()
        let client = try makeClient(file, text.replacing("host = \"irc.oftc.net\"", with: "host = \"irc.oftc.net\"\nnick = \"old\""))
        _ = run(client, "/server remove oftc")
        _ = run(client, "/server add oftc irc.example.net")
        _ = run(client, "/save")
        let saved = try Config.load(path: file.path)
        #expect(saved.servers == client.config.servers.sorted { $0.name < $1.name })
        #expect(saved.servers[1].host == "irc.example.net")
        #expect(saved.servers[1].identity.nick == nil)
    }

    @Test func aServerAddedToTheFileMeanwhileIsNotOverwritten() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        _ = run(client, "/server add work irc.example.net")
        let edited = text + "\n[[servers]]\nname = \"Work\"\nhost = \"other\"\n"
        file.write(edited)
        #expect(run(client, "/save").first == "Not saved: work was added to config.toml since it was read; /reload uses that one")
        #expect(try contents(file) == edited)
    }

    @Test func aFirstServerMakesTheConfigFile() throws {
        let file = ConfigFile()
        let client = try makeClient(file, "")
        try FileManager.default.removeItem(atPath: file.path)
        _ = run(client, "/server add irc.libera.chat")
        _ = run(client, "/save")
        #expect(try contents(file) == "[[servers]]\nname = \"libera\"\nhost = \"irc.libera.chat\"\n")
    }

    @Test func keepsAConnectedServerThenRemovesIt() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let file = ConfigFile()
        let client = try makeClient(file, "[logging]\nenabled = false\n")
        client.type("/connect 127.0.0.1 \(server.port) -notls -name test")
        #expect(await eventually { client.servers["test"]?.status == .connected })
        let connection = client.servers["test"]?.connection
        #expect(client.config.servers.isEmpty)
        // Another network can't take its name, typed or made from the host.
        #expect(run(client, "/server add test irc.example.net").first?.hasPrefix("test is a server you are using already") == true)
        #expect(run(client, "/server add irc.test.net").first?.hasPrefix("test is a server you are using already") == true)
        #expect(client.config.servers.isEmpty)
        #expect(client.servers["test"]?.config.host == "127.0.0.1")
        client.type("/server add test")
        #expect(client.servers["test"]?.connection === connection)
        #expect(client.config.servers.first?.port == server.port)
        #expect(client.config.servers.first?.tls == false)
        client.type("/join #a")
        let channel = BufferID.channel(server: "test", name: "#a")
        #expect(await eventually { client.servers["test"]?.channel("#a")?.joined == true })
        client.type("/query bob")
        client.type("/save")
        #expect(try Config.load(path: file.path).servers.map(\.name) == ["test"])

        // From one of its own windows, which goes away.
        client.focus(client.windows(containing: channel)[0])
        client.type("/server remove test")
        #expect(client.lines(.status).last?.text.hasPrefix("Removed test and disconnected from it.") == true)
        #expect(client.servers.isEmpty)
        #expect(client.buffers.keys.allSatisfy { $0 == .status })
        #expect(client.windows.count == 1)
        #expect(await received(server, "QUIT swirc"))

        // Added again at once, it isn't disturbed by the old connection closing.
        client.type("/server add test 127.0.0.1 \(server.port) -notls")
        client.type("/connect test")
        #expect(await eventually { client.servers["test"]?.status == .connected })
        try await Task.sleep(for: .seconds(3))
        #expect(client.servers["test"]?.status == .connected)
        await client.shutdown()
    }

    @Test func completes() throws {
        let client = try makeClient(ConfigFile())
        func candidates(_ line: String) -> [String] {
            client.completionCandidates(for: String(line.split(separator: " ").last ?? ""), atStart: false, line: line,
                                        target: nil, server: nil)
        }
        #expect(candidates("/server mo") == ["modify"])
        #expect(candidates("/server l") == ["list", "libera"])
        #expect(candidates("/server remove o") == ["oftc"])
        #expect(candidates("/server modify libera autoc") == ["autoconnect"])
        #expect(candidates("/server modify libera -default ni") == ["nick"])
        #expect(candidates("/server modify libera tls of") == ["off"])
        #expect(candidates("/server add -no") == ["-notls", "-noauto"])
    }
}
