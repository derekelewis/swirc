import Foundation
import IRCTestServer
import Testing
@testable import SwircCore

@Suite struct AliasExpansionTests {
    let context = AliasContext(nick: "me", channel: "#swift", target: "#swift")

    func expand(_ body: String, _ arguments: String) -> [String] {
        Aliases.expand(body, arguments: arguments, context: context)
    }

    @Test func positionalArguments() {
        #expect(expand("/msg $0 blah blah blah", "bob") == ["/msg bob blah blah blah"])
        #expect(expand("/msg $1 $0", "first second") == ["/msg second first"])
        // Missing words are empty, as in irssi.
        #expect(expand("/echo [$0] [$3]", "a b") == ["/echo [a] []"])
        // Only one digit is read: $10 is $1 followed by 0.
        #expect(expand("/echo $10", "a b") == ["/echo b0"])
    }

    @Test func rangesKeepTheTypedSpacing() {
        let typed = "a b  c d"
        #expect(expand("/echo $1-", typed) == ["/echo b  c d"])
        #expect(expand("/echo $1-2", typed) == ["/echo b  c"])
        #expect(expand("/echo $-1", typed) == ["/echo a b"])
        #expect(expand("/echo $*", typed) == ["/echo a b  c d"])
        #expect(expand("/echo $0-", typed) == ["/echo a b  c d"])
        #expect(expand("/echo $~", typed) == ["/echo d"])
        #expect(expand("/echo [$5-]", typed) == ["/echo []"])
        #expect(expand("/echo [$3-1]", typed) == ["/echo []"])
        #expect(expand("/echo $2-9", typed) == ["/echo c d"])
    }

    @Test func argumentsAreAppendedWhenNoneAreUsed() {
        #expect(expand("/msg NickServ", "identify secret") == ["/msg NickServ identify secret"])
        #expect(expand("/msg NickServ", "") == ["/msg NickServ"])
        // As in irssi, every command gets them.
        #expect(expand("/echo one;/echo two", "x") == ["/echo one x", "/echo two x"])
        // One use anywhere is enough to stop it.
        #expect(expand("/echo one;/echo $0", "x") == ["/echo one", "/echo x"])
        // $N, $C and $T are not arguments.
        #expect(expand("/mode $N", "+i") == ["/mode me +i"])
    }

    @Test func clientVariablesAndEscapes() {
        #expect(expand("/echo $N on $C ($T)", "") == ["/echo me on #swift (#swift)"])
        #expect(expand("/echo costs $$5", "") == ["/echo costs $5"])
        #expect(expand("/echo \\$0 is $0", "x") == ["/echo $0 is x"])
        #expect(expand("/echo a\\;b", "") == ["/echo a;b"])
        #expect(expand("/echo back\\\\slash", "") == ["/echo back\\slash"])
        // Unknown variables and other backslashes are left alone.
        #expect(expand("/echo $x \\n $", "") == ["/echo $x \\n $"])
    }

    @Test func semicolonsSeparateCommands() {
        #expect(expand("/part;  /window close", "") == ["/part", "/window close"])
        #expect(expand("/echo one ; /echo two", "") == ["/echo one", "/echo two"])
        // Empty commands are dropped and a missing / is added.
        #expect(expand("join #x;;", "") == ["/join #x"])
        // A command that expands to nothing at all is skipped.
        #expect(expand("$0;/echo b", "") == ["/echo b"])
    }

    @Test func argumentsAreNeverExpandedOrSplitAgain() {
        #expect(expand("/msg $0 $1-", "bob hi;/quit $1 $N") == ["/msg bob hi;/quit $1 $N"])
    }

    @Test func names() {
        #expect(Aliases.normalizedName("/A1") == "a1")
        #expect(Aliases.problem(withName: "a1") == nil)
        #expect(Aliases.problem(withName: "join") == nil)
        #expect(Aliases.problem(withName: "") != nil)
        #expect(Aliases.problem(withName: "alias") != nil)
        #expect(Aliases.problem(withName: "unalias") != nil)
        #expect(Aliases.problem(withName: "a;b") != nil)
        #expect(Aliases.problem(withName: "a$") != nil)
        #expect(Aliases.problem(withName: "a/b") != nil)
        #expect(Aliases.problem(withBody: "  ") != nil)
        #expect(Aliases.problem(withBody: "/echo a\nb") != nil)
    }
}

