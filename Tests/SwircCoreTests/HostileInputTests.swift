import Foundation
import IRCNetwork
import IRCProtocol
import Testing
import TerminalUI
@testable import SwircCore

/// A small seeded generator so every run throws the same input.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Values a hostile server or user might put in any field.
let hostileValues: [String] = [
    "", " ", ":", "::", "*", "-", "+", "+-", "-+", "=", "a=b", "\\", "\\x", "\\x4", ",,,", "a,b,c",
    "nan", "NaN", "-nan", "inf", "-inf", "infinity", "1e300", "-1e300", "1e-300", "-1", "0", "1.5", "0x10",
    "-9223372036854775808", "9223372036854775807", "9223372036854775808", "99999999999999999999999",
    "me", "ME", "Me[]", "#a", "#A", "#b", "&x", "#", "##", "@#a", "~&@%+#a", "@", "!", "!@", "nick!user@host", "a!b@c",
    "(ov)@+", "(ov)@", "(qaohv)~&@%+", "()", "(", ")", ")(", "(o)",
    "\u{1}", "\u{1}\u{1}", "\u{1}VERSION\u{1}", "\u{1}ACTION", "\u{1}ACTION waves\u{1}", "\u{1}PING x\u{1}", "\u{1}DCC SEND x 0 0\u{1}",
    "\u{1B}[2J", "\u{1B}]52;c;aGk=\u{7}", "\u{9B}2J", "\u{0}", "\r", "\n", "\t", "\u{7F}",
    "\u{202E}evil", "\u{2066}x\u{2069}", "e\u{301}\u{301}\u{301}\u{301}", "👩‍👩‍👧‍👦", "🇺🇸", "\u{2028}", "ｗｉｄｅ漢字", "\u{FEFF}", "\u{E0041}",
    String(repeating: "\u{3}", count: 40), "\u{3}99,99x", "\u{3}1,", "\u{4}ZZZZZZ", "\u{4}ffffff,000000x", "\u{2}\u{1D}\u{1F}\u{16}\u{F}",
    "NICKLEN=-1", "NICKLEN=0", "PREFIX=(o)", "CHANTYPES=", "MONITOR=-1", "CASEMAPPING=",
    "+ovl me bob 5", "+b", "-k", "+k key", "+bbbbbbbbbbbbbbbbbbbb", "+qaohv me me me me me", "-o", "+l", "+l -1", "+",
    "2026-12-15T05:00:46.123Z", "0000-00-00T00:00:00Z", "9999-12-31T23:59:60.999999999999Z",
    String(repeating: "x", count: 600), String(repeating: "é", count: 3000), String(repeating: "a b ", count: 500),
]

let hostileSources: [String?] = [
    nil, "", "me", "me!me@host", "ME!x@y", "bob!b@h", "bob", "irc.test", "!@", "x!@", "@", "!", "a!b!c@d@e",
    "\u{1B}[31m!u@h", "spam!u@h", "#a!u@h",
]

let hostileCommands: [String] = [
    "PRIVMSG", "NOTICE", "JOIN", "PART", "KICK", "QUIT", "NICK", "MODE", "TOPIC", "INVITE", "AWAY", "ACCOUNT",
    "CHGHOST", "ERROR", "WALLOPS", "PING", "PONG", "CAP", "AUTHENTICATE", "BATCH", "TAGMSG", "SETNAME", "FAIL", "XYZZY",
]

/// ISUPPORT advertisements a server could send, applied before each round.
let hostileISupports: [[String]] = [
    [],
    ["PREFIX=(qaohv)~&@%+", "CHANTYPES=#&!+", "CHANMODES=beI,k,l,imnpst", "STATUSMSG=~&@%+", "CASEMAPPING=ascii", "NICKLEN=-1", "MONITOR=-5"],
    ["PREFIX=", "CHANTYPES=", "CHANMODES=", "CASEMAPPING=rfc7613", "NICKLEN=0", "MONITOR=nan", "ELIST="],
    ["PREFIX=(ov)@+", "CHANTYPES=#", "CHANMODES=,,,,,,", "STATUSMSG=#@", "CASEMAPPING=strict-rfc1459", "NETWORK=\u{1B}[2J"],
    ["PREFIX=(ovv)@++", "CHANTYPES=@#", "CHANMODES=o,v,b", "STATUSMSG=", "NICKLEN=99999999999999999999", "-PREFIX", "-CHANTYPES"],
]

