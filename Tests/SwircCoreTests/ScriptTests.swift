import Foundation
import IRCProtocol
import IRCTestServer
import Testing
@testable import SwircCore

/// A client with a scripts folder and a state folder of its own.
@MainActor
final class ScriptFixture {
    let client: Client
    let folder: String

    init(port: Int = 1, channels: [String] = ["#a", "#b"], load: [String: String] = [:], config text: String = "",
         configure: (inout Config) -> Void = { _ in }) throws {
        let folder = NSTemporaryDirectory() + "swirc-scripts-" + UUID().uuidString
        self.folder = folder
        try FileManager.default.createDirectory(atPath: folder + "/config/scripts", withIntermediateDirectories: true)
        (client, _) = makeClient(port: port, channels: channels) { config in
            config.logging.directory = folder + "/logs"
            configure(&config)
        }
        client.environment.configPath = folder + "/config/config.toml"
        client.environment.statePath = folder + "/state/state.json"
        for (name, source) in load { try write(name, source) }
        if !text.isEmpty { try text.write(toFile: folder + "/config/config.toml", atomically: true, encoding: .utf8) }
    }

    func write(_ name: String, _ source: String) throws {
        try source.write(toFile: "\(folder)/config/scripts/\(name).lua", atomically: true, encoding: .utf8)
    }

    /// Loads a script and fails the test when it has a mistake.
    func load(_ name: String, _ source: String) throws {
        try write(name, source)
        try client.loadScript(name)
    }

    func file(_ path: String) -> String? { try? String(contentsOfFile: folder + "/state/scripts/" + path, encoding: .utf8) }

    var status: [String] { client.lines(.status).map(\.text) }
    var server: ServerState { client.servers["test"]! }

    /// Makes `test` look connected, with us in #a, without a network.
    func pretendConnected() {
        if client.servers["test"] == nil { client.start(autoconnect: false) }
        client.handle(.session(.registered(nick: "me")), server: "test")
        receive(":me!me@my.host JOIN #a")
        receive(":irc.test 353 me = #a :@me +alice!al@alice.example bob!bo@bob.example")
        receive(":irc.test 366 me #a :End")
    }

    func receive(_ line: String) {
        client.handle(.session(.message(IRCMessage(parsing: line)!)), server: "test")
    }

    func remove() { try? FileManager.default.removeItem(atPath: folder) }
}

/// Waits until the test server has received `line` exactly `times` times.
private func received(_ server: TestIRCServer, _ line: String, times: Int) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await server.state.receivedLines.filter({ $0 == line }).count == times { return true }
        try? await Task.sleep(for: .milliseconds(15))
    }
    return false
}

@Suite(.serialized) @MainActor struct ScriptTests {
    let a = BufferID.channel(server: "test", name: "#a")

    // MARK: Loading

    @Test func loadsAtStartAndManagesScripts() throws {
        let fixture = try ScriptFixture(load: [
            "hello": "swirc.print('hello from ' .. swirc.server('TEST').name)\nswirc.command('hi', function(c) c:print('hi ' .. c.text) end)",
            "broken": "local x\nx.y = 1",
            "syntax": "if then",
        ]) { $0.scripts.load = ["hello", "broken", "syntax", "missing"] }
        defer { fixture.remove() }
        let client = fixture.client
        client.start(autoconnect: false)
        #expect(fixture.status.contains("hello from test"))
        #expect(fixture.status.contains("Script broken not loaded: broken.lua:2: attempt to index a nil value (local 'x')"))
        #expect(fixture.status.contains { $0.hasPrefix("Script syntax not loaded: syntax.lua:1:") })
        #expect(fixture.status.contains { $0.hasPrefix("Can't read the script") && $0.hasSuffix("missing.lua") })
        #expect(client.scripts.loaded.map(\.name) == ["hello"])

        client.submit("/hi there you")
        #expect(fixture.status.last == "hi there you")
        client.submit("/script")
        #expect(fixture.status.suffix(2) == ["hello: /hi", "Not loaded: broken, syntax"])
        #expect(client.completionCandidates(for: "/hi", atStart: true) == ["/hi"])
        #expect(client.completionCandidates(for: "b", atStart: false, line: "/script load b", target: nil, server: nil) == ["broken"])

        try fixture.write("hello", "swirc.command('hey', { usage = '<nick>', help = 'Says hey' }, function(c) c:usage() end)")
        client.submit("/script reload hello")
        #expect(fixture.status.last == "Reloaded hello")
        client.submit("/hi")
        #expect(fixture.status.last?.hasPrefix("Unknown command /hi") == true)
        client.submit("/hey")
        #expect(fixture.status.last == "Usage: /hey <nick>")
        client.submit("/help hey")
        #expect(fixture.status.last?.contains("Says hey") == true)

        client.submit("/script unload hello")
        #expect(client.scripts.loaded.isEmpty && client.scripts.commands.isEmpty)
        client.submit("/script load ../../etc/passwd")
        #expect(fixture.status.last?.contains("is not a script name") == true)
        client.submit("/script load hello hello")
        #expect(fixture.status.last == "hello is already loaded; /script reload hello loads it again")
    }