@Suite(.serialized) @MainActor struct AliasClientTests {
    func makeOfflineClient(statePath: String? = nil, configure: (inout Config) -> Void = { _ in }) -> Client {
        var config = Config()
        config.logging.enabled = false
        configure(&config)
        var environment = ClientEnvironment()
        environment.statePath = statePath
        let client = Client(config: config, environment: environment)
        client.start(autoconnect: false)
        return client
    }

    func temporaryStatePath() -> String {
        NSTemporaryDirectory() + "swirc-alias-\(UUID().uuidString)/state.json"
    }

    func statusTexts(_ client: Client) -> [String] { client.lines(.status).map(\.text) }

    @Test func defineRunListAndRemove() {
        let client = makeOfflineClient()
        client.type("/alias e /echo [$0] [$1-]")
        #expect(client.aliases["e"] == "/echo [$0] [$1-]")
        client.type("/e a b  c")
        #expect(statusTexts(client).contains("[a] [b  c]"))

        // Names are not case sensitive and a leading / is allowed.
        client.type("/alias /Shout /echo $*!")
        client.type("/SHOUT hey")
        #expect(statusTexts(client).contains("hey!"))

        client.type("/alias")
        let listing = statusTexts(client)
        #expect(listing.contains { $0.contains("/e") && $0.contains("/echo [$0] [$1-]") })
        #expect(listing.contains { $0.contains("/shout") && $0.contains("/echo $*!") })

        // /alias <prefix> lists the aliases starting with it.
        let before = client.lines(.status).count
        client.type("/alias sh")
        let filtered = statusTexts(client).dropFirst(before)
        #expect(filtered.contains { $0.contains("/shout") })
        #expect(!filtered.contains { $0.contains("/echo [$0]") })

        client.type("/unalias e")
        #expect(client.aliases["e"] == nil)
        client.type("/e x")
        #expect(client.lines(.status).last?.kind == .error)
        #expect(client.lines(.status).last?.text.contains("Unknown command /e") == true)

        // irssi's /alias -name removes too.
        client.type("/alias -shout")
        #expect(client.aliases.isEmpty)
    }

    @Test func rejectsBadNames() {
        let client = makeOfflineClient()
        client.type("/alias alias /echo no")
        #expect(client.aliases.isEmpty)
        #expect(client.lines(.status).last?.kind == .error)
        client.type("/unalias nothing")
        #expect(client.lines(.status).last?.kind == .error)
    }

    @Test func loopsAreStopped() {
        let client = makeOfflineClient()
        client.type("/alias a /b $*")
        client.type("/alias b /a $*")
        client.type("/a hi")
        #expect(client.lines(.status).last?.kind == .error)
        #expect(client.lines(.status).last?.text.contains("/a → /b → /a") == true)

        // An alias that names itself runs the built-in command, as in irssi.
        client.type("/alias echo /echo >> $*")
        client.type("/echo hi")
        #expect(statusTexts(client).last == ">> hi")
    }

    @Test func runawayExpansionIsCapped() {
        let client = makeOfflineClient()
        client.type("/alias f1 /f2;/f2;/f2;/f2")
        client.type("/alias f2 /f3;/f3;/f3;/f3")
        client.type("/alias f3 /f4;/f4;/f4;/f4")
        client.type("/alias f4 /echo z")
        let before = client.lines(.status).count
        client.type("/f1")
        let lines = client.lines(.status).dropFirst(before)
        #expect(lines.filter { $0.text == "z" }.count < Aliases.maxCommands)
        #expect(lines.filter { $0.kind == .error }.count == 1)
        #expect(lines.last?.text.contains("more than \(Aliases.maxCommands) commands") == true)
    }