extension Array {
    func pick(_ rng: inout SplitMix64) -> Element { self[Int(rng.next() % UInt64(count))] }
}

func hostileMessage(_ command: String, _ rng: inout SplitMix64) -> IRCMessage {
    var params: [String] = []
    let count = Int(rng.next() % 8)
    for i in 0..<count {
        // Mostly sensible targets up front so handlers get past their guards.
        if i == 0, rng.next() % 2 == 0 { params.append(["me", "#a", "#b", "*"].pick(&rng)) }
        else if i == 1, rng.next() % 2 == 0 { params.append(["#a", "#b", "bob", "me"].pick(&rng)) }
        else { params.append(hostileValues.pick(&rng)) }
    }
    var tags: [String: String] = [:]
    if rng.next() % 4 == 0 { tags["time"] = hostileValues.pick(&rng) }
    if rng.next() % 8 == 0 { tags["account"] = hostileValues.pick(&rng) }
    let source = hostileSources.pick(&rng).map { IRCSource(parsing: $0) }
    return IRCMessage(tags: tags, source: source, command: command, params: params)
}

@Suite struct HostileInputTests {
    /// Random bytes and hostile values never crash the line decoder or the parser, and parsed
    /// messages survive a serialize round trip without gaining lines.
    @Test func parserSurvivesHostileLines() {
        var rng = SplitMix64(seed: 1)
        for _ in 0..<20_000 {
            let length = Int(rng.next() % 300)
            var bytes: [UInt8] = []
            for _ in 0..<length {
                // Favor the bytes the parser cares about.
                bytes.append(rng.next() % 3 == 0 ? [0x20, 0x3A, 0x40, 0x21, 0x3B, 0x3D, 0x5C, 0x0D, 0x01, 0x1B, 0xC3, 0x80].pick(&rng)
                                                 : UInt8(truncatingIfNeeded: rng.next()))
            }
            let text = IRCLineDecoder.decodeText(bytes[...])
            if let message = IRCMessage(parsing: text) {
                let wire = message.serialized
                #expect(!wire.contains("\r") && !wire.contains("\n") && !wire.contains("\0"))
                _ = message.serverTime
                _ = message.isNumeric
            }
            _ = IRCFormatting.parse(text)
            _ = CTCPMessage(parsing: "\u{1}" + text)
            _ = MessageSplitter.split(text, maxBytes: Int(rng.next() % 600))
        }
        for value in hostileValues {
            _ = IRCMessage(parsing: "@\(value)=\(value);\(value) :\(value) \(value) \(value) :\(value)")
            _ = ServerTime.parse(value)
            var support = ISupport()
            support.apply(["PREFIX=\(value)", "CHANTYPES=\(value)", "CHANMODES=\(value)", "CASEMAPPING=\(value)",
                           "NICKLEN=\(value)", "MONITOR=\(value)", "STATUSMSG=\(value)", "\(value)"])
            _ = support.nickLength
            _ = support.monitorLimit
            _ = support.splitStatusTarget(value)
            _ = support.splitPrefixes(value)
            _ = support.sortSymbols(value)
            _ = support.casemapping.fold(value)
            _ = Glob.match(value, value + value)
        }
    }

    /// The registration state machine survives hostile replies in every phase, including
    /// ISUPPORT values that used to crash nick fallback (NICKLEN=-1).
    @Test func sessionSurvivesHostileReplies() {
        var rng = SplitMix64(seed: 2)
        let numerics = ["001", "005", "376", "422", "432", "433", "436", "437", "900", "901", "902", "903", "904", "905", "906", "907"]
        for round in 0..<300 {
            var session = IRCSession(configuration: SessionConfiguration(
                nick: "me", alternateNicks: round % 2 == 0 ? ["me_"] : [], user: "me", realname: "me",
                sasl: round % 3 == 0 ? SASLConfiguration(mechanism: .plain(username: "me", password: "pw"), required: round % 2 == 0) : nil))
            _ = session.start()
            for _ in 0..<60 {
                let command = rng.next() % 2 == 0 ? numerics.pick(&rng) : hostileCommands.pick(&rng)
                _ = session.receive(hostileMessage(command, &rng))
            }
        }
    }

