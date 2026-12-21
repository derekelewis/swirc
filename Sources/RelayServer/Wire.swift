import Foundation
import IRCProtocol
import RelayProtocol

/// How a front-end wants message text: raw IRC codes, parsed spans, codes stripped, or any mix.
public struct TextForms: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let text = TextForms(rawValue: 1)
    public static let spans = TextForms(rawValue: 2)
    public static let plain = TextForms(rawValue: 4)

    /// Parses the names a front-end sends in sync; nil if any is unknown or the list is empty.
    init?(names: [String]) {
        var forms: TextForms = []
        for name in names {
            switch name {
            case "text": forms.insert(.text)
            case "spans": forms.insert(.spans)
            case "plain": forms.insert(.plain)
            default: return nil
            }
        }
        if forms.isEmpty { return nil }
        self = forms
    }
}

/// Turns relay objects and events into the JSON text of one WebSocket message.
enum Wire {
    // MARK: Events

    /// The message for `event`, or nil if this phase of the protocol does not send it.
    static func event(_ event: Relay.Event, forms: TextForms) -> String? {
        var json = JSONWriter()
        json.beginObject()
        switch event {
        case .server(let server):
            json.string("type", "server")
            write(server, as: "server", to: &json)
        case .serverRemoved(let name):
            json.string("type", "server.removed")
            json.string("name", name)
        case .windows(let windows):
            json.string("type", "windows")
            json.beginArray("windows")
            for window in windows { write(window, as: nil, to: &json) }
            json.endArray()
        case .buffer(let buffer):
            json.string("type", "buffer")
            write(buffer, as: "buffer", to: &json)
        case .bufferClosed(let bid):
            json.string("type", "buffer.closed")
            json.int("bid", bid)
        case .bufferRead(let bid, let read, let unread):
            json.string("type", "buffer.read")
            json.int("bid", bid)
            write(read, as: "read", to: &json)
            write(unread, as: "unread", to: &json)
        case .line(let line):
            json.string("type", "line")
            write(line, as: "line", forms: forms, to: &json)
        case .members(let bid, let members):
            json.string("type", "members")
            json.int("bid", bid)
            writeMembers(members, to: &json)
        case .membersAdded(let bid, let members):
            json.string("type", "member")
            json.int("bid", bid)
            json.string("op", "add")
            writeMembers(members, to: &json)
        case .membersChanged(let bid, let members):
            json.string("type", "member")
            json.int("bid", bid)
            json.string("op", "change")
            writeMembers(members, to: &json)
        case .membersRemoved(let bid, let nicks):
            json.string("type", "member")
            json.int("bid", bid)
            json.string("op", "remove")
            json.beginArray("nicks")
            for nick in nicks { json.string(nil, nick) }
            json.endArray()
        case .listProgress(let server, let progress):
            json.string("type", "list.progress")
            json.string("server", server)
            json.int("count", progress.count)
            json.bool("receiving", progress.receiving)
        case .presence(let presence):
            json.string("type", "presence")
            write(presence, to: &json)
        case .notification(let notification):
            json.string("type", "notification")
            json.int("line", ifPresent: notification.line)
            json.int("bid", ifPresent: notification.bid)
            json.string("key", ifPresent: notification.key)
            json.string("reason", notification.reason.rawValue)
            json.string("server", ifPresent: notification.server)
            json.string("nick", ifPresent: notification.nick)
            json.string("title", notification.title)
            json.string("body", notification.body)
            json.bool("present", notification.present)
            if let presence = notification.presence {
                json.beginObject("presence")
                write(presence, to: &json)
                json.endObject()
            }
        }
        json.endObject()
        return json.output
    }

    /// A buffer's lines for a snapshot or reconnect catch-up.
    static func lines(bid: Int, _ lines: [Relay.Line], gap: Bool, forms: TextForms) -> String {
        var json = JSONWriter()
        json.beginObject()
        json.string("type", "lines")
        json.int("bid", bid)
        json.beginArray("lines")
        for line in lines { write(line, as: nil, forms: forms, to: &json) }
        json.endArray()
        json.bool("gap", gap)
        json.endObject()
        return json.output
    }