    @Test func deepChainsAreCapped() {
        let client = makeOfflineClient()
        for i in 0...Aliases.maxDepth { client.type("/alias d\(i) /d\(i + 1)") }
        client.type("/alias d\(Aliases.maxDepth + 1) /echo bottom")
        client.type("/d0")
        #expect(!statusTexts(client).contains("bottom"))
        #expect(client.lines(.status).last?.kind == .error)
    }

    @Test func aliasesAreSavedBetweenRuns() throws {
        let path = temporaryStatePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let first = makeOfflineClient(statePath: path)
        first.type("/alias a1 /msg $0 blah blah blah")
        first.type("/notify add carol")

        let second = makeOfflineClient(statePath: path)
        #expect(second.aliases == ["a1": "/msg $0 blah blah blah"])
        #expect(second.notifyNicks == ["carol"])
        second.type("/unalias a1")

        let third = makeOfflineClient(statePath: path)
        #expect(third.aliases.isEmpty)
    }

    @Test func configAliasesCanBeChangedAndRemoved() throws {
        let path = temporaryStatePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        let configure: (inout Config) -> Void = { $0.aliases = ["ns": "/msg NickServ $*", "cs": "/msg ChanServ $*"] }
        let first = makeOfflineClient(statePath: path, configure: configure)
        #expect(first.aliases == ["ns": "/msg NickServ $*", "cs": "/msg ChanServ $*"])
        first.type("/unalias ns")
        first.type("/alias cs /msg ChanServ op $*")

        let second = makeOfflineClient(statePath: path, configure: configure)
        #expect(second.aliases == ["cs": "/msg ChanServ op $*"])
        // Defining it again brings back a removed config alias; setting it to the config's own
        // text drops the saved copy, so later edits to the config take effect.
        second.type("/alias ns /msg NickServ $*")
        second.type("/alias cs /msg ChanServ $*")
        #expect(second.state.aliases.isEmpty)
        #expect(second.state.aliasesRemoved.isEmpty)
        #expect(second.aliases == ["ns": "/msg NickServ $*", "cs": "/msg ChanServ $*"])
    }

    @Test func stateFromBeforeAliasesStillLoads() throws {
        let path = temporaryStatePath()
        defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(#"{"ignores":["spammer"],"notifyAdded":["dave"],"notifyRemoved":[]}"#.utf8).write(to: URL(fileURLWithPath: path))
        let state = PersistentState.load(path: path)
        #expect(state.ignores == ["spammer"])
        #expect(state.notifyAdded == ["dave"])
        #expect(state.aliases.isEmpty)
    }

    @Test func completesAliasNames() {
        let client = makeOfflineClient { $0.aliases = ["a1": "/echo hi"] }
        #expect(client.completionCandidates(for: "/a", atStart: true).contains("/a1"))
        #expect(client.completionCandidates(for: "/a", atStart: true).contains("/away"))
        client.editor.setText("/unalias ")
        #expect(client.completionCandidates(for: "a", atStart: false) == ["a1"])
    }

    @Test func helpExplainsAliases() {
        let client = makeOfflineClient { $0.aliases = ["a1": "/msg $0 hi"] }
        client.type("/help a1")
        #expect(statusTexts(client).contains { $0.contains("/msg $0 hi") })
        client.type("/help alias")
        #expect(statusTexts(client).contains { $0.contains("$1-") })
    }

    @Test func sendsThroughTheServer() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let (client, _) = makeClient(port: server.port) { config in
            config.aliases = ["hello": "/join #c"]
            config.servers[0].perform = ["/hello"]
        }
        defer { await client.shutdown() }
        client.start()
        // Aliases work in perform lines.
        #expect(await eventually { client.servers["test"]?.channel("#c")?.joined == true })

        let channel = BufferID.channel(server: "test", name: "#c")
        let window = try #require(client.windows(containing: channel).first)
        client.focus(window)
        client.type("/alias a1 /msg $0 blah blah blah")
        client.type("/a1 bob")
        #expect(await received(server, "PRIVMSG bob :blah blah blah"))

        client.type("/alias hi /say hi $C, I am $N")
        client.type("/hi")
        #expect(await received(server, "PRIVMSG #c :hi #c, I am me"))
    }
}