    @Test func aScriptCantReloadItselfWhileItLoads() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.client.start(autoconnect: false)
        try fixture.load("me", "swirc.server('test'):run('/script reload me')\nswirc.print('loaded once')")
        #expect(fixture.client.lines(.server("test")).last?.text == "me is still loading")
        #expect(fixture.status.filter { $0 == "loaded once" }.count == 1)
        fixture.client.submit("/script reload me")
        #expect(fixture.status.filter { $0 == "loaded once" }.count == 2)
    }

    @Test func commandNamesCantClash() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.client.start(autoconnect: false)
        try fixture.load("one", "swirc.command('mine', function() end)")
        try fixture.write("two", "swirc.command('mine', function() end)")
        #expect(throws: (any Error).self) { try fixture.client.loadScript("two") }
        try fixture.write("three", "\nswirc.command('join', function() end)")
        fixture.client.submit("/script load three")
        #expect(fixture.status.last == "Script three not loaded: three.lua:2: /join is one of swirc's own commands")
    }

    @Test func requiresOtherFilesButHasNoWayToExit() throws {
        let fixture = try ScriptFixture(load: ["shared": "return { word = 'shared word' }"])
        defer { fixture.remove() }
        fixture.client.start(autoconnect: false)
        try fixture.load("main", "print(require('shared').word, 1, nil)\nprint(pcall(os.exit))\nio.write('not on the screen')")
        #expect(fixture.status.contains("shared word\t1\tnil"))
        #expect(fixture.status.contains { $0.hasPrefix("false\t") && $0.contains("can't end swirc") })
    }

    // MARK: Events

    @Test func hearsEvents() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        try fixture.load("log", """
        local function name(x) return x and (x.nick or x.name) or "-" end
        for _, event in ipairs { "join", "part", "quit", "kick", "nick", "mode", "topic", "message", "notice", "invite", "away", "host", "disconnect" } do
          swirc.on(event, function(e)
            local extra = e.old or (e.by and e.by.nick) or (e.channels and #e.channels .. e.channels[1].name) or (e.action and "action") or ""
            swirc.print(table.concat({ event, e.server.name, name(e.channel), name(e.user), e.user and e.user.host or "", e.text or "", extra }, "|"))
          end)
        end
        swirc.on("raw", function(e) if e.command == "WALLOPS" then swirc.print("raw " .. e.params[1] .. " " .. e.user.nick) end end)
        """)
        for line in [
            ":carol!ca@carol.example JOIN #a",
            ":carol!ca@carol.example PRIVMSG #a :hello",
            ":carol!ca@carol.example PRIVMSG me :\u{01}ACTION waves\u{01}",
            ":carol!ca@carol.example PRIVMSG me :\u{01}VERSION\u{01}",
            ":me!me@my.host PRIVMSG #a :my own words",
            ":carol!ca@carol.example NOTICE #a :note",
            ":carol!ca@carol.example NICK caz",
            ":caz!ca@carol.example CHGHOST new hidden.example",
            ":caz!new@hidden.example AWAY :lunch",
            ":alice!al@alice.example TOPIC #a :news",
            ":alice!al@alice.example MODE #a +v caz",
            ":alice!al@alice.example INVITE me #secret",
            ":caz!new@hidden.example PART #a :bye",
            ":bob!bo@bob.example QUIT :gone",
            ":alice!al@alice.example KICK #a me :out",
            ":irc.test WALLOPS :attention",
        ] { fixture.receive(line) }
        fixture.client.handle(.session(.motdFinished), server: "test")
        fixture.client.handle(.disconnected(reason: "timeout", reconnectIn: nil), server: "test")
        #expect(fixture.status.filter { $0.contains("|") || $0.hasPrefix("raw") } == [
            "join|test|#a|carol|carol.example||",
            "message|test|#a|carol|carol.example|hello|",
            "message|test|-|carol|carol.example|waves|action",
            "notice|test|#a|carol|carol.example|note|",
            "nick|test|-|caz|carol.example||carol",
            "host|test|-|caz|hidden.example||",
            "away|test|-|caz|hidden.example|lunch|",
            "topic|test|#a|alice|alice.example|news|",
            "mode|test|#a|alice|alice.example|+v caz|",
            "invite|test|#secret|alice|alice.example||",
            "part|test|#a|caz|hidden.example|bye|",
            "quit|test|-|bob|bob.example|gone|1#a",
            "kick|test|#a|me|my.host|out|alice",
            "raw attention irc.test",
            "disconnect|test|-|-||timeout|",
        ])
    }

    @Test func everyConnectHasItsDisconnect() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let fixture = try ScriptFixture(port: server.port, load: ["link": """
        swirc.on("connect", function(e) print("up", e.server.connected) end)
        swirc.on("disconnect", function(e) print("down", e.server.connected) end)
        """]) {
            $0.scripts.load = ["link"]
            $0.servers[0].reconnect = true
        }
        defer { fixture.remove() }
        let client = fixture.client
        defer { await client.shutdown() }
        func heard() -> [String] { fixture.status.filter { $0.hasPrefix("up") || $0.hasPrefix("down") } }
        client.start()
        #expect(await eventually { heard() == ["up\ttrue"] })
        client.type("/reconnect test")
        #expect(await eventually { heard() == ["up\ttrue", "down\tfalse", "up\ttrue"] })
        client.removeServer(fixture.server)
        #expect(heard() == ["up\ttrue", "down\tfalse", "up\ttrue", "down\tfalse"])
    }

    @Test func aKickOfUsSaysWhoDidIt() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        fixture.receive(":irc.test MODE #a +o alice")
        try fixture.load("kicked", "swirc.on('kick', function(e) print(e.by.nick, e.by.op, e.by.voice) end)")
        fixture.receive(":alice!al@alice.example KICK #a me :out")
        #expect(fixture.status.last == "alice\ttrue\ttrue")
    }

    @Test func hostsOutliveANamesRefresh() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        fixture.receive(":irc.test 353 me = #a :me @alice dave")
        fixture.receive(":irc.test 366 me #a :End")
        let members = try #require(fixture.server.channel("#a")?.members)
        #expect(members.keys.sorted() == ["alice", "dave", "me"])
        #expect(members["alice"]?.host == "alice.example")
        #expect(members["alice"]?.prefixes == "@")
    }

    @Test func badNumbersAreHarmless() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        try fixture.load("numbers", """
        swirc.command("odd", { usage = "<n>" }, function(c)
          for _, n in ipairs { math.huge, -math.huge, 0/0, 1e300, 1.5 } do
            c.out = n
            c:print("still here")
            c:usage()
          end
          local handle = swirc.on("join", function() end)
          handle.id = 0/0
          handle:remove()
        end)
        """)
        fixture.client.submit("/odd")
        #expect(fixture.status.filter { $0 == "still here" }.count == 5)
    }

    @Test func mistakesStopOneHandlerAndAreShownOnce() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        try fixture.load("bad", """
        swirc.on("message", function(e) e.nothing.here = 1 end)
        local slow = 0
        swirc.on("message", function(e) slow = slow + 1 if slow == 2 then while true do end end end)
        local handle
        handle = swirc.on("message", function(e) swirc.print("heard " .. e.text .. slow) if e.text == "two" then handle:remove() end end)
        """)
        for word in ["one", "two", "three", "four"] { fixture.receive(":bob!bo@bob.example PRIVMSG #a :\(word)") }
        #expect(fixture.status.filter { $0.hasPrefix("Script bad: bad.lua:1:") }.count == 1)
        #expect(fixture.status.filter { $0.contains("it ran for more than 2 seconds") && $0.contains("bad.lua:3") }.count == 1)
        #expect(fixture.status.filter { $0.hasPrefix("heard") } == ["heard one1", "heard two2"])
        #expect(fixture.client.lines(a).suffix(4).map(\.text) == ["one", "two", "three", "four"])

        try fixture.write("typo", "\n\nswirc.on('massage', function() end)")
        fixture.client.submit("/script load typo")
        #expect(fixture.status.last?.hasPrefix("Script typo not loaded: typo.lua:3: there is no \"massage\"; use one of connect,") == true)
    }

    // MARK: Objects

    @Test func objectsKnowChannelsAndUsers() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        try fixture.load("objects", """
        local server = swirc.server("test")
        local channel = server:channel("#A")
        local function nicks(users) local t = {} for i, u in ipairs(users) do t[i] = u.nick end table.sort(t) return table.concat(t, " ") end
        assert(server == swirc.servers()[1] and channel == server:channels()[1])
        assert(server.nick == "me" and server.connected and server.me.host == "my.host" and server.me.me)
        assert(tostring(channel) == "#a" and channel.server == server and channel.joined and channel.topic == nil)
        assert(channel.me.op and not channel.me.voice and channel.me.prefix == "@")
        assert(nicks(channel:users()) == "alice bob me", nicks(channel:users()))
        assert(nicks(swirc.users("*!*@*.example")) == "alice bob")
        assert(nicks(server:users("b*")) == "bob")
        local alice = channel:user("ALICE")
        assert(alice.voice and not alice.op and not alice.me and alice.user == "al")
        assert(alice == server:user("alice") and alice ~= channel:user("bob") and not server:user("alice").voice)
        assert(alice:matches("al*!*@*.example") and not alice:matches("bob"))
        assert(alice:channels()[1] == channel)
        assert(channel:user("nobody") == nil and server:channel("#zzz") == nil and swirc.server("zzz") == nil)
        kept = { server, channel, alice }
        swirc.command("late", function() print(channel.joined, #channel:users(), channel.name) channel:say("hi") end)
        channel:print("one\\ntwo")
        """)
        #expect(fixture.client.lines(a).suffix(2).map(\.text) == ["one", "two"])
        fixture.receive(":me!me@my.host PART #a")
        fixture.client.submit("/late")
        #expect(fixture.status.suffix(2) == ["false\t0\t#a", "Script objects: objects.lua:18: you are not on #a"])
    }

    @Test func actsOnTheServer() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let fixture = try ScriptFixture(port: server.port, load: ["act": """
        swirc.command("act", function(c)
          c.channel:say("said")
          c.channel:action("acts")
          c.channel:op("x", c.channel.me, "y", "z")
          c.channel:kick(c.channel.me, "why not")
          c.server:send("PRIVMSG", "someone", "raw text")
          c.server:join("new", "key")
          c.channel:run("/topic better topic")
        end)
        swirc.on("message", function(e) if not e.channel then e.user:say("got " .. e.text) end end)
        """]) { $0.scripts.load = ["act"] }
        defer { fixture.remove() }
        let client = fixture.client
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        client.focusWindow(number: 2)
        client.type("/act")
        for line in ["PRIVMSG #a said", "PRIVMSG #a :\u{01}ACTION acts\u{01}", "KICK #a me :why not",
                     "PRIVMSG someone :raw text", "JOIN #new key", "TOPIC #a :better topic"] {
            #expect(await received(server, line), "\(line)")
        }
        #expect(await server.state.receivedLines.contains { $0.hasPrefix("MODE #a +ooo x me y") })
        let bob = await Peer.connect(nick: "bob", server: server)
        bob.send("PRIVMSG me :psst")
        #expect(await received(server, "PRIVMSG bob :got psst"))
        #expect(await eventually { client.lines(.query(server: "test", nick: "bob")).map(\.text).suffix(2) == ["psst", "got psst"] })
    }

    @Test func remembersTheKeyAfterAKick() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        fixture.receive(":alice!al@alice.example MODE #a +k sesame")
        try fixture.load("key", """
        local kicked
        swirc.on('kick', function(e) if e.user.me then kicked = e.channel print(kicked.key, kicked.joined) end end)
        swirc.command('key', function() print(kicked.key) end)
        """)
        fixture.receive(":alice!al@alice.example KICK #a me :out")
        #expect(fixture.status.last == "sesame\tfalse")
        // Closing the window doesn't lose it.
        fixture.client.closeBuffer(a)
        fixture.client.submit("/key")
        #expect(fixture.status.last == "sesame")
    }

    // MARK: Timers

    @Test func runsTimersUntilUnloaded() async throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.client.start(autoconnect: false)
        try fixture.load("timers", """
        local n = 0
        swirc.after(0, function() swirc.print("once") end)
        swirc.after(0.05, function() swirc.print("never") end):remove()
        swirc.every(0.1, function() n = n + 1 swirc.print("tick " .. n) end)
        """)
        #expect(await eventually { fixture.status.contains("tick 3") })
        #expect(fixture.status.filter { $0 == "once" }.count == 1)
        #expect(!fixture.status.contains("never"))
        fixture.client.submit("/script unload timers")
        let count = fixture.status.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.status.count == count)
    }

    @Test func aScriptCanUnloadItselfAndCallsDontRunAway() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        try fixture.load("selfish", """
        swirc.command("bye", function(c) c.server:run("/script unload selfish") swirc.print("last words") end)
        swirc.command("again", function(c) c.server:run("/again") end)
        """)
        fixture.client.submit("/again")
        #expect(fixture.client.lines(.server("test")).contains { $0.text.contains("more than 10 deep") })
        fixture.client.submit("/bye")
        #expect(fixture.status.last == "last words")
        #expect(fixture.client.scripts.loaded.isEmpty)

        // What it registers after that would stay behind.
        for call in ["swirc.every(1, print)", "swirc.on('join', print)", "swirc.command('left', print)"] {
            try fixture.load("selfish", "swirc.command('bye', function(c) c.server:run('/script unload selfish') \(call) end)")
            fixture.client.submit("/bye")
            #expect(fixture.client.scripts.handlers.isEmpty)
            #expect(fixture.client.scripts.commands.isEmpty)
        }
        #expect(fixture.client.lines(.server("test")).filter { $0.text.contains("no longer loaded") }.count
                + fixture.status.filter { $0.contains("no longer loaded") }.count == 3)
    }

    // MARK: Filters

    @Test func filtersWhatIsShownAndSent() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let fixture = try ScriptFixture(port: server.port)
        defer { fixture.remove() }
        let client = fixture.client
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        try fixture.load("first", """
        swirc.filter("message", function(e)
          if e.text == "drop me" then return false end
          e.text = swirc.strip(e.text):gsub("cat", "dog")
        end)
        swirc.filter("send", function(e)
          if e.text == "secret" then return false end
          e.text = e.text .. (e.action and " (action)" or "") .. "!"
        end)
        """)
        try fixture.load("second", """
        swirc.filter("message", function(e) e.text = e.text .. " +" .. e.user.nick .. "\\n" end)
        swirc.filter("message", function(e) error("oops") end)
        swirc.on("message", function(e) if e.channel then swirc.print("saw " .. e.text) e.channel:say("script text") end end)
        """)
        fixture.receive(":zed!z@zed.example PRIVMSG me :drop me")
        #expect(client.buffers[.query(server: "test", nick: "zed")] == nil)
        fixture.receive(":zed!z@zed.example PRIVMSG #a :\u{02}cat\u{02} person")
        #expect(client.lines(a).suffix(2).map(\.text) == ["dog person +zed ", "script text"])
        #expect(fixture.status.contains("saw dog person +zed "))

        client.focusWindow(number: 2)
        client.type("secret")
        client.type("hello")
        client.type("/me waves")
        client.type("/msg #b there")
        client.type("/notice #b secret")
        client.type("/notice #b note")
        for line in ["PRIVMSG #a :script text", "PRIVMSG #a hello!", "PRIVMSG #a :\u{01}ACTION waves (action)!\u{01}", "PRIVMSG #b there!", "NOTICE #b note!"] {
            #expect(await received(server, line), "\(line)")
        }
        #expect(await !server.state.receivedLines.contains { $0.contains("secret") })
    }

    // MARK: Settings

    @Test func settingsWorkWithSetSaveAndReload() throws {
        let text = """
        quit_message = "bye" # kept

        [scripts]
        load = ["rejoin"]

        [scripts.rejoin]
        delay = 10
        dealy = 3
        names = "not a list"
        """
        let fixture = try ScriptFixture(load: ["rejoin": """
        local delay = swirc.setting("delay", 5, "Seconds to wait")
        local names = swirc.setting("names", { "a", "b" })
        local loud = swirc.setting("loud", false)
        swirc.command("show", function(c) c:print(delay(), table.concat(names(), ","), loud()) end)
        """, "other": "swirc.print('other is here')"], config: text) { $0.servers = [] }
        defer { fixture.remove() }
        let client = fixture.client
        client.start(autoconnect: false)
        client.submit("/reload")
        #expect(client.scripts.loaded.map(\.name) == ["rejoin"])
        #expect(fixture.status.contains("scripts.rejoin.dealy: the script has no such setting"))
        #expect(fixture.status.contains { $0.hasPrefix("scripts.rejoin.names: expected a value like") })
        client.submit("/show")
        #expect(fixture.status.last == "10\ta,b\tfalse")

        client.submit("/set scripts.rejoin.delay soon")
        #expect(fixture.status.last?.hasPrefix("Not changed: scripts.rejoin.delay: expected a number") == true)
        client.submit("/set scripts.rejoin.delay 20")
        client.submit("/set scripts.rejoin.names x \"y z\"")
        client.submit("/set scripts.rejoin.loud on")
        client.submit("/set scripts.load rejoin other")
        #expect(fixture.status.contains("other is here"))
        client.submit("/show")
        #expect(fixture.status.last == "20\tx,y z\ttrue")
        client.submit("/set scripts.rejoin.delay")
        #expect(fixture.status.last == "  Seconds to wait")
        client.submit("/save")
        #expect(fixture.status.last?.hasPrefix("Saved to") == true)
        let saved = try String(contentsOfFile: fixture.folder + "/config/config.toml", encoding: .utf8)
        #expect(saved.contains("quit_message = \"bye\" # kept") && saved.contains("delay = 20") && saved.contains("loud = true"))

        // Taken out of the file, a script is unloaded, and its settings are the file's again.
        try text.replacingOccurrences(of: "[\"rejoin\"]", with: "[\"rejoin\"]").write(
            toFile: fixture.folder + "/config/config.toml", atomically: true, encoding: .utf8)
        client.submit("/reload")
        #expect(client.scripts.loaded.map(\.name) == ["rejoin"])
        client.submit("/show")
        #expect(fixture.status.last == "10\ta,b\tfalse")
    }

    @Test func rejectsBadScriptTables() {
        #expect(throws: ConfigError.self) { try Config.parse("[scripts]\nload = [\"../x\"]") }
        #expect(throws: ConfigError("scripts.rejoin: expected a table, got an integer")) { try Config.parse("[scripts]\nrejoin = 5") }
    }

    // MARK: Files

    @Test func keepsStoresAndFiles() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        let client = fixture.client
        client.start(autoconnect: false)
        let source = """
        local seen = swirc.store("seen")
        seen.count = (seen.count or 0) + 1
        seen.list = seen.list or { 1.5, "two", { deep = true } }
        swirc.print("count " .. seen.count .. " " .. #seen.list .. tostring(seen.list[3].deep))
        local path = swirc.path("notes.txt")
        for line in io.lines(path) do swirc.print("note " .. line) end
        file = io.open(path, "a")
        file:write("line " .. seen.count .. "\\n")
        print(pcall(swirc.path, "../escape"))
        """
        try fixture.load("keeper", source)
        #expect(fixture.status.contains("count 1 3true"))
        #expect(fixture.status.contains { $0.contains("can't be a file name") })
        // Unloading saves, and closes files that were left open.
        client.submit("/script reload")
        #expect(fixture.status.contains("count 2 3true"))
        #expect(fixture.status.contains("note line 1"))
        client.submit("/script unload keeper")
        #expect(fixture.file("keeper/seen.json") == #"{"count":2,"list":[1.5,"two",{"deep":true}]}"#)
        let mode = try FileManager.default.attributesOfItem(atPath: fixture.folder + "/state/scripts/keeper/seen.json")[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        // A damaged file is left for its owner to mend.
        try "{oops".write(toFile: fixture.folder + "/state/scripts/keeper/seen.json", atomically: true, encoding: .utf8)
        client.submit("/script load keeper")
        #expect(fixture.status.last?.contains("is damaged") == true)
        #expect(fixture.file("keeper/seen.json") == "{oops")
        try fixture.load("odd", "local s = swirc.store('odd') s.bad = function() end")
        client.submit("/script unload odd")
        #expect(fixture.status.contains("Script odd: the store odd is not saved: it has a function in it"))
    }

    @Test func readsPastLogs() async throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.client.start(autoconnect: false)
        for (path, text) in [
            ("test/#a/2026-01-02.log", "10:00:00 <@bob> later\n10:00:02 * bob waves\n"),
            ("test/#b/2026-01-02.log", "10:00:01 -!- carol [ca@carol.example] has joined #b\n"),
            ("test/#b/2026-01-01.log", "09:00:00 -bob- first\n"),
            ("old/#x/2026-01-03.log", "09:00:00 <zed> last\nnot a line of swirc's\n"),
            ("@status/2026-01-01.log", "09:00:00 -!- not this\n"),
        ] {
            let file = fixture.folder + "/logs/" + path
            try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: file, atomically: true, encoding: .utf8)
        }
        try fixture.load("history", """
        swirc.logs(function(l) print(l.server, l.buffer, l.kind, l.nick, l.text, os.date("%d %H:%M:%S", l.time)) end,
                   function() print("done") end)
        """)
        #expect(await eventually { fixture.status.last == "done" })
        #expect(fixture.status.suffix(7) == [
            "test\t#b\tnotice\tbob\tfirst\t01 09:00:00",
            "test\t#a\tmessage\tbob\tlater\t02 10:00:00",
            "test\t#b\tevent\tnil\tcarol [ca@carol.example] has joined #b\t02 10:00:01",
            "test\t#a\taction\tbob\twaves\t02 10:00:02",
            "old\t#x\tevent\tnil\tnot a line of swirc's\t03 00:00:00",
            "old\t#x\tmessage\tzed\tlast\t03 09:00:00",
            "done",
        ])
    }

    // MARK: WHO and WHOIS

    @Test func fillsInHostsQuietly() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let fixture = try ScriptFixture(port: server.port)
        defer { fixture.remove() }
        let client = fixture.client
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        // Without scripts nothing is asked, whatever is missing.
        fixture.receive(":irc.test 353 me = #a :@me dave")
        fixture.receive(":irc.test 366 me #a :End")
        #expect(fixture.server.queries.isEmpty)

        try fixture.load("hosts", "swirc.command('where', function(c) print(c.channel:user('dave').host) end)")
        #expect(await received(server, "WHO #a"))
        let before = client.buffers.values.reduce(0) { $0 + $1.lines.count }
        fixture.receive(":irc.test 352 me #a dv dave.example irc.test dave G :0 Dave")
        #expect(fixture.server.channel("#a")?.members["dave"]?.away == true)
        // The user's own WHO, sent meanwhile, is shown.
        client.focusWindow(number: 2)
        client.type("/who #a")
        fixture.receive(":irc.test 315 me #a :End")
        #expect(client.buffers.values.reduce(0) { $0 + $1.lines.count } == before)
        fixture.receive(":irc.test 352 me #a dv dave.example irc.test dave H :0 Dave")
        fixture.receive(":irc.test 315 me #a :End")
        #expect(client.lines(a).suffix(2).map { IRCFormatting.strip($0.text) } == ["#a dave H dv@dave.example 0 Dave", "End of WHO for #a"])
        client.type("/where")
        #expect(fixture.status.last == "dave.example")
        #expect(await received(server, "WHO #a", times: 2))
    }

    @Test func answersWhoisToTheScript() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let fixture = try ScriptFixture(port: server.port)
        defer { fixture.remove() }
        let client = fixture.client
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        try fixture.load("whois", """
        swirc.command("ask", function(c)
          c.server:whois(c.args[1], function(w)
            if not w then return print("nobody") end
            print(w.nick, w.user .. "@" .. w.host, w.realname, w.account, w.idle, #w.channels, w.oper, w.server.name)
          end)
        end)
        """)
        client.focusWindow(number: 1)
        client.type("/ask Zoe")
        let before = client.lines(.server("test")).count
        for line in ["311 me Zoe z zoe.example * :Zoe Z", "319 me Zoe :@#a #c", "319 me Zoe :#d", "317 me Zoe 42 1700000000 :idle",
                     "330 me Zoe zoeacct :is logged in as", "318 me Zoe :End"] { fixture.receive(":irc.test " + line) }
        #expect(fixture.status.last == "Zoe\tz@zoe.example\tZoe Z\tzoeacct\t42\t3\tnil\ttest")
        client.type("/ask ghost")
        fixture.receive(":irc.test 401 me ghost :No such nick")
        fixture.receive(":irc.test 318 me ghost :End")
        #expect(fixture.status.last == "nobody")
        #expect(client.lines(.server("test")).count == before)
        client.type("/ask lost")
        client.handle(.disconnected(reason: "timeout", reconnectIn: nil), server: "test")
        #expect(fixture.status.filter { $0 == "nobody" }.count == 2)
    }

    @Test func handlesManyUsersQuickly() throws {
        let fixture = try ScriptFixture()
        defer { fixture.remove() }
        fixture.pretendConnected()
        let channel = try #require(fixture.server.channel("#a"))
        for n in 0..<20_000 { channel.members["user\(n)"] = Member(nick: "user\(n)", prefixes: "", user: "u", host: "host\(n).example") }
        let start = ContinuousClock.now
        try fixture.load("many", "local n = 0 for _, u in ipairs(swirc.users()) do if u.host then n = n + 1 end end print(n)")
        print("20,000 users took \(ContinuousClock.now - start)")
        #expect(fixture.status.last == "20003")
    }
}

