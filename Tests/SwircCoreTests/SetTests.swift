import Foundation
import Testing
@testable import SwircCore

@Suite(.serialized) @MainActor struct SetTests {
    typealias ConfigFile = ReloadTests.ConfigFile

    let text = """
    # mine
    [ui]
    nicklist = true  # handy
    [logging]
    enabled = false
    [[servers]]
    name = "libera"
    host = "irc.libera.chat"
    password = "hunter2hunter2"
    perform = ["/msg NickServ IDENTIFY hunter3"]
    autoconnect = false
    [[servers]]
    name = "irc.dotted"
    host = "irc.example.net"
    autoconnect = false
    """

    func makeClient(_ file: ConfigFile, _ text: String? = nil) throws -> Client {
        try ReloadTests().makeOfflineClient(file: file, text: text ?? self.text)
    }

    /// The lines a command prints.
    func run(_ client: Client, _ command: String) -> [String] {
        let before = client.lines(.status).count
        client.type(command)
        return client.lines(.status).dropFirst(before).map(\.text)
    }

    func contents(_ file: ConfigFile) throws -> String { try String(contentsOfFile: file.path, encoding: .utf8) }

    @Test func changesApplyAtOnceAndSaveKeepsTheRestOfTheFile() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        #expect(run(client, "/save") == ["Nothing to save: no settings were changed with /set."])

        #expect(run(client, "/set ui.nicklist off") == ["ui.nicklist = off  (/save to keep it)"])
        #expect(!client.config.ui.nicklist)
        _ = run(client, "/set ui.timestamp_format %H:%M:%S")
        #expect(client.lines(.status).allSatisfy { $0.timestamp.count == 8 })
        _ = run(client, "/set servers.irc.dotted.nick me ")
        #expect(client.servers["irc.dotted"]?.config.identity.nick == "me")
        #expect(try contents(file) == text)

