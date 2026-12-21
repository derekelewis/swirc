# swirc relay protocol, version 1

The relay lets other front-ends, such as a web app or a native app, attach to a running swirc
and do everything the terminal can: see every buffer live, page back through history, send
messages and commands, and share read state with the terminal and with each other. swirc
stays the only thing connected to IRC. Front-ends see swirc's model as JSON over a WebSocket,
never raw IRC.

This is the reference for people writing a front-end. It describes what swirc does today, and
every JSON example in it is a test: `RelayProtocolDocTests` sends each example's requests to a
real relay, with made-up IRC state behind it, and fails unless swirc answers with exactly the
messages shown, byte for byte. To set up a relay, see the README.

## Contents

- [Connecting](#connecting)
- [Messages](#messages)
- [A session](#a-session)
- [Ids and keys](#ids-and-keys)
- [Objects](#objects)
- [Requests](#requests)
- [Events](#events)
- [Scopes](#scopes)
- [History and the log files](#history-and-the-log-files)
- [Read markers and unread counts](#read-markers-and-unread-counts)
- [Presence and notifications](#presence-and-notifications)
- [Errors](#errors)
- [Close codes](#close-codes)
- [Limits](#limits)
- [Versions](#versions)

## Connecting

Each `[[relay]]` table in swirc's config is a relay with its own listeners, tokens, TLS
certificate, allowed origins and client limit. All relays serve the same buffers, read
markers and presence. A relay listens on any of:

| Listener | For | Encryption |
|---|---|---|
| Unix socket (`socket = "…"`) | A front-end on the same machine, such as a Node server | None needed: the socket is mode 0600 in a 0700 folder |
| TCP on a loopback address | `cloudflared` and local tools | Plain WebSocket is allowed |
| TCP on any other address | Apps on the LAN | TLS is required; swirc won't start a plain listener there |

Node's `ws` package connects to a Unix socket with a URL like
`ws+unix:/home/me/.local/state/swirc/local.sock:/relay`.

**Upgrade.** Send `GET /relay` with `Sec-WebSocket-Protocol: swirc.v1`. Any other path gets
404, and a missing or unknown subprotocol gets 400. If the request has an `Origin` header,
the origin must be in the relay's `allowed_origins` or the answer is 403. A Node server sends
no `Origin`; a browser always does.

**Framing.** Every message is one WebSocket text frame (or a fragmented text message) holding
one UTF-8 JSON object. A binary frame closes the connection with 1003, invalid UTF-8 with
1007, and a message over 64 KiB with 1009. swirc never compresses.

**Keepalive.** swirc sends a WebSocket ping every 30 seconds and drops a client that misses
two pongs. WebSocket libraries answer pings by themselves. A front-end that wants to check
the link at the application level can send a [`ping`](#ping) request.

**Backpressure.** Up to 4 MiB may wait to be sent to one client. A client that stays past
that for 5 seconds is closed with 4008 and should reconnect, which is cheap (see
[Reconnecting](#reconnecting)). The attach snapshot doesn't count against the limit.

## Messages

There are three shapes, and the fields say which is which:

- A **request** goes from the front-end to swirc. It has an `id` (an integer, or a string of
  at most 128 bytes) and a `type`.
- A **response** answers one request. It has `re`, the request's `id`, and `ok`. A failed
  request has `ok: false` and an `error` with a `code` and a human-readable `message`.
- An **event** comes from swirc on its own. It has a `type` and no `id` or `re`.

A message that isn't a JSON object, or a request without a valid `id`, closes the connection
with 4400. A request of an unknown type gets the `unknown_request` error. swirc ignores
fields it doesn't know, and front-ends must ignore fields and event types they don't know,
since new ones can come in later minor versions.

Events go out in the order things happen. A `line`, `buffer`, `buffer.closed` or
`buffer.read` event that a request causes comes before that request's response, and so does
a `windows` event that an `input` causes, so a front-end that gets the response is up to
date. Other changes to servers, windows, nick lists, channel lists and presence are gathered
and sent within about 10 milliseconds, so they can come after it.

## A session

A session is hello, auth, one sync that sends a snapshot, then live events until either side
closes:

<!-- example: session -->
```json
{"type":"hello","protocol":1,"minor":0,"swirc":"0.2.0","relay":"local","run":"k3v9q2ab","features":["history","members","presence","notify"],"authTimeout":10}
{"id":1,"type":"auth","token":"pZ3x8Wq1Lr7vK2mN9sT4bY6cD0fH5jG8","client":{"name":"swirc-web","version":"0.1.0"}}
{"re":1,"ok":true,"scope":"full","clientId":7}
{"id":2,"type":"sync","lines":2}
{"type":"server","server":{"name":"libera","network":"Libera.Chat","status":"connected","nick":"derek","away":false,"account":"derek","secure":true,"lagMs":42,"userModes":"iw","isupport":{"casemapping":"rfc1459","prefix":[["o","@"],["v","+"]],"chantypes":"#&"}}}
{"type":"windows","windows":[{"wid":1,"number":1,"name":"status","status":true,"buffers":[1,2],"patterns":[]},{"wid":2,"number":2,"status":false,"buffers":[12],"patterns":[],"target":12}]}
{"type":"presence","present":true,"tui":{"focused":true,"lastInputAgo":12},"clients":[]}
{"type":"buffer","buffer":{"bid":1,"key":"status","kind":"status","name":"status","read":{"line":40100,"time":"2026-12-21T05:00:00.000Z"},"unread":{"events":0,"messages":0,"highlights":0},"lastLine":40100}}
{"type":"buffer","buffer":{"bid":2,"key":"server:libera","kind":"server","server":"libera","name":"libera","read":{"line":40220,"time":"2026-12-21T05:00:03.250Z"},"unread":{"events":0,"messages":0,"highlights":0},"lastLine":40220}}
{"type":"buffer","buffer":{"bid":12,"key":"channel:libera/#swift","kind":"channel","server":"libera","name":"#swift","topic":"Swift talk","topicBy":"alice","topicTime":"2026-12-20T18:01:00.000Z","modes":"+nt","joined":true,"read":{"line":40231,"time":"2026-12-21T05:40:12.120Z"},"unread":{"events":1,"messages":0,"highlights":1},"lastLine":40233}}
{"type":"lines","bid":1,"lines":[{"id":40100,"bid":1,"time":"2026-12-21T05:00:00.000Z","kind":"info","text":"swirc 0.2.0. Type /help for commands; Alt-1..9 switch windows; /quit exits.","highlight":false,"own":false,"level":"events"}],"gap":false}
{"type":"lines","bid":2,"lines":[{"id":40220,"bid":2,"time":"2026-12-21T05:00:03.250Z","kind":"notice","nick":"NickServ","text":"You are now identified for derek.","highlight":false,"own":false,"level":"messages"}],"gap":false}
{"type":"lines","bid":12,"lines":[{"id":40232,"bid":12,"time":"2026-12-21T05:56:50.000Z","kind":"join","text":"\u0002carol\u0002 [carol@203.0.113.7] has joined #swift","highlight":false,"own":false,"level":"events"},{"id":40233,"bid":12,"time":"2026-12-21T05:57:04.512Z","kind":"message","nick":"alice","prefix":"@","text":"\u0002hi\u0002 derek","highlight":true,"own":false,"level":"highlight"}],"gap":false}
{"type":"members","bid":12,"members":[{"nick":"alice","prefixes":"@","user":"alice","host":"example.org","account":"alice","away":false},{"nick":"carol","prefixes":"","user":"carol","host":"203.0.113.7","away":true},{"nick":"derek","prefixes":"","user":"derek","host":"user/derek","account":"derek","away":false}]}
{"re":2,"ok":true,"lastLine":40233}
```

### hello

swirc speaks first. `protocol` is the major version, and `minor` rises when something is
added. `swirc` is swirc's version, `relay` the name of the relay you reached, and `features`
what this swirc offers. `run` is random each time swirc starts: when it changes, swirc has
restarted and every id the front-end holds is stale. `authTimeout` is how many seconds the
front-end has to log in.

### auth

The first request must be `auth`, with the token and, optionally, a `client` with a `name`
(up to 64 characters) and `version` (up to 32). The name shows in swirc's `/relay` list and
in presence. The response gives the token's `scope` and a `clientId` for this connection,
unique across all relays while swirc runs.

The token goes only in this message, never in the URL or a header, because proxies log both.
Any other first request, or none within `authTimeout` seconds, closes the connection with
4002. A wrong token closes it with 4001, and so does any login while the relay is refusing
logins after 10 failures in a minute. A login past the relay's `max_clients` closes with 4009.

### sync

`sync` says what the front-end wants and what it already has. Every field is optional:

| Field | Meaning | Default |
|---|---|---|
| `text` | Which forms of message text to send: any of `"text"` (with IRC formatting codes), `"spans"` (parsed into styled runs) and `"plain"` (codes stripped) | `["text"]` |
| `lines` | Lines to send per buffer, 0 to 100,000 | The relay's `sync_lines` (100) |
| `members` | `"all"` sends nick lists and member events; `"none"` sends neither, and the [`members`](#members) request fetches one channel's list when needed | `"all"` |
| `have` | `{"run": …, "lines": {"<bid>": <newest line id held>}}` when reconnecting | Nothing held |

The snapshot comes as ordinary event messages, in this order: a `server` for each server, the
`windows`, the `presence`, a `buffer` for each buffer in bid order, a `lines` for each buffer,
a `members` for each channel, and a `list.progress` for each server with a channel list. Then
the response, whose `lastLine` is the newest line id swirc has given out. Live events follow
from the same moment, so nothing falls between the snapshot and them.

A `lines` message holds at most 500 lines; a buffer with more is sent in several, oldest
first. `gap` is true when lines the front-end doesn't have were dropped from memory before it
could get them, so its view of that buffer has a hole.

A notify-scope token gets the servers, windows, presence and buffers, but no lines, nick
lists or channel lists.

### Reconnecting

Connections drop: phones sleep, laptops change networks, Cloudflare restarts its servers. A
front-end reconnects, logs in again and syncs with `have`, naming the run and the newest line
it holds in each buffer. swirc then sends only newer lines, and skips the `lines` message for
buffers with nothing new. When a buffer has more new lines than `lines`, only the newest
come, with `gap: true`.

The snapshot still lists every server and buffer there is now, with every channel's nick list.
Anything the front-end holds that it doesn't list went away while the front-end was gone:
after the response, drop those servers and buffers, with their lines and members. Here
buffer 15, a query, was closed in the terminal in the meantime:

<!-- example: reconnect -->
```json
{"id":2,"type":"sync","lines":100,"have":{"run":"k3v9q2ab","lines":{"1":40100,"2":40220,"12":40232,"15":40234}}}
{"type":"server","server":{"name":"libera","network":"Libera.Chat","status":"connected","nick":"derek","away":false,"account":"derek","secure":true,"lagMs":42,"userModes":"iw","isupport":{"casemapping":"rfc1459","prefix":[["o","@"],["v","+"]],"chantypes":"#&"}}}
{"type":"windows","windows":[{"wid":1,"number":1,"name":"status","status":true,"buffers":[1,2],"patterns":[]},{"wid":2,"number":2,"status":false,"buffers":[12],"patterns":[],"target":12}]}
{"type":"presence","present":true,"tui":{"focused":true,"lastInputAgo":12},"clients":[]}
{"type":"buffer","buffer":{"bid":1,"key":"status","kind":"status","name":"status","read":{"line":40100,"time":"2026-12-21T05:00:00.000Z"},"unread":{"events":0,"messages":0,"highlights":0},"lastLine":40100}}
{"type":"buffer","buffer":{"bid":2,"key":"server:libera","kind":"server","server":"libera","name":"libera","read":{"line":40220,"time":"2026-12-21T05:00:03.250Z"},"unread":{"events":0,"messages":0,"highlights":0},"lastLine":40220}}
{"type":"buffer","buffer":{"bid":12,"key":"channel:libera/#swift","kind":"channel","server":"libera","name":"#swift","topic":"Swift talk","topicBy":"alice","topicTime":"2026-12-20T18:01:00.000Z","modes":"+nt","joined":true,"read":{"line":40231,"time":"2026-12-21T05:40:12.120Z"},"unread":{"events":1,"messages":0,"highlights":1},"lastLine":40233}}
{"type":"lines","bid":12,"lines":[{"id":40233,"bid":12,"time":"2026-12-21T05:57:04.512Z","kind":"message","nick":"alice","prefix":"@","text":"\u0002hi\u0002 derek","highlight":true,"own":false,"level":"highlight"}],"gap":false}
{"type":"members","bid":12,"members":[{"nick":"alice","prefixes":"@","user":"alice","host":"example.org","account":"alice","away":false},{"nick":"carol","prefixes":"","user":"carol","host":"203.0.113.7","away":true},{"nick":"derek","prefixes":"","user":"derek","host":"user/derek","account":"derek","away":false}]}
{"re":2,"ok":true,"lastLine":40233}
```

If `have.run` isn't swirc's current run, swirc has restarted since: `have` is ignored, the
snapshot is a fresh one, and the front-end should drop everything it held, since bids and
line ids from the old run mean nothing now. A buffer whose `lines` has `gap: true` lost lines
in between; the front-end can fill the hole with [`history`](#history).

### Closing

When swirc quits or the relay stops, each logged-in front-end gets a `shutdown` event, then a
close with 1001:

<!-- example: shutdown -->
```json
{"type":"shutdown","reason":"swirc is quitting"}
```

A front-end closes the connection whenever it likes. Its presence goes with it.

## Ids and keys

| Id | What it is | Lasts |
|---|---|---|
| `run` | Changes every time swirc starts | |
| `bid` | A buffer's number; kept when a query is renamed by a nick change | One run |
| `key` | A buffer's name in a stable, case-folded form: `status`, `server:libera`, `channel:libera/#swift`, `query:libera/alice`, `list:libera` | Across restarts |
| `id` of a line | swirc's line sequence, rising across all buffers in arrival order | One run |
| `wid` | A window definition's number | One run |
| `clientId` | One front-end connection | One run |

Because line ids rise across every buffer, a front-end can merge several buffers into one
view by sorting on `id`, as swirc's merged windows do. Front-end preferences that should
survive a restart, such as a pinned channel, belong on `key`.

## Objects

### Server

<!-- example: object-server -->
```json
{"name":"libera","network":"Libera.Chat","status":"connected","nick":"derek","away":false,"account":"derek","secure":true,"lagMs":42,"userModes":"iw","isupport":{"casemapping":"rfc1459","prefix":[["o","@"],["v","+"]],"chantypes":"#&"}}
```

- `name` is the server's name in swirc's config, and `network` the network's own name, once
  the server has said it.
- `status` is `disconnected`, `connecting`, `registering`, `connected` or `waiting` (to
  reconnect, at `reconnectAt`).
- `account` is set when logged in to services, `secure` when the link uses TLS, and `lagMs`
  once swirc has measured the lag.
- `isupport` is what a front-end needs to sort nick lists and recognize channel names:
  `prefix` lists each membership mode and its symbol, highest rank first.

### Buffer

<!-- example: object-buffer -->
```json
{"bid":12,"key":"channel:libera/#swift","kind":"channel","server":"libera","name":"#swift","topic":"Swift talk","topicBy":"alice","topicTime":"2026-12-20T18:01:00.000Z","modes":"+nt","joined":true,"read":{"line":40231,"time":"2026-12-21T05:40:12.120Z"},"unread":{"events":1,"messages":0,"highlights":1},"lastLine":40233}
```

- `kind` is `status`, `server`, `channel`, `query` or `list`. The status buffer has no
  `server`.
- `topic`, `topicBy`, `topicTime`, `modes` and `joined` are only on channels. `joined` is
  false after a kick and while the server is disconnected; the buffer stays open. Leaving a
  channel closes its buffer.
- `read` is the read marker: the id and time of the newest line the user has seen. `unread`
  counts the lines after it by level. See [Read markers](#read-markers-and-unread-counts).
- `lastLine` is the id of the buffer's newest line, absent when it has none.

A buffer has no member count. A front-end counts the members it holds.

### Line

<!-- example: object-line -->
```json
{"id":40233,"bid":12,"time":"2026-12-21T05:57:04.512Z","kind":"message","nick":"alice","prefix":"@","text":"\u0002hi\u0002 derek","highlight":true,"own":false,"level":"highlight"}
```

- `kind` is one of `message`, `action`, `notice`, `join`, `part`, `quit`, `nick`, `kick`,
  `mode`, `topic`, `info`, `error`, `notify` and `highlight-copy` (a highlight copied into
  the status buffer).
- `time` is UTC with milliseconds, from the server's `server-time` when it sends one.
  Front-ends format it themselves.
- `nick` is the sender of a message, action or notice, and `prefix` the sender's highest
  channel membership symbol, if any.
- The text comes in the forms the front-end asked for in sync: `text` with IRC formatting
  codes, `spans` parsed, `plain` with the codes stripped.
- `highlight` is set when the line mentions the user's nick or a highlight word. `own` is set
  on the user's own lines.
- `level` is the attention the line asks for: `none`, `events`, `messages` or `highlight`.
  Own lines are always `none`, and anything said in a private query is `highlight`.
- `replayed: true` marks a line swirc read back from its logs when the buffer opened. Show it
  dimmed. See [History](#history-and-the-log-files).
- A line from the log files, in a `history` response, has no `id` and has `"source":"log"`.

Message text comes from strangers on IRC. Show it as text, never as HTML, and keep control
characters from reaching anything that would act on them.

### Span

A run of text in one style, from IRC formatting codes. Only the styles in effect appear:

<!-- example: object-span -->
```json
{"text":"warning","b":true,"i":true,"u":true,"s":true,"m":true,"r":true,"fg":"#ff0000","bg":"#ff8800"}
```

`b` bold, `i` italic, `u` underline, `s` strikethrough, `m` monospace, `r` reverse. `fg` and
`bg` are colors: an mIRC palette index from 0 to 98, or `#rrggbb` from the hex color code.

### Member

<!-- example: object-member -->
```json
{"nick":"alice","prefixes":"@+","user":"alice","host":"example.org","account":"alice","away":false}
```

`prefixes` holds every membership symbol, highest rank first. `user`, `host` and `account`
are absent until swirc knows them.

### Window

swirc's own window definitions, which a front-end can offer as ready-made groups of buffers
or ignore. They are shared with the terminal, and a front-end changes them with `/window`
commands sent as [`input`](#input).

<!-- example: object-window -->
```json
{"wid":2,"number":2,"name":"chat","status":false,"buffers":[12,15],"patterns":["channel:libera/#swift*","query:*/*"],"target":12}
```

`number` is the window's position, the one Alt-2 jumps to in the terminal. `status` marks
the status window. `buffers` lists the bids it shows, `patterns` the patterns that pick
buffers for it, and `target` the buffer typed text goes to.

## Requests

| Type | Scope | Parameters | Result |
|---|---|---|---|
| [`auth`](#auth) | any | `token`, `client` | `scope`, `clientId` |
| [`sync`](#sync) | notify | `text`, `lines`, `members`, `have` | The snapshot, then `lastLine` |
| [`input`](#input) | full | `bid`, `wid`, `text`, `literal` | Nothing; effects arrive as events |
| [`history`](#history) | read | `bid`, `before`, `limit` | `lines`, `more`, `cursor` |
| [`read.mark`](#readmark) | read | `bid`, `line` | Nothing; a `buffer.read` event goes to everyone |
| [`members`](#members) | read | `bid` | `members` |
| [`buffer.open`](#bufferopen) | full | `server`, `nick` | `bid` |
| [`buffer.close`](#bufferclose) | full | `bid` | Nothing |
| [`list.query`](#listquery) | read | `server`, `filter`, `minUsers`, `maxUsers`, `sort`, `offset`, `limit` | `total`, `entries`, `receiving` |
| [`complete`](#complete) | full | `bid`, `text`, `cursor` | `start`, `end`, `candidates` |
| [`presence`](#presence) | any | `visible`, `focused`, `lastInputAgo` | Nothing |
| [`ping`](#ping) | any | `data` | `data` |

A request past the token's scope closes the connection with 4003.

### input

Runs `text` as if it were typed in a terminal window whose target is buffer `bid`: plain text
is sent to the channel or query, and `/commands` run, aliases, `/msg`, `/join`, `/notify`,
`/reload` and `/quit` included. A line starting with `//` is sent as a message starting with
`/`, and `literal: true` sends the text as a message even when it starts with `/`. Text of
several lines is always sent as messages, one per line, as a paste would be. Command output
goes to buffer `bid`, or to a server buffer for commands about another server.

The response only says the input was accepted. What it does arrives as events, such as the
line for your own message:

<!-- example: input -->
```json
{"id":3,"type":"input","bid":12,"text":"hello everyone"}
{"type":"line","line":{"id":40234,"bid":12,"time":"2026-12-21T05:58:00.000Z","kind":"message","nick":"derek","text":"hello everyone","highlight":false,"own":true,"level":"none"}}
{"re":3,"ok":true}
```

Commands that change only what the terminal shows don't run from a front-end: `/clear`,
`/lastlog`, and the `/window` commands for the terminal's focus, splits and nick list
(`goto`, `show`, `hide`, `only`, `next`, `prev`, `nicklist`, `target`). `/join` from a
front-end doesn't move the terminal's focus:

<!-- example: input-refused -->
```json
{"id":4,"type":"input","bid":12,"text":"/window goto 3"}
{"re":4,"ok":false,"error":{"code":"terminal_only","message":"/window goto changes what the terminal shows, so it only works there"}}
```

Window definitions are shared with the terminal, though, so the `/window` commands that
change them (`new`, `add`, `remove`, `name`, `move`, `close`, and `list` to see them),
`/close` and `/join -here` work from a front-end, and the terminal's windows change with
them; its focus stays where it is. They act on window `wid` when the input has one, and
otherwise on the first window that shows `bid`: a front-end showing one of swirc's windows
sends its `wid`, and one showing a single buffer can leave it out. A `wid` swirc doesn't know
gets `no_such_window`. `/window new` makes a window without showing it anywhere; it is the
`wid` the front-end hasn't seen before. The `windows` event comes before the response:

<!-- example: input-window -->
```json
{"id":16,"type":"input","bid":12,"wid":2,"text":"/window add query:*/*"}
{"type":"windows","windows":[{"wid":1,"number":1,"name":"status","status":true,"buffers":[1,2],"patterns":[]},{"wid":2,"number":2,"status":false,"buffers":[12,15],"patterns":["query:*/*"],"target":12}]}
{"re":16,"ok":true}
```

Input is refused whole with `too_many_lines` when it would go out as more than 100 IRC
messages (a long line is split, and each part counts), and with `too_long` for a command line
over 4096 bytes.

### history

Up to `limit` lines (at most 500, default 100) older than `before`, oldest first. Without
`before`, the newest lines. `more` says whether there are older ones.

`before` is the id of the oldest line the front-end has, or the `cursor` from the previous
response. Once a buffer's lines in memory run out, history goes on into swirc's log files:
those lines have no id, so when the next page continues in the logs, the response has a
`cursor` to pass as `before`. The rule for paging back is: if the response has a `cursor`,
pass it; otherwise pass the oldest line's `id`. A cursor from another buffer gets
`bad_request`.

<!-- example: history -->
```json
{"id":5,"type":"history","bid":12,"before":40232,"limit":3}
{"re":5,"ok":true,"lines":[{"source":"log","bid":12,"time":"2026-12-20T22:10:05.000Z","kind":"message","nick":"bob","text":"see you tomorrow","highlight":false,"own":false,"level":"messages"},{"id":40230,"bid":12,"time":"2026-12-20T22:14:41.000Z","kind":"info","text":"bob [bob@198.51.100.4] has quit [Quit: bye]","highlight":false,"own":false,"level":"events","replayed":true},{"id":40231,"bid":12,"time":"2026-12-21T05:40:12.120Z","kind":"message","nick":"alice","prefix":"@","text":"morning","highlight":false,"own":false,"level":"messages"}],"more":true,"cursor":"log:2026-12-20:18342"}
{"id":6,"type":"history","bid":12,"before":"log:2026-12-20:18342","limit":3}
{"re":6,"ok":true,"lines":[{"source":"log","bid":12,"time":"2026-12-20T22:09:30.000Z","kind":"action","nick":"derek","text":"waves","highlight":false,"own":true,"level":"none"},{"source":"log","bid":12,"time":"2026-12-20T22:09:58.000Z","kind":"message","nick":"bob","prefix":"+","text":"derek: night","highlight":true,"own":false,"level":"highlight"}],"more":false}
```

See [History and the log files](#history-and-the-log-files) for what a line read from a log
keeps.

### read.mark

Moves buffer `bid`'s read marker forward to line `line`, once the front-end has shown that
line to the user, for example while the buffer is on screen and the browser tab is visible.
Markers only move forward: an older line changes nothing and sends no event, and a line past
the newest counts as the newest. When the marker moves, every front-end, this one included,
gets a `buffer.read` event, and the terminal clears that buffer's activity:

<!-- example: read-mark -->
```json
{"id":7,"type":"read.mark","bid":12,"line":40233}
{"type":"buffer.read","bid":12,"read":{"line":40233,"time":"2026-12-21T05:57:04.512Z"},"unread":{"events":0,"messages":0,"highlights":0}}
{"re":7,"ok":true}
```

### members

One channel's nick list, in the terminal's order (by rank, then by nick). It includes every
change made before the response, and the [`member` and `members`](#members-and-member)
events after it are changes since. For a front-end that synced with `"members":"none"`, this
also subscribes it to that channel's member events from then on, until the buffer closes, so
the list it holds stays right.

<!-- example: members -->
```json
{"id":8,"type":"members","bid":12}
{"re":8,"ok":true,"members":[{"nick":"alice","prefixes":"@","user":"alice","host":"example.org","account":"alice","away":false},{"nick":"carol","prefixes":"","user":"carol","host":"203.0.113.7","away":true},{"nick":"derek","prefixes":"","user":"derek","host":"user/derek","account":"derek","away":false}]}
```

A buffer that isn't a channel gets `bad_request`.

### buffer.open

Opens a query with `nick` on `server` and answers with its bid, without moving the terminal's
focus. If the query is already open, it answers with that one's bid. A new query comes with a
`buffer` event first, and lines replayed from its logs if there are any:

<!-- example: buffer-open -->
```json
{"id":9,"type":"buffer.open","server":"libera","nick":"alice"}
{"type":"buffer","buffer":{"bid":15,"key":"query:libera/alice","kind":"query","server":"libera","name":"alice","read":{"line":40233},"unread":{"events":0,"messages":0,"highlights":0}}}
{"re":9,"ok":true,"bid":15}
```

An unknown server, or a nick that isn't one, gets `bad_request`. To join a channel, send
`/join #channel` with [`input`](#input).

### buffer.close

Closes a query or channel list at once, with a `buffer.closed` event. A joined channel is
parted instead, and its buffer closes when the server confirms the part. The status and
server buffers can't be closed (`bad_request`).

<!-- example: buffer-close -->
```json
{"id":10,"type":"buffer.close","bid":15}
{"type":"buffer.closed","bid":15}
{"re":10,"ok":true}
```

### list.query

A page of a server's channel list, filtered and sorted without touching the terminal's
`/LIST` browser. Start or refresh the list by sending `/list` with [`input`](#input), and
watch `list.progress` events while it arrives.

| Parameter | Meaning | Default |
|---|---|---|
| `server` | The server's name | Required |
| `filter` | Text the name or topic must contain, case ignored; up to 200 characters | Everything |
| `minUsers`, `maxUsers` | Bounds on the user count | No bounds |
| `sort` | `users` (most first) or `name` | `users` |
| `offset`, `limit` | The page: `limit` is at most 500 | 0, 100 |

<!-- example: list-query -->
```json
{"id":11,"type":"list.query","server":"libera","filter":"swift","minUsers":10,"limit":2}
{"re":11,"ok":true,"total":5,"entries":[{"name":"#swift","users":812,"topic":"Swift talk"},{"name":"#swift-lang","users":240,"topic":"The Swift language"}],"receiving":false}
```

`total` counts every match, and `receiving` is true while the server is still sending the
list.

### complete

Tab completion, as the terminal would complete in a window whose target is `bid`: nicks,
`/commands`, channels and more. `cursor` is where the caret is, as a UTF-16 offset into
`text` (what JavaScript strings count), and defaults to the end. The result says which range
of `text` to replace (`start` to `end`, also UTF-16 offsets) and the candidates, best first,
with the suffix the terminal would add:

<!-- example: complete -->
```json
{"id":12,"type":"complete","bid":12,"text":"al","cursor":2}
{"re":12,"ok":true,"start":0,"end":2,"candidates":["alice: "]}
```

### presence

Tells swirc what the user is doing in this front-end: whether it is `visible` (a visible
browser tab, an app in the foreground), which buffer it shows (`focused`, a bid), and how
many seconds since the user's last input there (`lastInputAgo`). Send it when any of these
change. swirc combines every front-end's report with the terminal's focus and idle time, and
sends a [`presence`](#presence-1) event to everyone, shortly after the response, when the
result changes:

<!-- example: presence -->
```json
{"id":13,"type":"presence","visible":true,"focused":12,"lastInputAgo":4}
{"re":13,"ok":true}
{"type":"presence","present":true,"tui":{"focused":false,"lastInputAgo":1840},"clients":[{"clientId":7,"name":"swirc-web","visible":true,"focused":12,"lastInputAgo":4}]}
```

A `focused` bid that has just closed counts as no buffer. See [Presence and
notifications](#presence-and-notifications) for what swirc does with it.

### ping

Answers at once with the `data` it was given, which may be any JSON value:

<!-- example: ping -->
```json
{"id":14,"type":"ping","data":"t1"}
{"re":14,"ok":true,"data":"t1"}
```

## Events

| Type | When | Scope |
|---|---|---|
| `server` | A server's details changed, or it was added | any |
| `server.removed` | A server is gone | any |
| `windows` | Window definitions changed | any |
| `buffer` | A buffer opened or its details changed | any |
| `buffer.closed` | A buffer closed | any |
| `buffer.read` | A read marker moved | any |
| `line` | A line was added to a buffer | read |
| `lines` | A buffer's lines, in a snapshot | read |
| `members` | A channel's whole nick list, in a snapshot or after many changes at once | read |
| `member` | Members joined, changed or left | read |
| `list.progress` | A channel list is arriving | read |
| `presence` | Combined presence changed | any |
| `notification` | Something asks for the user's attention | any |
| `shutdown` | swirc is quitting or the relay is stopping | any |

Member events go only to front-ends that synced with nick lists, or that asked for that
channel's list with [`members`](#members).

### line

<!-- example: line -->
```json
{"type":"line","line":{"id":40235,"bid":12,"time":"2026-12-21T05:58:30.000Z","kind":"message","nick":"bob","prefix":"+","text":"derek: did the \u000304build\u0003 pass?","highlight":true,"own":false,"level":"highlight"}}
```

There is no unread event per line: a front-end adds each line newer than the buffer's read
marker to that buffer's count for the line's level (own lines never count), and a
`buffer.read` event sets the counts to swirc's.

The same line for a front-end that synced with `"text":["spans","plain"]`:

<!-- example: line-spans -->
```json
{"type":"line","line":{"id":40235,"bid":12,"time":"2026-12-21T05:58:30.000Z","kind":"message","nick":"bob","prefix":"+","spans":[{"text":"derek: did the "},{"text":"build","fg":4},{"text":" pass?"}],"plain":"derek: did the build pass?","highlight":true,"own":false,"level":"highlight"}}
```

### buffer and buffer.closed

`buffer` sends the whole buffer when it opens and when its details change, such as a new
topic, modes, or `joined`. It is not sent for each new line: `lastLine` and `unread` are
current when a `buffer` event is sent, and between them the front-end keeps them itself.

<!-- example: buffer -->
```json
{"type":"buffer","buffer":{"bid":12,"key":"channel:libera/#swift","kind":"channel","server":"libera","name":"#swift","topic":"Swift 6.4 is out","topicBy":"alice","topicTime":"2026-12-21T06:00:00.000Z","modes":"+nt","joined":true,"read":{"line":40233,"time":"2026-12-21T05:57:04.512Z"},"unread":{"events":1,"messages":0,"highlights":1},"lastLine":40236}}
{"type":"buffer.closed","bid":15}
```

A query renamed by a nick change keeps its bid and comes as a `buffer` event with the new
`key` and `name`.

### buffer.read

<!-- example: buffer-read -->
```json
{"type":"buffer.read","bid":12,"read":{"line":40236,"time":"2026-12-21T06:00:00.000Z"},"unread":{"events":0,"messages":0,"highlights":0}}
```

### members and member

`members` carries a channel's whole nick list and replaces the one the front-end holds for
that bid. It comes in a snapshot, and also live, in place of `member` events, whenever more
than 32 members change at once: when swirc joins a channel with more than 32 users, after a
netsplit or a netjoin, and when it rejoins after reconnecting. Otherwise `member` events
change the list: `add` with the members who joined (or the new nick after a nick change),
`change` with members whose prefixes, away state or account changed, and `remove` with the
nicks that left (or the old nick). Here bob joins, gets voice and carol leaves; then a
netjoin brings back too many people to list one by one, so the whole list comes (shortened
here):

<!-- example: member -->
```json
{"type":"member","bid":12,"op":"add","members":[{"nick":"bob","prefixes":"","user":"bob","host":"198.51.100.4","away":false}]}
{"type":"member","bid":12,"op":"change","members":[{"nick":"bob","prefixes":"+","user":"bob","host":"198.51.100.4","away":false}]}
{"type":"member","bid":12,"op":"remove","nicks":["carol"]}
{"type":"members","bid":12,"members":[{"nick":"alice","prefixes":"@","user":"alice","host":"example.org","account":"alice","away":false},{"nick":"bob","prefixes":"+","user":"bob","host":"198.51.100.4","away":false},{"nick":"dave","prefixes":"","user":"dave","host":"192.0.2.44","away":false},{"nick":"derek","prefixes":"","user":"derek","host":"user/derek","account":"derek","away":false}]}
```

### server and server.removed

<!-- example: server -->
```json
{"type":"server","server":{"name":"libera","network":"Libera.Chat","status":"waiting","nick":"derek","away":false,"secure":true,"userModes":"","reconnectAt":"2026-12-21T06:05:30.000Z","isupport":{"casemapping":"rfc1459","prefix":[["o","@"],["v","+"]],"chantypes":"#&"}}}
{"type":"server.removed","name":"oftc"}
```

### windows

The whole list of window definitions, each time any of them changes:

<!-- example: windows -->
```json
{"type":"windows","windows":[{"wid":1,"number":1,"name":"status","status":true,"buffers":[1,2],"patterns":[]},{"wid":2,"number":2,"status":false,"buffers":[12],"patterns":[],"target":12},{"wid":3,"number":3,"name":"chat","status":false,"buffers":[15],"patterns":["query:*/*"],"target":15}]}
```

### list.progress

<!-- example: list-progress -->
```json
{"type":"list.progress","server":"libera","count":1200,"receiving":true}
{"type":"list.progress","server":"libera","count":2450,"receiving":false}
```

### presence

<!-- example: presence-event -->
```json
{"type":"presence","present":false,"tui":{"focused":false,"lastInputAgo":2400},"clients":[{"clientId":7,"name":"swirc-web","visible":false,"lastInputAgo":560}]}
```

`present` is true when the terminal has focus or any front-end is visible. `tui` is the
terminal: `focused`, and seconds since the last key press (absent before the first). Each
front-end that reported presence is in `clients`. A change to idle times alone sends no
event; the times are current whenever one is sent.

### notification

Something that asks for the user's attention: a highlight, a private message (not a notice),
being kicked, or a nick on the `/notify` list coming online. Here the terminal counts as
focused, as it does in tmux without focus events, but nobody has typed in it for 40 minutes:

<!-- example: notification -->
```json
{"type":"notification","line":40235,"bid":12,"key":"channel:libera/#swift","reason":"highlight","title":"bob in #swift","body":"derek: did the build pass?","present":true,"presence":{"present":true,"tui":{"focused":true,"lastInputAgo":2400},"clients":[]}}
{"type":"notification","reason":"notify","server":"libera","nick":"alice","title":"alice is online","body":"on libera","present":true,"presence":{"present":true,"tui":{"focused":true,"lastInputAgo":2410},"clients":[]}}
```

`reason` is `highlight` (being kicked counts as one), `private` or `notify`. `line`, `bid`
and `key` say where it happened; a `notify` alert has `server` and `nick` instead. `present`
is whether the user was looking at swirc anywhere, and `presence` the details, with current
idle times. `title` and `body` are plain
text, at most 80 and 200 characters. See [Presence and
notifications](#presence-and-notifications).

## Scopes

Each token has a scope:

| Scope | Can send | Receives | Meant for |
|---|---|---|---|
| `full` | Every request | Every event | The web app, native apps |
| `read` | `sync`, `history`, `read.mark`, `members`, `list.query`, `presence`, `ping` | Every event | Read-only views on a machine you trust less |
| `notify` | `sync`, `presence`, `ping` | Servers, windows, buffers, read markers, presence, notifications, shutdown: no lines, nick lists or channel lists | A push agent |

A request past the scope closes the connection with 4003. `/reload` can change a token's
scope; front-ends logged in with it are then closed with 4003 and log in again.

A `full` token can do anything the person at the terminal can, `/quote` and `/quit`
included, but never run a shell command: swirc runs one only for a `*_command` secret in
`config.toml`, and nothing over the relay can change that file.

## History and the log files

swirc keeps each buffer's newest `ui.scrollback_lines` lines (5000 by default) in memory. Past
that, history comes from swirc's log files, one per buffer per day.

**Replay.** When swirc opens a buffer that has logs, at startup or later, it reads the newest
`logging.backfill_lines` lines (100 by default) into it before any live line. They have ids
like any other line, carry `"replayed":true`, and count as read.

**Paging.** A [`history`](#history) request that runs past memory goes on into the logs, as
far back as they go. Lines from the logs have no `id` and carry `"source":"log"`, and the
response's `cursor` says where the next page starts. A cursor works only for the buffer it
came from.

**What a line from the logs keeps.** The logs hold the time to the second, the nick, its
channel prefix on messages, and the text. So such a line:

- comes back as `message`, `action`, `notice` or `info`: joins, parts, mode changes and the
  other events all become `info`;
- has `highlight` and `own` worked out again against the current nick and highlight words;
- has no formatting if logging strips it (`logging.strip_formatting`, on by default);
- shows control characters as visible symbols, as the log files do.

**Where history stops.** Paging ends with `more: false` when the logs run out, when the
server's logging is off, and in two cases where the logs can't continue what memory holds:

- the lines in memory are from another name's logs: a query renamed by a nick change, or a
  log directory changed by `/reload`, until those lines leave memory;
- the front-end asks for lines before one that memory has since dropped, since where that
  line was in the logs is no longer known. Sync again to start over from what memory holds.

## Read markers and unread counts

Each buffer has a read marker: the id and time of the newest line the user has seen. It only
moves forward, from any front-end (`read.mark`) or the terminal (a buffer in a pane scrolled
to the bottom while the terminal has focus), and every move goes to every front-end as a
`buffer.read` event. Unread counts are the lines after the marker, by level; own lines never count.

Markers live in memory only. After swirc restarts, every buffer starts read, and lines
replayed from the logs count as read.

## Presence and notifications

Push notifications belong in a front-end: swirc never talks to a push service or holds its
credentials. A push agent is a front-end, usually with a `notify` token, that stays connected
and decides when to alert a phone.

swirc decides what asks for attention the way it decides the terminal's own desktop
notification: highlights, private messages, being kicked, and `/notify` nicks coming online.
Two things differ:

- Nothing is sent for a buffer that a visible front-end shows (from its `presence` reports):
  the user is reading it there.
- A notification still goes to front-ends when the terminal shows the buffer. Terminals in
  tmux or screen often pass on no focus events, so swirc counts the terminal as focused all
  the time. The event carries `presence` with the terminal's current idle time instead.

A push agent might alert the phone when no front-end is visible and the terminal has been
idle for five minutes. Notifications are limited by `notify.desktop_per_minute`, counted apart
from the terminal's.

## Errors

| Code | Meaning |
|---|---|
| `bad_request` | A parameter is missing, of the wrong type or out of range; the message says which |
| `no_such_buffer` | No buffer has that bid (it may have just closed) |
| `no_such_window` | No window has that wid (it may have just closed) |
| `unknown_request` | No request has that type |
| `already_authenticated` | `auth` on a connection that is logged in |
| `shutting_down` | swirc is quitting |
| `terminal_only` | A command that only changes what the terminal shows |
| `too_many_lines` | Input that would send too many IRC messages at once |
| `too_long` | A command line over the length limit |

<!-- example: error -->
```json
{"id":15,"type":"history","bid":99}
{"re":15,"ok":false,"error":{"code":"no_such_buffer","message":"No buffer 99"}}
```

## Close codes

| Code | Meaning | What to do |
|---|---|---|
| 1000 | Normal close, or `/relay kick` in the terminal | |
| 1001 | swirc is quitting, or the relay stopped or restarted | Reconnect with backoff |
| 1003 | A binary frame | Fix the front-end |
| 1007 | Text that isn't UTF-8 | Fix the front-end |
| 1009 | A message over 64 KiB | Fix the front-end |
| 4001 | Wrong token, too many failed logins on this relay, or `/reload` removed or changed the token | Check the token; retry later |
| 4002 | No `auth` in time, or another request first | Log in first |
| 4003 | A request past the token's scope, or the token's scope changed | Check the token |
| 4008 | The front-end fell too far behind | Reconnect and sync with `have` |
| 4009 | The relay has `max_clients` front-ends already | Retry later |
| 4400 | Not a JSON object, or a request without an id | Fix the front-end |

## Limits

| What | Limit |
|---|---|
| A message from a front-end | 64 KiB |
| Bytes waiting to go to one front-end | 4 MiB, for at most 5 seconds |
| `sync` `lines` | 100,000 per buffer |
| `history` and `list.query` `limit` | 500 |
| A request id string | 128 bytes |
| A token | 1024 bytes |
| `client.name`, `client.version` | 64 and 32 characters |
| `buffer.open` `nick` | 64 bytes |
| `input` | 100 IRC messages, and 4096 bytes for a command |
| `complete` `text` | 4096 bytes |
| `list.query` `filter` | 200 characters |
| A history `cursor` | 64 bytes |
| Time to log in | 10 seconds |
| Failed logins | 10 a minute per relay, then every login is refused until the oldest is a minute old |
| Connections open at once, logged in or not | Twice `max_clients` plus 4, at least 12 |

## Versions

`protocol` in `hello` is the major version, 1 here, and the WebSocket subprotocol is
`swirc.v1`. A change that breaks front-ends gets a new major version and subprotocol. New
requests, events and fields raise `minor`, so front-ends must ignore what they don't know.
`features` names optional parts a front-end can check for: `history`, `members`, `presence`
and `notify`.
