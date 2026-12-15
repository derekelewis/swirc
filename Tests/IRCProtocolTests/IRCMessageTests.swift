import Foundation
import Testing
@testable import IRCProtocol

@Suite struct IRCMessageTests {
    @Test func parsesFullMessage() throws {
        let msg = try #require(IRCMessage(parsing: "@time=2026-12-14T05:00:46.123Z;+draft/reply=abc\\sdef;flag :alice!~a@host.example PRIVMSG #swift :hello there :)\r\n"))
        #expect(msg.tags["time"] == "2026-12-14T05:00:46.123Z")
        #expect(msg.tags["+draft/reply"] == "abc def")
        #expect(msg.tags["flag"] == "")
        #expect(msg.source == IRCSource(nick: "alice", user: "~a", host: "host.example"))
        #expect(msg.command == "PRIVMSG")
        #expect(msg.params == ["#swift", "hello there :)"])
        let time = try #require(msg.serverTime)
        #expect(abs(time.timeIntervalSince1970 - 1_797_224_446.123) < 0.001)
    }

    @Test func parsesEdgeCases() throws {
        #expect(IRCMessage(parsing: "") == nil)
        #expect(IRCMessage(parsing: "   ") == nil)
        #expect(IRCMessage(parsing: ":only.source") == nil)

        let ping = try #require(IRCMessage(parsing: "ping :irc.example.net"))
        #expect(ping.command == "PING")
        #expect(ping.params == ["irc.example.net"])

        let multi = try #require(IRCMessage(parsing: ":srv 005 me  CHANTYPES=#   PREFIX=(ov)@+ :are supported"))
        #expect(multi.params == ["me", "CHANTYPES=#", "PREFIX=(ov)@+", "are supported"])
        #expect(multi.isNumeric)

        let emptyTrailing = try #require(IRCMessage(parsing: "TOPIC #chan :"))
        #expect(emptyTrailing.params == ["#chan", ""])

        let server = try #require(IRCMessage(parsing: ":irc.libera.chat NOTICE * :*** Checking"))
        #expect(server.source?.isServer == true)
    }

    @Test func roundTripsAndEscapes() throws {
        var msg = IRCMessage("PRIVMSG", "#chan", "hi there")
        msg.tags = ["+typing": "active", "label": "a;b c\\"]
        #expect(msg.serialized == "@+typing=active;label=a\\:b\\sc\\\\ PRIVMSG #chan :hi there")
        let back = try #require(IRCMessage(parsing: msg.serialized))
        #expect(back == msg)

        #expect(IRCMessage("PRIVMSG", "#c", ":smile").serialized == "PRIVMSG #c ::smile")
        #expect(IRCMessage("TOPIC", "#c", "").serialized == "TOPIC #c :")
        #expect(IRCMessage("JOIN", "#c").serialized == "JOIN #c")
    }

    @Test func serializationStripsLineBreaks() {
        let msg = IRCMessage("PRIVMSG", "#c", "hello\r\nQUIT :pwned")
        #expect(msg.serialized == "PRIVMSG #c :helloQUIT :pwned")
        // Tag keys and values can't break the line or the tag section either.
        let tagged = IRCMessage(tags: ["a\r\nQUIT b": "x\0y", " ;=": "gone"], command: "TAGMSG", params: ["#c"])
        #expect(tagged.serialized == "@aQUITb=xy TAGMSG #c")
    }

    @Test func casemapping() {
        #expect(Casemapping.rfc1459.fold("Nick[Away]^") == "nick{away}~")
        #expect(Casemapping.strictRFC1459.fold("Nick[]^") == "nick{}^")
        #expect(Casemapping.ascii.fold("Nick[]") == "nick[]")
        #expect(Casemapping.unicode.fold("ÉCOLE") == "école")
        #expect(Casemapping.rfc1459.equal("Derek|Away", "derek\\away"))
    }