        #expect(run(client, "/save") == ["Saved to \(file.path): ui.timestamp_format, ui.nicklist, servers.irc.dotted.nick"])
        #expect(try contents(file) == text
            .replacing("nicklist = true  # handy\n", with: "nicklist = false  # handy\ntimestamp_format = \"%H:%M:%S\"\n")
            + "\nnick = \"me\"\n")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.directory) == ["config.toml"])
        #expect(run(client, "/reload") == ["Reloaded \(file.path): nothing changed."])
    }

    @Test func badValuesChangeNothing() throws {
        let client = try makeClient(ConfigFile())
        let before = client.config
        for (command, expected) in [
            ("/set ui.nicklist maybe", "expected on or off"),
            ("/set ui.nicklist_width 99", "outside 6...40"),
            ("/set ui.nicklist_width wide", "expected a number"),
            ("/set notify.desktop loud", "expected osc777"),
            ("/set servers.libera.port 0", "servers.libera.port"),
            ("/set servers.libera.sasl_username me", "sasl_mechanism is missing"),
            ("/set -default servers.libera.host", "servers.libera: host is required"),
            ("/set servers.libera.channels \"#a", "a quote is not closed"),
            ("/set ui.bogus 1", "No setting ui.bogus"),
            ("/set notify.nicks bob", "/notify add"),
            ("/set servers.nowhere.nick x", "No setting"),
        ] {
            #expect(run(client, command).first?.contains(expected) == true, "\(command)")
            #expect(client.lines(.status).last?.kind == .error)
        }
        #expect(client.config == before)
    }

    @Test func listsAndQuoting() throws {
        let client = try makeClient(ConfigFile())
        _ = run(client, "/set servers.libera.channels #swift \"#secret key\"")
        #expect(client.config.servers[0].channels == ["#swift", "#secret key"])
        #expect(run(client, "/set servers.libera.channels") == ["servers.libera.channels = #swift \"#secret key\"  (not saved)"])
        _ = run(client, "/set ui.completion_suffix \", \"")
        #expect(client.config.ui.completionSuffix == ", ")
        _ = run(client, "/set ui.timestamp_format \"\"")
        #expect(client.config.ui.timestampFormat == "")
        _ = run(client, "/set servers.libera.channels \"\"")
        #expect(client.config.servers[0].channels == [])
        #expect(run(client, "/set paste").count == 2)
        #expect(run(client, "/set").contains { $0.hasPrefix("ui.nicklist ") && $0.hasSuffix("= on") })
    }

    @Test func passwordsAreNeverShown() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        let shown = run(client, "/set servers.libera") + run(client, "/set servers.libera.password hunter2new")
            + run(client, "/set password") + run(client, "/set") + run(client, "/set servers.libera.perform") + run(client, "/save")
        #expect(!shown.contains { $0.contains("hunter") })
        #expect(shown.contains { $0.hasPrefix("servers.libera.perform = (1 set, not shown") })
        for command in ["/ns IDENTIFY hunter2", "\"NS IDENTIFY hunter2\"", "/msg NickServ IDENTIFY hunter2"] {
            #expect(!run(client, "/set servers.libera.perform \(command)").contains { $0.contains("hunter") })
        }
        _ = run(client, "/save")

        // Nor when the file is written in a way /save can't edit.
        file.write("servers = [{ name = \"libera\", host = \"h\" }]\n")
        _ = run(client, "/set servers.libera.password hunter2")
        #expect(run(client, "/save").first
            == "Not saved: can't change servers.libera.password in config.toml as it is written; change it there by hand")
        file.write(text)

        // One form of a password takes the place of another.
        _ = run(client, "/set servers.libera.password_env IRC_PASSWORD")
        #expect(client.config.servers[0].password == .environment("IRC_PASSWORD"))
        _ = run(client, "/save")
        #expect(try contents(file).contains("password_env = \"IRC_PASSWORD\""))
        #expect(try !contents(file).contains("hunter2"))
    }

    @Test func saslCanBeSetUpOneSettingAtATime() throws {
        let client = try makeClient(ConfigFile())
        _ = run(client, "/set servers.libera.sasl_password_command echo hi")
        _ = run(client, "/set servers.libera.sasl_username me")
        #expect(client.config.servers[0].sasl?.mechanism == .plain)
        #expect(client.config.servers[0].sasl?.username == "me")
        #expect(client.config.servers[0].sasl?.password == .command("echo hi"))
    }

    @Test func defaultAndReloadGoBack() throws {
        let file = ConfigFile()
        let client = try makeClient(file, text.replacing("nicklist = true", with: "nicklist = false"))
        _ = run(client, "/set -default ui.nicklist")
        #expect(client.config.ui.nicklist)
        _ = run(client, "/set ui.nicklist_width 20")
        #expect(run(client, "/reload").contains("  Went back to the file for unsaved /set changes: ui.nicklist, ui.nicklist_width"))
        #expect(!client.config.ui.nicklist)
        #expect(client.config.ui.nicklistWidth == 16)

        _ = run(client, "/set -default ui.nicklist")
        _ = run(client, "/save")
        #expect(try !contents(file).contains("nicklist"))
    }

    @Test func saveKeepsEditsMadeSinceTheFileWasRead() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        _ = run(client, "/set servers.irc.dotted.nick me")
        // Another server now comes first, and another setting changed.
        file.write("[ui]\nnicklist_width = 30\n[[servers]]\nname = \"new\"\nhost = \"n\"\n[[servers]]\nname = \"irc.dotted\"\nhost = \"h\"\n")
        _ = run(client, "/save")
        let saved = try Config.load(path: file.path)
        #expect(saved.servers.map(\.identity.nick) == [nil, "me"])
        #expect(saved.ui.nicklistWidth == 30)
        // The next save doesn't bring old values back over the edit.
        _ = run(client, "/set ui.auto_windows off")
        _ = run(client, "/save")
        #expect(try Config.load(path: file.path).ui.nicklistWidth == 30)
    }

    @Test func aFileItCannotSaveToStaysAsItIs() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        _ = run(client, "/set ui.nicklist off")
        for broken in ["[ui]\nnicklst = true\n", "ui = { nicklist = true }\n"] {
            file.write(broken)
            #expect(run(client, "/save").first?.hasPrefix("Not saved: ") == true)
            #expect(try contents(file) == broken)
        }
        // Still there to save once the file is fixed.
        file.write(text)
        #expect(run(client, "/save").first?.hasPrefix("Saved to") == true)
    }

    @Test func savesThroughASymlinkAndMakesAMissingFile() throws {
        let file = ConfigFile()
        let client = try makeClient(file)
        let real = file.directory + "/real.toml"
        try FileManager.default.moveItem(atPath: file.path, toPath: real)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: real)
        _ = run(client, "/set ui.nicklist off")
        _ = run(client, "/save")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == real)
        #expect(try String(contentsOfFile: real, encoding: .utf8).contains("nicklist = false  # handy"))

        let new = file.directory + "/new/config.toml"
        client.environment.configPath = new
        _ = run(client, "/set ui.nicklist_width 20")
        _ = run(client, "/save")
        #expect(try String(contentsOfFile: new, encoding: .utf8) == "[ui]\nnicklist_width = 20\n")
        let mode = try FileManager.default.attributesOfItem(atPath: new)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func aClosedConfiguredWindowStaysClosed() throws {
        let client = try makeClient(ConfigFile(), text + "\n[[windows]]\nname = \"chat\"\nbuffers = [\"query:*/*\"]\n")
        client.closeWindow(try #require(client.windows.first { $0.name == "chat" }))
        _ = run(client, "/set ui.nicklist off")
        #expect(!client.windows.contains { $0.name == "chat" })
    }

    /// Every setting with a value can be set to what /set shows for it, so the table matches the parser.
    @Test func everySettingCanBeTypedBack() throws {
        let config = try Config.parse("""
        [identity]
        nick = "a"
        alt_nicks = ["b", "c d"]
        user = "u"
        realname = "Real Name"
        [notify]
        highlight_words = ["x", "y \\"z\\""]
        [[servers]]
        name = "s"
        host = "h"
        tls_client_cert = "c"
        tls_client_key = "k"
        channels = ["#a", "#b key"]
        nick = "n"
        alt_nicks = ["m"]
        user = "u"
        realname = "r"
        password_env = "P"
        sasl_password_command = "echo x"
        sasl_username = "me"
        perform = ["MODE $nick +i"]
        quit_message = "q"
        """)
        for setting in config.settings {
            guard setting.value != nil, setting.path.last != "perform" else { continue }
            let changed = try config.changing(setting, to: setting.parse(setting.shown))
            #expect(changed.setting(named: setting.name)?.value == setting.value, "\(setting.name)")
        }
        #expect(config.settings.filter { $0.value == nil }.map(\.name)
            == ["servers.s.password", "servers.s.password_command", "servers.s.sasl_password", "servers.s.sasl_password_env"])
    }

    @Test func completes() throws {
        let client = try makeClient(ConfigFile())
        func candidates(_ line: String) -> [String] {
            client.completionCandidates(for: String(line.split(separator: " ").last ?? ""), atStart: false, line: line,
                                        target: nil, server: nil)
        }
        #expect(candidates("/set ui.nickl") == ["ui.nicklist", "ui.nicklist_width"])
        #expect(candidates("/set ui.nicklist o") == ["on", "off"])
        #expect(candidates("/set notify.desktop b") == ["bell"])
        #expect(candidates("/set -d") == ["-default"])
        #expect(candidates("/set -default ctcp") == ["ctcp.version"])
    }
}
