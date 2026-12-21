import Foundation
import Testing
@testable import SwircCore

@Suite struct ConfigTests {
    @Test func sampleConfigParses() throws {
        let config = try Config.parse(Config.sample)
        #expect(config.servers.count == 1)
        #expect(config.servers[0].name == "libera")
        #expect(config.servers[0].sasl?.mechanism == .plain)
        #expect(config.notify.nicks == ["friend1", "friend2"])
        #expect(config.ui.newQueriesPerMinute == 5)
        #expect(config.notify.desktopPerMinute == 5)
        #expect(config.ctcp.version == false)
    }

    @Test func backfillLines() throws {
        #expect(Config().logging.backfillLines == 100)
        #expect(try Config.parse(Config.sample).logging.backfillLines == 100)
        #expect(try Config.parse("[logging]\nbackfill_lines = 0").logging.backfillLines == 0)
        #expect(throws: ConfigError.self) { try Config.parse("[logging]\nbackfill_lines = -1") }
        #expect(throws: ConfigError.self) { try Config.parse("[logging]\nbackfill_lines = 1000000") }
    }

    @Test func ctcpVersionSetting() throws {
        #expect(Config().ctcp.version == false)
        #expect(try Config.parse("[ctcp]\nversion = true").ctcp.version)
        #expect(throws: ConfigError.self) { try Config.parse("[ctcp]\nversion = \"yes\"") }
        #expect(throws: ConfigError.self) { try Config.parse("[ctcp]\ntime = false") }
    }

    @Test func floodLimits() throws {
        let config = try Config.parse("""
        [ui]
        new_queries_per_minute = 0
        [notify]
        desktop_per_minute = 12
        """)
        #expect(config.ui.newQueriesPerMinute == 0)
        #expect(config.notify.desktopPerMinute == 12)
        #expect(throws: ConfigError.self) { try Config.parse("[ui]\nnew_queries_per_minute = -1") }
        #expect(throws: ConfigError.self) { try Config.parse("[notify]\ndesktop_per_minute = \"many\"") }
    }

    @Test func pasteSettings() throws {
        #expect(Config().ui.pasteConfirmLines == 1)
        #expect(Config().ui.pasteDetectMilliseconds == 20)
        let config = try Config.parse("[ui]\npaste_confirm_lines = 5\npaste_detect_ms = 0")
        #expect(config.ui.pasteConfirmLines == 5)
        #expect(config.ui.pasteDetectMilliseconds == 0)
        #expect(throws: ConfigError.self) { try Config.parse("[ui]\npaste_detect_ms = 5000") }
        #expect(throws: ConfigError.self) { try Config.parse("[ui]\npaste_confirm_lines = 0") }
    }

    @Test func serverIdentityOverridesGlobalDefaults() throws {
        let config = try Config.parse("""
        [identity]
        nick = "global"
        user = "guser"
        realname = "Global Name"

        [[servers]]
        name = "one"
        host = "irc.one.net"

        [[servers]]
        name = "two"
        host = "irc.two.net"
        port = 6667
        tls = false
        nick = "special"
        realname = "Special Name"
        """)
        let one = config.resolvedIdentity(for: config.servers[0])
        #expect(one.nick == "global")
        #expect(one.user == "guser")
        #expect(one.realname == "Global Name")
        #expect(one.alternateNicks == ["global_", "global__"])
        #expect(config.servers[0].port == 6697)
        #expect(config.servers[0].tls)

        let two = config.resolvedIdentity(for: config.servers[1])
        #expect(two.nick == "special")
        #expect(two.user == "guser")
        #expect(two.realname == "Special Name")
        #expect(config.servers[1].port == 6667)
        #expect(!config.servers[1].tls)
    }

    @Test func autojoinEntriesCarryKeys() throws {
        let config = try Config.parse("""
        [[servers]]
        name = "x"
        host = "irc.x.net"
        channels = ["#open", "#secret hunter2"]
        """)
        let autojoin = config.servers[0].autojoin
        #expect(autojoin.map(\.name) == ["#open", "#secret"])
        #expect(autojoin.map(\.key) == [nil, "hunter2"])
    }

    @Test(arguments: [
        ("[ui]\nnicklst = true", "nicklst"),
        ("[[servers]]\nname = \"a\"", "host is required"),
        ("[[servers]]\nname = \"a\"\nhost = \"h\"\nsasl_mechanism = \"plain\"", "needs sasl_password"),
        ("[[servers]]\nname = \"a\"\nhost = \"h\"\nsasl_password = \"x\"", "sasl_mechanism is missing"),
        ("[[servers]]\nname = \"a\"\nhost = \"h\"\npassword = \"x\"\npassword_env = \"Y\"", "use only one"),
        ("[[servers]]\nname = \"a\"\nhost = \"h\"\n[[servers]]\nname = \"A\"\nhost = \"i\"", "more than one server"),
        ("[[windows]]\nname = \"w\"\nbuffers = [\"bogus\"]", "not a valid pattern"),
        ("[notify]\ndesktop = \"loud\"", "osc777"),
        ("[ui]\nnicklist_width = 400", "nicklist_width"),
        ("[aliases]\nns = 3", "aliases.ns: expected a string"),
        ("[aliases]\nalias = \"/echo\"", "aliases.alias"),
        ("[aliases]\nns = \"  \"", "needs a command"),
        ("[aliases]\nns = \"/echo a\\n/quit\"", "one line"),
        ("[aliases]\nns = \"/a\"\nNS = \"/b\"", "more than once"),
    ])
    func rejectsBadConfig(text: String, expected: String) {
        do {
            _ = try Config.parse(text)
            Issue.record("expected an error containing \(expected)")
        } catch {
            #expect("\(error)".contains(expected), "\(error)")
        }
    }

    @Test func aliasesParse() throws {
        let config = try Config.parse("""
        [aliases]
        ns = "/msg NickServ $*"
        Slap = "/me slaps $0 around a bit with a large trout"
        semi = '/echo a\\;b'
        """)
        #expect(config.aliases == [
            "ns": "/msg NickServ $*",
            "slap": "/me slaps $0 around a bit with a large trout",
            "semi": "/echo a\\;b",
        ])
    }

    @Test func secretsResolveFromEnvironmentAndCommands() throws {
        #expect(try Secret.plain("a").resolve() == "a")
        #expect(try Secret.command("printf 'from-command\\n'").resolve() == "from-command")
        // The strings are passed to libc as C strings that live for the call; setenv copies them.
        unsafe setenv("SWIRC_TEST_SECRET", "from-env", 1)
        #expect(try Secret.environment("SWIRC_TEST_SECRET").resolve() == "from-env")
        #expect(throws: ConfigError.self) { try Secret.environment("SWIRC_TEST_UNSET_VARIABLE").resolve() }
        #expect(throws: ConfigError.self) { try Secret.command("exit 3").resolve() }
    }

    @Test func warnsAboutReadablePlainPasswords() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("swirc-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.toml").path
        let text = "[[servers]]\nname = \"a\"\nhost = \"h\"\npassword = \"pw\"\n"
        _ = FileManager.default.createFile(atPath: file, contents: Data(text.utf8), attributes: [.posixPermissions: 0o644])
        #expect(try Config.load(path: file).warnings.count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        #expect(try Config.load(path: file).warnings.isEmpty)
    }
}