    static func hello(relay: String, version: String, run: String, features: [String], authTimeout: Int) -> String {
        var json = JSONWriter()
        json.beginObject()
        json.string("type", "hello")
        json.int("protocol", 1)
        json.int("minor", 0)
        json.string("swirc", version)
        json.string("relay", relay)
        json.string("run", run)
        json.beginArray("features")
        for feature in features { json.string(nil, feature) }
        json.endArray()
        json.int("authTimeout", authTimeout)
        json.endObject()
        return json.output
    }

    static func shutdown(reason: String) -> String {
        var json = JSONWriter()
        json.beginObject()
        json.string("type", "shutdown")
        json.string("reason", reason)
        json.endObject()
        return json.output
    }

    // MARK: Responses

    /// A successful response; `fields` adds the result.
    static func ok(_ id: JSONValue, _ fields: (inout JSONWriter) -> Void = { _ in }) -> String {
        var json = JSONWriter()
        json.beginObject()
        json.value("re", id)
        json.bool("ok", true)
        fields(&json)
        json.endObject()
        return json.output
    }

    static func failure(_ id: JSONValue, _ error: RelayRequestError) -> String {
        var json = JSONWriter()
        json.beginObject()
        json.value("re", id)
        json.bool("ok", false)
        json.beginObject("error")
        json.string("code", error.code)
        json.string("message", error.message)
        json.endObject()
        json.endObject()
        return json.output
    }

    // MARK: Objects

    static func write(_ server: Relay.Server, as key: String?, to json: inout JSONWriter) {
        json.beginObject(key)
        json.string("name", server.name)
        json.string("network", ifPresent: server.network)
        json.string("status", server.status.rawValue)
        json.string("nick", server.nick)
        json.bool("away", server.away)
        json.string("account", ifPresent: server.account)
        json.bool("secure", server.secure)
        json.int("lagMs", ifPresent: server.lagMs)
        json.string("userModes", server.userModes)
        json.date("reconnectAt", ifPresent: server.reconnectAt)
        json.beginObject("isupport")
        json.string("casemapping", server.isupport.casemapping)
        json.beginArray("prefix")
        for pair in server.isupport.prefix {
            json.beginArray()
            for part in pair { json.string(nil, part) }
            json.endArray()
        }
        json.endArray()
        json.string("chantypes", server.isupport.chantypes)
        json.endObject()
        json.endObject()
    }

    static func write(_ buffer: Relay.Buffer, as key: String?, to json: inout JSONWriter) {
        json.beginObject(key)
        json.int("bid", buffer.bid)
        json.string("key", buffer.key)
        json.string("kind", buffer.kind.rawValue)
        json.string("server", ifPresent: buffer.server)
        json.string("name", buffer.name)
        json.string("topic", ifPresent: buffer.topic)
        json.string("topicBy", ifPresent: buffer.topicBy)
        json.date("topicTime", ifPresent: buffer.topicTime)
        json.string("modes", ifPresent: buffer.modes)
        json.bool("joined", ifPresent: buffer.joined)
        write(buffer.read, as: "read", to: &json)
        write(buffer.unread, as: "unread", to: &json)
        json.int("lastLine", ifPresent: buffer.lastLine)
        json.endObject()
    }

    static func write(_ read: Relay.ReadMarker, as key: String?, to json: inout JSONWriter) {
        json.beginObject(key)
        json.int("line", read.line)
        json.date("time", ifPresent: read.time)
        json.endObject()
    }

    static func write(_ unread: Relay.Unread, as key: String?, to json: inout JSONWriter) {
        json.beginObject(key)
        json.int("events", unread.events)
        json.int("messages", unread.messages)
        json.int("highlights", unread.highlights)
        json.endObject()
    }