    /// The client handles every command and numeric with hostile parameters, sources, tags and
    /// ISUPPORT values, and draws the result, without crashing.
    @Test @MainActor func clientSurvivesHostileMessages() throws {
        var rng = SplitMix64(seed: 3)
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        let numerics = (0..<1000).map { n in String(repeating: "0", count: 3 - String(n).count) + String(n) }

        func draw(_ width: Int, _ height: Int) {
            var grid = Grid(width: width, height: height)
            _ = client.draw(into: &grid)
        }

        for (phase, tokens) in hostileISupports.enumerated() {
            var support = ISupport()
            support.apply(tokens)
            server.isupport = support
            for raw in [":me!me@h JOIN #a", ":me!me@h JOIN #b", ":bob!b@h JOIN #a", ":irc.test 353 me = #a :@me +bob ~&@%+x !weird",
                        ":irc.test 366 me #a :End", ":irc.test 321 me Channel :Users Name"] {
                client.handle(try #require(IRCMessage(parsing: raw)), server: server)
            }
            for (index, code) in numerics.enumerated() {
                for _ in 0..<3 { client.handle(hostileMessage(code, &rng), server: server) }
                if index % 97 == 0 { draw(80, 24) }
            }
            for command in hostileCommands {
                for _ in 0..<120 { client.handle(hostileMessage(command, &rng), server: server) }
                draw(80, 24)
            }
            // Look at every window, at a normal size and at a cramped one.
            for window in client.windows {
                client.focus(window)
                draw(100, 30)
                draw(21, 5)
                window.scrollOffset = Int(rng.next() % 50)
                draw(60, 10)
            }
            #expect(client.windows.first?.isStatus == true, "phase \(phase)")
        }
        // Hostile times print as "?" or are ignored rather than crashing.
        #expect(Client.formatTime(Date(timeIntervalSince1970: .nan), format: "%Y") == "?")
        #expect(Client.formatTime(Date(timeIntervalSince1970: .infinity), format: "%Y") == "?")
        #expect(Client.formatTime(Date(timeIntervalSince1970: 1e300), format: "%Y") == "?")
        #expect(Client.unixTime("nan") == nil)
        #expect(Client.unixTime("1e300") == nil)
        #expect(Client.unixTime("-1") == nil)
        #expect(Client.unixTime("1700000000") == Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// The replies that crashed swirc before these fixes, one by one.
    @Test @MainActor func serverTimeRepliesThatUsedToCrash() throws {
        let (client, _) = makeClient(port: 1, channels: [])
        client.start(autoconnect: false)
        let server = try #require(client.servers["test"])
        server.status = .connected
        server.nick = "me"
        for raw in [":me!me@h JOIN #a",
                    ":irc.test 333 me #a setter nan", ":irc.test 333 me #a setter 1e300", ":irc.test 333 me #a setter -inf",
                    ":irc.test 329 me #a nan", ":irc.test 317 me bob 10 inf :seconds idle, signon time",
                    ":irc.test 367 me #a *!*@x setter 1e300", ":irc.test 346 me #a *!*@x setter nan",
                    ":irc.test 348 me #a *!*@x setter inf", ":irc.test 333 me #a setter 1700000000"] {
            client.handle(try #require(IRCMessage(parsing: raw)), server: server)
        }
        let a = BufferID.channel(server: "test", name: "#a")
        let topicLines = client.lines(a).filter { $0.text.hasPrefix("Topic set by setter") }.map(\.text)
        #expect(topicLines.count == 4)
        #expect(topicLines.last?.contains("[2023-11-1") == true) // local time zone decides the day
        #expect(client.servers["test"]?.channel("#a")?.topicTime == Date(timeIntervalSince1970: 1_700_000_000))
    }
}