@Suite @MainActor struct ScriptingDocTests {
    /// The scripts in the documentation: every Lua block that starts with its file name.
    static func examples() throws -> [(name: String, source: String)] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try ["docs/scripting.md", "README.md"].flatMap { file in
            try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8).components(separatedBy: "```lua\n").dropFirst()
                .compactMap { block in
                    let source = block.components(separatedBy: "\n```")[0]
                    guard let end = source.range(of: ".lua"), source.hasPrefix("-- ") else { return nil }
                    return (String(source[..<end.lowerBound].dropFirst(3)), source)
                }
        }
    }

    @Test func examplesDoWhatTheySay() async throws {
        let server = try await TestIRCServer.start()
        defer { await server.stop() }
        let fixture = try ScriptFixture(port: server.port)
        defer { fixture.remove() }
        let client = fixture.client
        defer { await client.shutdown() }
        client.start()
        #expect(await eventually { client.servers["test"]?.channel("#b")?.joined == true })
        let examples = try Self.examples()
        #expect(examples.map(\.name) == ["rejoin", "tidy", "seen", "autoop", "greet"])
        for example in examples { try fixture.load(example.name, example.source) }

        let a = BufferID.channel(server: "test", name: "#a")
        fixture.receive(":buildbot!b@ci.example PRIVMSG #a :Build 12 started")
        fixture.receive(":zed!z@zed.example PRIVMSG #a :\u{02}hi\u{02}")
        #expect(client.lines(a).last?.text == "hi" && client.lines(a).allSatisfy { $0.nick != "buildbot" })
        client.focusWindow(number: 2)
        client.type("/seen zed")
        #expect(client.lines(a).last?.text.hasPrefix("zed last spoke 20") == true)
        client.type("shrug, whatever")
        #expect(await received(server, "PRIVMSG #a :¯\\_(ツ)_/¯, whatever"))
        client.type("/greet zed")
        #expect(await received(server, "PRIVMSG #a :Hello, zed!"))
        client.type("/set scripts.autoop.friends *!*@friend.example")
        fixture.receive(":pal!p@friend.example JOIN #a")
        #expect(await received(server, "MODE #a +o pal"))
        client.type("/set scripts.rejoin.delay 0")
        fixture.receive(":zed!z@zed.example KICK #a me :out")
        #expect(await received(server, "JOIN #a"))
        #expect(fixture.status.allSatisfy { !$0.hasPrefix("Script ") })
    }
}