    static func write(_ line: Relay.Line, as key: String?, forms: TextForms, to json: inout JSONWriter) {
        json.beginObject(key)
        if let id = line.id {
            json.int("id", id)
        } else {
            json.string("source", "log")
        }
        json.int("bid", line.bid)
        json.date("time", line.time)
        json.string("kind", line.kind.rawValue)
        json.string("nick", ifPresent: line.nick)
        json.string("prefix", ifPresent: line.prefix)
        if forms.contains(.text) { json.string("text", line.text) }
        if forms.contains(.spans) {
            json.beginArray("spans")
            for run in IRCFormatting.parse(line.text) { write(run, to: &json) }
            json.endArray()
        }
        if forms.contains(.plain) { json.string("plain", IRCFormatting.strip(line.text)) }
        json.bool("highlight", line.highlight)
        json.bool("own", line.own)
        json.string("level", line.level.rawValue)
        if line.replayed { json.bool("replayed", true) }
        json.endObject()
    }

    static func write(_ run: IRCStyledRun, to json: inout JSONWriter) {
        json.beginObject()
        json.string("text", run.text)
        let style = run.style
        if style.bold { json.bool("b", true) }
        if style.italic { json.bool("i", true) }
        if style.underline { json.bool("u", true) }
        if style.strikethrough { json.bool("s", true) }
        if style.monospace { json.bool("m", true) }
        if style.reverse { json.bool("r", true) }
        if let color = style.foreground { write(color, as: "fg", to: &json) }
        if let color = style.background { write(color, as: "bg", to: &json) }
        json.endObject()
    }

    static func write(_ color: IRCColor, as key: String, to json: inout JSONWriter) {
        switch color {
        case .palette(let index):
            json.int(key, index)
        case .rgb(let r, let g, let b):
            func hex(_ value: UInt8) -> String {
                let text = String(value, radix: 16)
                return text.count == 1 ? "0" + text : text
            }
            json.string(key, "#" + hex(r) + hex(g) + hex(b))
        }
    }

    static func writeMembers(_ members: [Relay.Member], to json: inout JSONWriter) {
        json.beginArray("members")
        for member in members { write(member, to: &json) }
        json.endArray()
    }

    static func write(_ member: Relay.Member, to json: inout JSONWriter) {
        json.beginObject()
        json.string("nick", member.nick)
        json.string("prefixes", member.prefixes)
        json.string("user", ifPresent: member.user)
        json.string("host", ifPresent: member.host)
        json.string("account", ifPresent: member.account)
        json.bool("away", member.away)
        json.endObject()
    }

    /// The fields of a presence event, after its type.
    static func write(_ presence: Relay.Presence, to json: inout JSONWriter) {
        json.bool("present", presence.present)
        json.beginObject("tui")
        json.bool("focused", presence.tui.focused)
        json.int("lastInputAgo", ifPresent: presence.tui.lastInputAgo)
        json.endObject()
        json.beginArray("clients")
        for client in presence.clients {
            json.beginObject()
            json.int("clientId", client.clientId)
            json.string("name", ifPresent: client.name)
            json.bool("visible", client.visible)
            json.int("focused", ifPresent: client.focused)
            json.int("lastInputAgo", ifPresent: client.lastInputAgo)
            json.endObject()
        }
        json.endArray()
    }

    static func write(_ entry: Relay.ListEntry, to json: inout JSONWriter) {
        json.beginObject()
        json.string("name", entry.name)
        json.int("users", entry.users)
        json.string("topic", entry.topic)
        json.endObject()
    }

    static func write(_ window: Relay.WindowDef, as key: String?, to json: inout JSONWriter) {
        json.beginObject(key)
        json.int("wid", window.wid)
        json.int("number", window.number)
        json.string("name", ifPresent: window.name)
        json.bool("status", window.status)
        json.beginArray("buffers")
        for bid in window.buffers { json.int(nil, bid) }
        json.endArray()
        json.beginArray("patterns")
        for pattern in window.patterns { json.string(nil, pattern) }
        json.endArray()
        json.int("target", ifPresent: window.target)
        json.endObject()
    }
}
