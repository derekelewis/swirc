import Foundation
import Testing
@testable import IRCProtocol

@Suite struct IRCSessionTests {
    func line(_ raw: String) -> IRCMessage { IRCMessage(parsing: raw)! }

    func sends(_ outputs: [SessionOutput]) -> [String] {
        outputs.compactMap { if case .send(let m) = $0 { return m.serialized } else { return nil } }
    }

    func events(_ outputs: [SessionOutput]) -> [SessionEvent] {
        outputs.compactMap { if case .event(let e) = $0 { return e } else { return nil } }
    }

    @Test func fullRegistrationWithSASLPlain() {
        var session = IRCSession(configuration: SessionConfiguration(
            nick: "derek", alternateNicks: ["derek_"], user: "dlewis", realname: "Derek L",
            password: "serverpass",
            sasl: SASLConfiguration(mechanism: .plain(username: "derek", password: "hunter2"))
        ))
        #expect(sends(session.start()) == [
            "CAP LS 302", "PASS serverpass", "NICK derek", "USER dlewis 0 * :Derek L",
        ])

        // Multi-line LS.
        #expect(sends(session.receive(line(":srv CAP * LS * :multi-prefix sasl=PLAIN,EXTERNAL"))).isEmpty)
        let req = sends(session.receive(line(":srv CAP * LS :server-time away-notify draft/foo")))
        #expect(req == ["CAP REQ :server-time multi-prefix away-notify sasl"])

        let ack = session.receive(line(":srv CAP * ACK :server-time multi-prefix away-notify sasl"))
        #expect(sends(ack) == ["AUTHENTICATE PLAIN"])
        #expect(session.enabledCapabilities == ["server-time", "multi-prefix", "away-notify", "sasl"])

        let payload = Data("derek\u{0}derek\u{0}hunter2".utf8).base64EncodedString()
        #expect(sends(session.receive(line("AUTHENTICATE +"))) == ["AUTHENTICATE \(payload)"])

        _ = session.receive(line(":srv 900 derek derek!d@h derek :You are now logged in as derek"))
        let success = session.receive(line(":srv 903 derek :SASL authentication successful"))
        #expect(sends(success) == ["CAP END"])
        #expect(events(success).contains(.saslSucceeded(account: "derek")))

        let welcome = session.receive(line(":srv 001 derek :Welcome"))
        #expect(events(welcome).first == .registered(nick: "derek"))
        #expect(session.phase == .registered)

        let isupport = session.receive(line(":srv 005 derek CASEMAPPING=ascii MONITOR=50 :are supported"))
        #expect(session.isupport.casemapping == .ascii)
        #expect(events(isupport).contains(.isupportChanged(session.isupport)))

        let motd = session.receive(line(":srv 376 derek :End of /MOTD"))
        #expect(events(motd).contains(.motdFinished))
        // Only once per connection.
        #expect(!events(session.receive(line(":srv 376 derek :End of /MOTD"))).contains(.motdFinished))
    }

    @Test func pingIsAnswered() {
        var session = IRCSession(configuration: SessionConfiguration(nick: "n", user: "u", realname: "r"))
        _ = session.start()
        #expect(sends(session.receive(line("PING :token123"))) == ["PONG token123"])
        #expect(events(session.receive(line(":srv PONG srv :lag-1"))) == [.pong(token: "lag-1")])
    }

    @Test func noCapabilitiesEndsNegotiation() {
        var session = IRCSession(configuration: SessionConfiguration(nick: "n", user: "u", realname: "r"))
        _ = session.start()
        #expect(sends(session.receive(line(":srv CAP * LS :draft/unknown"))) == ["CAP END"])
    }

    @Test func nakEndsNegotiation() {
        var session = IRCSession(configuration: SessionConfiguration(nick: "n", user: "u", realname: "r"))
        _ = session.start()
        #expect(sends(session.receive(line(":srv CAP * LS :server-time"))) == ["CAP REQ server-time"])
        #expect(sends(session.receive(line(":srv CAP * NAK :server-time"))) == ["CAP END"])
    }

    @Test func requiredSASLFailureIsFatal() {
        var session = IRCSession(configuration: SessionConfiguration(
            nick: "n", user: "u", realname: "r",
            sasl: SASLConfiguration(mechanism: .plain(username: "u", password: "bad"), required: true)
        ))
        _ = session.start()
        _ = session.receive(line(":srv CAP * LS :sasl"))
        _ = session.receive(line(":srv CAP * ACK :sasl"))
        _ = session.receive(line("AUTHENTICATE +"))
        let fail = session.receive(line(":srv 904 n :SASL authentication failed"))
        // Said once, even though the server's text says it too.
        #expect(events(fail).contains(.fatal(reason: "SASL authentication failed")))
        #expect(!events(fail).contains { if case .saslFailed = $0 { true } else { false } })
        #expect(!sends(fail).contains("CAP END"))
    }

    @Test func optionalSASLFailureContinues() {
        var session = IRCSession(configuration: SessionConfiguration(
            nick: "n", user: "u", realname: "r",
            sasl: SASLConfiguration(mechanism: .plain(username: "u", password: "bad"), required: false)
        ))
        _ = session.start()
        _ = session.receive(line(":srv CAP * LS :sasl"))
        _ = session.receive(line(":srv CAP * ACK :sasl"))
        _ = session.receive(line("AUTHENTICATE +"))
        let fail = session.receive(line(":srv 904 n :Invalid credentials"))
        #expect(sends(fail) == ["CAP END"])
        #expect(events(fail).contains(.saslFailed(reason: "SASL authentication failed: Invalid credentials")))
    }

    @Test func requiredSASLWithoutServerSupportIsFatal() {
        var session = IRCSession(configuration: SessionConfiguration(
            nick: "n", user: "u", realname: "r", sasl: SASLConfiguration(mechanism: .external)
        ))
        _ = session.start()
        let out = session.receive(line(":srv CAP * LS :server-time"))
        #expect(events(out) == [.fatal(reason: "The server does not support SASL")])
    }

    @Test func saslExternal() {
        var session = IRCSession(configuration: SessionConfiguration(
            nick: "n", user: "u", realname: "r", sasl: SASLConfiguration(mechanism: .external)
        ))
        _ = session.start()
        #expect(sends(session.receive(line(":srv CAP * LS :sasl=EXTERNAL"))) == ["CAP REQ sasl"])
        #expect(sends(session.receive(line(":srv CAP * ACK sasl"))) == ["AUTHENTICATE EXTERNAL"])
        #expect(sends(session.receive(line("AUTHENTICATE +"))) == ["AUTHENTICATE +"])
    }

    @Test func authenticateChunking() {
        #expect(IRCSession.authenticateChunks("abc") == ["abc"])
        let exact = String(repeating: "a", count: 400)
        #expect(IRCSession.authenticateChunks(exact) == [exact, "+"])
        let long = String(repeating: "b", count: 450)
        #expect(IRCSession.authenticateChunks(long) == [String(repeating: "b", count: 400), String(repeating: "b", count: 50)])
    }

    @Test func nickFallbackDuringRegistration() {
        var session = IRCSession(configuration: SessionConfiguration(
            nick: "derek", alternateNicks: ["dlewis"], user: "u", realname: "r"
        ))
        _ = session.start()
        #expect(sends(session.receive(line(":srv 433 * derek :Nickname is already in use"))) == ["NICK dlewis"])
        #expect(sends(session.receive(line(":srv 433 * dlewis :Nickname is already in use"))) == ["NICK derek_"])
        #expect(session.nick == "derek_")
        _ = session.receive(line(":srv 001 derek_ :Welcome"))
        // After registration a 433 is just reported.
        #expect(sends(session.receive(line(":srv 433 derek_ other :in use"))).isEmpty)
    }

    @Test func tracksOwnNickChanges() {
        var session = IRCSession(configuration: SessionConfiguration(nick: "derek", user: "u", realname: "r"))
        _ = session.start()
        _ = session.receive(line(":srv 001 derek :Welcome"))
        _ = session.receive(line(":Derek!u@h NICK :newnick"))
        #expect(session.nick == "newnick")
        _ = session.receive(line(":other!u@h NICK :x"))
        #expect(session.nick == "newnick")
    }

    @Test func capNewAndDel() {
        var session = IRCSession(configuration: SessionConfiguration(nick: "n", user: "u", realname: "r"))
        _ = session.start()
        _ = session.receive(line(":srv CAP * LS :cap-notify"))
        _ = session.receive(line(":srv CAP * ACK :cap-notify"))
        _ = session.receive(line(":srv 001 n :hi"))
        #expect(sends(session.receive(line(":srv CAP n NEW :away-notify draft/x"))) == ["CAP REQ away-notify"])
        _ = session.receive(line(":srv CAP n ACK :away-notify"))
        #expect(session.enabledCapabilities.contains("away-notify"))
        _ = session.receive(line(":srv CAP n DEL :away-notify"))
        #expect(!session.enabledCapabilities.contains("away-notify"))
    }

    @Test func nonPositiveNicklenIsIgnored() {
        var session = IRCSession(configuration: SessionConfiguration(nick: "derek", user: "d", realname: "D"))
        _ = session.start()
        _ = session.receive(line(":srv 005 * NICKLEN=-1 :are supported by this server"))
        #expect(session.isupport.nickLength == nil)
        // Used to crash: prefix(-1) while picking the next nick.
        #expect(sends(session.receive(line(":srv 433 * derek :Nickname is already in use"))) == ["NICK derek_"])
        _ = session.receive(line(":srv 005 * NICKLEN=0 MONITOR=-5 :are supported by this server"))
        #expect(session.isupport.nickLength == nil)
        #expect(session.isupport.monitorLimit == 0)
        _ = session.receive(line(":srv 005 * NICKLEN=5 :are supported by this server"))
        #expect(sends(session.receive(line(":srv 433 * derek_ :Nickname is already in use"))) == ["NICK derek"])
    }
}