    @Test func isupport() {
        var support = ISupport()
        support.apply(["CASEMAPPING=ascii", "PREFIX=(qaohv)~&@%+", "CHANTYPES=#", "CHANMODES=beI,k,l,imnpst",
                       "NETWORK=Libera\\x20Chat", "MONITOR=100", "STATUSMSG=@+", "ELIST=CMNTU", "NICKLEN=16"])
        #expect(support.casemapping == .ascii)
        #expect(support.prefixSymbols == ["~", "&", "@", "%", "+"])
        #expect(support.symbol(forMode: "h") == "%")
        #expect(support.network == "Libera Chat")
        #expect(support.monitorLimit == 100)
        #expect(support.isChannel("#swift"))
        #expect(!support.isChannel("&local"))
        #expect(support.splitStatusTarget("@#swift") == ("@", "#swift"))
        #expect(support.splitPrefixes("@+nick!u@h") == ("@+", "nick!u@h"))
        #expect(support.sortSymbols("+@~") == "~@+")
        #expect(support.modeTakesParameter("l", adding: true))
        #expect(!support.modeTakesParameter("l", adding: false))
        #expect(support.modeTakesParameter("b", adding: false))
        #expect(support.listExtensions.contains("U"))

        support.apply(["-MONITOR"])
        #expect(support.monitorLimit == nil)
    }

    @Test func glob() {
        #expect(Glob.match("*!*@*.example.com", "bob!~b@host.EXAMPLE.com"))
        #expect(Glob.match("channel:libera/#swift*", "channel:libera/#swift-lang"))
        #expect(!Glob.match("channel:libera/#swift", "channel:libera/#swift-lang"))
        #expect(Glob.match("a?c", "abc"))
        #expect(Glob.match("*", ""))
        #expect(!Glob.match("?", ""))
    }
}

@Suite struct FormattingTests {
    @Test func parsesStyles() {
        let runs = IRCFormatting.parse("plain \u{02}bold\u{02} \u{03}4,1red\u{03} \u{1D}it\u{0F}done")
        #expect(runs.map(\.text) == ["plain ", "bold", " ", "red", " ", "it", "done"])
        #expect(runs[1].style.bold)
        #expect(runs[3].style.foreground == .palette(4))
        #expect(runs[3].style.background == .palette(1))
        #expect(runs[4].style.foreground == nil)
        #expect(runs[5].style.italic)
        #expect(runs[6].style.isPlain)
    }

    @Test func colorEdgeCases() {
        // A comma not followed by a digit is text.
        let runs = IRCFormatting.parse("\u{03}12,hello")
        #expect(runs == [IRCStyledRun(text: ",hello", style: { var s = IRCTextStyle(); s.foreground = .palette(12); return s }())])
        // 99 means default color.
        #expect(IRCFormatting.parse("\u{03}99x").first?.style.foreground == nil)
        // Hex colors.
        let hex = IRCFormatting.parse("\u{04}FF8800,000000hex")
        #expect(hex.first?.style.foreground == .rgb(255, 136, 0))
        #expect(hex.first?.style.background == .rgb(0, 0, 0))
        #expect(IRCFormatting.strip("\u{03}3green\u{0F} \u{02}b") == "green b")
    }

    @Test func ctcp() throws {
        let action = try #require(CTCPMessage(parsing: "\u{01}ACTION waves\u{01}"))
        #expect(action.command == "ACTION")
        #expect(action.argument == "waves")
        let version = try #require(CTCPMessage(parsing: "\u{01}version"))
        #expect(version.command == "VERSION")
        #expect(version.argument == nil)
        #expect(CTCPMessage(parsing: "hello") == nil)
        #expect(CTCPMessage(command: "PING", argument: "123").encoded == "\u{01}PING 123\u{01}")
    }

    @Test func splitsMessages() {
        #expect(MessageSplitter.split("short", maxBytes: 100) == ["short"])
        let words = MessageSplitter.split("aaaa bbbb cccc dddd", maxBytes: 10)
        #expect(words == ["aaaa bbbb", "cccc dddd"])
        let long = MessageSplitter.split(String(repeating: "x", count: 25), maxBytes: 10)
        #expect(long == ["xxxxxxxxxx", "xxxxxxxxxx", "xxxxx"])
        // Multi-byte characters are never cut.
        let emoji = MessageSplitter.split(String(repeating: "😀", count: 5), maxBytes: 9)
        #expect(emoji == ["😀😀", "😀😀", "😀"])
        for chunk in MessageSplitter.split(String(repeating: "héllo wörld ", count: 50), maxBytes: 64) {
            #expect(chunk.utf8.count <= 64)
        }
    }
}
