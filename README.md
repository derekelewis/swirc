# swirc

A minimalistic, modern, Swift-based ircII-style IRC client for the terminal on macOS and Linux,
with few third-party dependencies. It draws its own full-screen interface with ANSI escape
sequences (no curses) and talks to servers with SwiftNIO.

- Several servers at once, each with its own nick, user name and real name, falling back to
  global defaults.
- TLS (with optional client certificates) and SASL PLAIN or EXTERNAL, plus IRCv3 capabilities
  such as `server-time`, `multi-prefix`, `away-notify`, `account-notify`, `extended-join`,
  `chghost` and `MONITOR`.
- A window per channel and per private conversation, and a status window for everything the
  servers say.
- ircII-style merged windows: one window can show any mix of channels and queries from any
  server, chosen with patterns. `Ctrl-X` picks which of them your typing goes to.
- A nick list beside each channel.
- A channel list browser (`/list`) that sorts by users or name and filters as you type.
- A global notify list: you are told when a watched nick comes online on any server.
- Highlights on your nick and chosen words, copied to the status window, with desktop
  notifications through the terminal (OSC 777, OSC 9 or the bell).
- Plain-text logs, one file per channel or query per day.
- irssi-style command aliases: `/alias a1 /msg $0 blah blah blah`, then `/a1 bob`.
- [Lua scripts](docs/scripting.md) that react to events, change text, and add commands and settings.
- Automatic reconnect with backoff, lag checks, and flood control.

DCC and inline media are intentionally left out.

## Installing

With [Homebrew](https://brew.sh), on macOS 26 or later or on Linux:

```sh
brew install derekelewis/swirc/swirc
```

That adds the [derekelewis/homebrew-swirc](https://github.com/derekelewis/homebrew-swirc) tap
and installs the latest release's prebuilt binary, for Apple silicon and Intel Macs and for
x86_64 and arm64 Linux. `brew upgrade` picks up new releases.

On Linux without Homebrew, download the binary from the
[latest release](https://github.com/derekelewis/swirc/releases/latest) yourself. The Linux
binaries are statically linked, so they run on any x86_64 or aarch64 distribution with nothing else
installed:

```sh
curl -fsSLO https://github.com/derekelewis/swirc/releases/latest/download/swirc-linux-$(uname -m).tar.gz
tar xzf swirc-linux-$(uname -m).tar.gz
install swirc-linux-$(uname -m)/swirc ~/.local/bin/    # or anywhere on your PATH
```

Each tarball has a `.sha256` file beside it, and holds the license and the notices of the
libraries built into the binary. Releases after 0.1.1 also have a signed tag and a build
attestation for each tarball: a record, signed by GitHub, that swirc's release workflow built
it from the tagged commit. To check a tarball with the GitHub CLI:

```sh
gh attestation verify swirc-linux-$(uname -m).tar.gz -R derekelewis/swirc
```

## Building

swirc needs Swift 6.4 or later: on macOS that is Xcode 27 or its command line tools, which
need macOS 26.6 or later. The binary runs on macOS 26 or later. On Linux, use the Swift 6.4 toolchain from swift.org.

```sh
swift build -c release
cp .build/release/swirc ~/.local/bin/        # or anywhere on your PATH
```

On Linux, `swift build -c release --static-swift-stdlib` makes a binary that runs without
the Swift runtime installed. The release binaries go one step further: they are built with
the [Static Linux SDK](https://www.swift.org/documentation/articles/static-linux-getting-started.html)
(`swift build -c release --swift-sdk x86_64-swift-linux-musl`), which links in musl as well,
so they don't depend on the distribution's glibc. `.github/workflows/release.yml` builds
them, and the universal macOS binary, and attaches them to each GitHub release.

Run the tests with `swift test`. They include a small in-process IRC server, so they need no
network. `.github/workflows/ci.yml` builds swirc and runs the tests on macOS and Linux for every
pull request and every push to `main`.

Every target is built with Swift's strict memory-safety checking, and its warnings are errors:
code that uses raw pointers or another escape hatch must be marked `unsafe`, so
`grep -rn "unsafe " Sources` lists all of it. In TerminalUI the libc calls that take pointers
live in `POSIX.swift`.

## Configuration

swirc reads `$XDG_CONFIG_HOME/swirc/config.toml`, which is usually `~/.config/swirc/config.toml`.
Without a config file it starts with defaults and you can `/connect` by hand, or set up servers with `/server add` and `/save`.

```sh
mkdir -p ~/.config/swirc
swirc --sample-config > ~/.config/swirc/config.toml
chmod 600 ~/.config/swirc/config.toml
swirc --check-config
```

A fuller example:

```toml
quit_message = "swirc"

[identity]                  # defaults for every server
nick = "yournick"
alt_nicks = ["yournick_", "yournick__"]
user = "yournick"
realname = "Your Name"

[ui]
timestamp_format = "%H:%M"  # strftime format; "" hides timestamps
nicklist = true
nicklist_width = 16
scrollback_lines = 5000
auto_windows = true         # a window per channel and query, unless a [[windows]] entry claims it
completion_suffix = ": "    # added after a nick completed at the start of the line
paste_confirm_lines = 1     # pastes that make more messages than this ask before sending
paste_detect_ms = 20        # without bracketed paste, keys this close together are a burst (0: off)
new_queries_per_minute = 5  # past this, private messages from new nicks wait in the server window (0: no limit)

[notify]
nicks = ["alice", "bob"]    # alert when they come online on any server
highlight_words = ["swirc"]
desktop = "osc777"          # osc777, osc9, bell or none
desktop_per_minute = 5      # at most this many notifications a minute (0: no limit)
highlights_to_status = true

[logging]
enabled = true
directory = "~/.local/share/swirc/logs"
strip_formatting = true
backfill_lines = 100        # lines read back from the logs when a channel or query opens (0: none)

[ctcp]
version = false             # true answers CTCP VERSION (it names swirc and your OS)

[aliases]                   # see Aliases below; /alias adds more while swirc runs
ns = "/msg NickServ $*"
slap = "/me slaps $0 around a bit with a large trout"

[scripts]                   # see Scripts below
load = ["rejoin"]

[[servers]]
name = "libera"
host = "irc.libera.chat"
port = 6697                 # defaults to 6697 with TLS, 6667 without
tls = true
channels = ["#swift", "#secret hunter2"]   # "#channel key"
sasl_mechanism = "plain"
sasl_username = "yournick"
sasl_password_command = "security find-generic-password -s libera -w"
perform = ["MODE $nick +i"]

[[servers]]
name = "oftc"
host = "irc.oftc.net"
nick = "yournick_oftc"         # overrides [identity] on this server
tls_client_cert = "~/.config/swirc/oftc.pem"
sasl_mechanism = "external"

# A merged window: two channels from different networks plus every private conversation.
[[windows]]
name = "chat"
buffers = ["channel:libera/#swift", "channel:oftc/#debian", "query:*/*"]
```

Passwords can be written as `password`, read from an environment variable with
`password_env`, or printed by a command with `password_command` (the same three forms work
for `sasl_password`). swirc warns at startup if the file holds a plain password and other
users can read it.

Other server keys: `tls_verify` (default true), `tls_client_key` (when the key is not in the
certificate file), `autoconnect`, `log`, `quit_message`, `reconnect`, `user`, `realname`,
`alt_nicks`, `sasl_mechanism` (`plain` when there is a `sasl_password`), `sasl_required` (default true: when the login fails, disconnect
and try again later rather than go on without it).

### Changing settings while swirc runs

`/set` shows and changes settings, and `/save` writes the changes to the config file.

```
/set                                      list the general settings
/set paste                                list settings with "paste" in their name
/set servers.libera                       list what is set for libera
/set ui.nicklist off                      change a setting now
/set servers.libera.nick othernick        used the next time libera connects
/set servers.libera.channels #swift "#secret hunter2"
/set -default ui.nicklist                 go back to swirc's default
/save                                     keep the changes for next time
```

Names are those of the config file: the table, a dot and the key, with `servers.<name>.` for a
server. `Tab` completes them. On and off settings take `on` or `off`. A list is words separated by
spaces, with double quotes around one that has a space in it, and `""` is an empty value. A value
the config file wouldn't accept is refused with the reason. Changes apply as they do on `/reload`,
so connection settings wait for the next connect. Passwords show as `***`,
and `perform` only as a count, since its commands can hold passwords.

`/save` changes only the lines of the settings you changed and leaves your comments and everything
else alone. A list you changed goes on one line. If it can't make a change safely, it says so and
leaves the file as it was. Until you `/save`, changes last until swirc quits or you `/reload`.

`/set` doesn't change aliases or the notify list, which have `/alias` and `/notify`, or
`[[windows]]` and `[[relay]]`: edit the file and `/reload` for those.

### Adding, changing and removing servers

`/server` sets up servers without editing the file. As with `/set`, changes work at once and
`/save` keeps them for next time.

```
/server add irc.libera.chat               named libera, on port 6697 with TLS
/server add work irc.example.net 6667     a name of your own; port 6667 means no TLS (or say -tls, -notls)
/server add libera                        keep a server you reached with /connect
/server modify libera                     list what is set for libera
/server modify libera nick othernick      change a setting, the same as /set servers.libera.nick
/server modify libera channels #swift #irc
/server modify libera sasl_password_command security find-generic-password -s libera -w
/server remove libera
/server list                              the same as /servers
```

Adding a server doesn't connect to it, so you can set a nick or a login first; then `/connect libera`.
It connects by itself when swirc starts, unless you add it with `-noauto`. Everything a `[[servers]]`
table can hold works after `/server modify <name>`, and `Tab` completes it.

`/server remove` disconnects, closes the server's windows and, once you `/save`, takes its table out of
the config file, but leaves comments around it. Until then `/reload` brings it back. Logs are kept.
`/server` with a name or a host is still the same as `/connect`.

### Reloading the config

`/reload` reads the config file again while swirc runs. If the file has an error, swirc shows it
and keeps the settings it has.

- `[aliases]`, `[ui]`, `[notify]`, `[logging]`, `[ctcp]` and `quit_message` apply at once. Old lines take a
  new timestamp format, and a smaller `scrollback_lines` drops the oldest lines.
- `[scripts]` applies at once too. Scripts added to `load` are loaded and ones taken out are unloaded; the
  others keep running, and `/script reload` loads them again.
- New `[[servers]]` are added, and connect if `autoconnect` is on. Channels added to a server's
  `channels` are joined straight away.
- Other changes to a server, and to `[identity]`, are used the next time it connects, so nothing
  is dropped: `/reconnect <server>` to use them now. Secrets given as `*_password_command` are
  read again for a server whose connection settings changed or whose SASL login failed.
- A server taken out of the file stays until you `/server remove` it. New `[[windows]]` are created;
  windows you already have are left alone.
- `/alias`, `/notify` and `/ignore` changes in `state.json` still apply on top. `/set` and `/server` changes you
  did not `/save` are dropped.

SIGHUP still means the terminal went away, so swirc quits on it rather than reloading.

### Window patterns

Patterns pick buffers for `[[windows]]` and for `/window add`. `*` and `?` are wildcards and
names match without regard to case.

| Pattern | Matches |
| --- | --- |
| `channel:libera/#swift` | one channel |
| `channel:*/#rust*` | channels starting with `#rust` on any server |
| `query:*/*` | every private conversation |
| `query:libera/alice` | one person on one server |
| `server:libera` | messages from the server itself |
| `status` | the status window's own messages |

A buffer shown by a configured window gets no window of its own. In a merged window each line
is labelled with where it came from, the status bar shows which channel or query your typing
goes to, and `Ctrl-X` moves to the next one.

A channel you `/join` goes to whichever window's patterns match it, wherever you typed the
command; if none match, it gets its own window. `/join -here #channel` puts it in the window you
are in instead, as if you had also run `/window add channel:<server>/#channel` there. A channel
you are already in moves into the window, and its own window closes.

Closing a merged window (`/window close` or `/close`) closes the view, not the conversations:
its channels stay joined, and each channel or query that no other window shows gets its own
window back with its scrollback (or goes to the status window when `auto_windows` is off). A
`[[windows]]` window closed this way comes back on `/reload` or the next start.

## Keys

| Key | Action |
| --- | --- |
| `Alt-1` … `Alt-9`, `Alt-0` | windows 1 to 10 |
| `Alt-Q` … `Alt-O` | windows 11 to 19 |
| `F1` … `F12` | windows 1 to 12 |
| `Ctrl-N`, `Ctrl-P`, `Alt-→`, `Alt-←` | next or previous window |
| `Alt-A` | the window that most needs attention |
| `Ctrl-X` | next target in a merged window; next server in the status window |
| `PgUp`, `PgDn`, mouse wheel | scroll back and forward |
| `Shift-PgUp`, `Shift-PgDn`, mouse wheel over the nick list | scroll the nick list |
| `Esc`, `Ctrl-G`, `Ctrl-End` | back to the newest lines |
| `Tab`, `Shift-Tab` | complete nicks, channels and commands; press again to cycle |
| `↑`, `↓` | input history (move the selection in the channel list) |
| `Alt-S` | change the channel list's sort |
| `Alt-N` | show or hide the nick list |
| `Ctrl-B`, `Ctrl-C`, `Ctrl-_`, `Ctrl-]`, `Ctrl-V`, `Ctrl-O` | insert bold, colour, underline, italic, reverse, reset |
| `Ctrl-A`, `Ctrl-E`, `Ctrl-K`, `Ctrl-U`, `Ctrl-W`, `Ctrl-Y`, `Alt-B`, `Alt-F` | Emacs-style editing |
| `Ctrl-L` | redraw the screen |
| `Ctrl-Z` | suspend to the shell |

On a Mac keyboard `PgUp` and `PgDn` are `Fn-↑` and `Fn-↓`. If a key does nothing, run
`swirc --show-keys` in the same terminal: it prints what the terminal sends for each key, scroll
or paste and how swirc reads it (`q` quits).

### Pasting

A paste of one line goes into the input line to edit or send. A paste of several lines goes to
the current channel or query, one message per line, but first swirc asks, as irssi does:

| Key | Action |
| --- | --- |
| `Ctrl-K` | send the lines |
| `Ctrl-C`, `Esc`, `Ctrl-G` | cancel; what you had typed stays in the input line |
| `Ctrl-P` | show the lines in the window (not logged), to read before deciding |
| `Ctrl-E` | put the lines in the input line joined into one, to edit |
| `PgUp`, `PgDn` | scroll, to read what `Ctrl-P` showed |

`Enter` and other keys do nothing while the question is up, so a line break that arrives late
from the paste itself cannot send it. The question counts messages: a line too long for one IRC
message counts once for each message it will be split into, and `paste_confirm_lines` sets how
many messages go without asking (1, the default, asks for every paste of several lines). Text
you had typed joins the paste where the cursor was.

swirc knows a paste when the terminal marks it (bracketed paste mode, which most terminals and
tmux support). In a terminal that doesn't, it goes by timing: keys that arrive within
`paste_detect_ms` of each other are read together, and two or more lines of text, or 200
characters, in one go is a paste, since nobody types that fast. Text that keeps arriving while
the question is up is added to the paste. `swirc --show-keys` shows how a paste reaches swirc in
your terminal.

## Commands

`/help` lists them all and `/help <command>` explains one. The main ones:

- `/connect <name>` connects to a configured server; `/connect irc.example.net 6697` connects
  to any server (`-notls` for plain text). While swirc waits to reconnect, `/connect` tries at
  once. `/disconnect`, `/reconnect`, `/servers`.
- `/server add|modify|remove|list` sets up servers (see Adding, changing and removing servers).
- `/join [-here]`, `/part`, `/cycle`, `/topic`, `/names`, `/invite`, `/kick`, `/ban`, `/unban`,
  `/kickban`, `/op`, `/deop`, `/voice`, `/devoice`, `/mode`.
- `/msg`, `/query`, `/me`, `/notice`, `/ctcp`, `/say`.
- `/nick`, `/away`, `/back`, `/whois`, `/whowas`, `/who`.
- `/list [-min N] [-max N] [-sort users|name] [-cached] [filter]` opens the channel list
  browser. Type to filter, `↑`/`↓` to choose, `Enter` to join.
- `/notify`, `/notify add <nick>`, `/notify del <nick>` show and change the global notify list.
- `/ignore <nick or mask>`, `/unignore`.
- `/window new|close|add|remove|name|list|goto|move|show|hide|only|nicklist|target`;
  `/window show 3` splits the screen to show window 3 below the current one.
- `/close` (`/wc`) closes the window, leaving the channel (a merged window keeps its channels); `/clear`; `/quote` sends a raw line;
  `/quit [message]`.
- `/lastlog [options] <text> [count]` shows the lines in the window that contain some text (see
  Searching scrollback).
- `/alias [name [command]]`, `/unalias <name>` list, define and remove aliases (below).
- `/set [setting [value]]` shows and changes settings, and `/save` writes the changes to the config
  file (see Changing settings while swirc runs).
- `/script [list|load|unload|reload] [name]` manages Lua scripts (see Scripts).
- `/reload` reads the config file again (see Reloading the config).
- `/relay` lists the relays and the front-ends attached to them; `/relay kick <id>` disconnects
  one (see Relay).

`/notify add`, `/ignore` and `/alias` are saved in `$XDG_STATE_HOME/swirc/state.json`
(`~/.local/state/swirc/state.json`).

swirc also keeps track of how far you have read in each channel and query. A window's lines count as
read once it is on screen, scrolled to the bottom, while the terminal has focus (a terminal that
sends no focus events always counts as focused). The activity list shows the windows with lines
you have not read yet.

When the day changes, a row such as `— Sun 21 Dec 2026 —` shows it, and so does one above the
oldest line if that is not from today. `timestamp_format = ""` hides these rows too.

After a reconnect swirc joins the channels you were on, with their keys, and any configured
channel it could not join before; it does not rejoin one you left or were kicked from. If you
were away, it sets your away message again.

### Aliases

An alias is a name for one or more commands, with the words typed after it filled in. It is
plain text substitution, as in irssi. For anything more, write a script (see Scripts).

```
/alias a1 /msg $0 blah blah blah      then /a1 bob sends "blah blah blah" to bob
/alias ns /msg NickServ $*            /ns identify hunter2
/alias afk /away $*;/nick $N|afk     several commands, separated by ;
```

| In the command | Becomes |
| --- | --- |
| `$0` … `$9` | one word of what was typed after the alias (`$0` is the first) |
| `$1-` | word 1 to the end, spacing kept |
| `$1-3`, `$-2` | words 1 to 3, words 0 to 2 |
| `$*` (or `$0-`) | everything typed after the alias |
| `$~` | the last word |
| `$N`, `$C`, `$T` | your nick, the current channel, the current channel or query |
| `$$`, `\;`, `\$`, `\\` | a literal `$`, `;`, `$` or `\` |

A missing word is empty. If the command uses none of the `$` arguments, what you typed is added
to the end of each command, so `/alias ns /msg NickServ` works too. A command without a
leading `/` gets one; use `/say` in an alias to send text.

`/alias` alone lists aliases and `/alias <text>` lists those starting with it. `/unalias <name>`
or `/alias -<name>` removes one. Names are not case sensitive. An alias can have the name of a
built-in command, such as `/alias join /join $0;/echo joined $0`: typing `/join` runs the alias, and
`/join` inside it is the built-in. An alias can use other aliases; one that comes back to itself
stops with an "Alias loop" message, and a single line can run at most 100 commands.

Aliases can also be written in the config file under `[aliases]` (`/reload` picks up edits).
Changes made with `/alias` and `/unalias` go to `state.json` and win over the config file. TOML
treats `\` in double quotes as an escape, so write an alias that needs `\;` in single quotes:
`say2 = '/say one\;two'`.

### Searching scrollback

`/lastlog <text>` finds the lines in the current window that contain the text, ignoring case, and
shows them at the bottom of the window between a `Lastlog:` line and `End of lastlog`, with the
matches marked. Lines are searched as they are shown without the timestamp, so a nick finds what
that person said as well as lines that mention them. The results are not logged.

```
/lastlog hunter2                    every line with "hunter2"
/lastlog error 20                   only the last 20 of them
/lastlog "route 66"                 quote text that ends in a number
/lastlog -word -case Swift          "Swift" as a whole word, matching case
/lastlog -regexp ^<.?alice>         lines alice said (the nick and any @ or + before it)
/lastlog -2 deploy                  two lines before and after each match, runs split by --
/lastlog -window 3 alice            search window 3 and show the results here
/lastlog -clear                     remove earlier results from this window
```

| Option | Effect |
| --- | --- |
| `-case` | match case |
| `-word` | match whole words only |
| `-regexp` | the text is a regular expression |
| `-before N`, `-after N`, `-N` | also show N lines before, after, or around each match (`-before` alone is 1) |
| `-window <n or name>` | search another window; the results still show in this one |
| `-count` | only say how many lines match |
| `-clear` | remove earlier `/lastlog` results from this window first |
| `-force` | show more than 1000 lines (otherwise give a count) |
| `--` | end of options, for text that starts with `-` |

When the text has more than one word and the last is a number, the number is the count. The search
covers what the window can scroll back to (`scrollback_lines`), not the log files.

## Scripts

swirc runs scripts written in Lua, which is built in. They live in `~/.config/swirc/scripts/`:

```lua
-- greet.lua
swirc.command("greet", { usage = "<nick>", help = "Say hello" }, function(c)
  if not (c.channel and c.args[1]) then return c:usage() end
  c.channel:say("Hello, " .. c.args[1] .. "!")
end)
```

`/script load greet` loads it, and `/greet bob` says hello. `/set scripts.load greet` and `/save` load it every time.
`/script` lists scripts, and `/script unload` and `/script reload` take one out or load it again after you edit it.

Scripts can also hear about joins, messages and everything else, change text before it is shown or sent, set
timers, and have settings and saved data. [docs/scripting.md](docs/scripting.md) describes all of it. The API is
experimental and may still change.

A script can do anything you can, including reading your files and running programs, so load only ones you
have read or trust. swirc comes with none and doesn't download any.

## Logs

Logs go to `<logging.directory>/<server>/<channel or nick>/<YYYY-MM-DD>.log`. Server messages
go to `<server>/@server/` and the status window to `@status/`. Folders are created readable
only by you. A line goes in the file of the day it arrived. One from another day, such as a
bouncer's backlog or a message sent just before midnight that arrives after it, is written
with its date: `2026-12-20 23:59:58 <alice> night`.

Control characters in messages are written as visible symbols (an escape is written as `␛`),
so reading a log with `cat`, `tail` or `grep` can't run escape sequences someone sent you.
mIRC formatting codes are kept when `strip_formatting = false`.

When a channel, query, server or the status window opens, swirc reads its last
`backfill_lines` logged lines (100 by default) back into it, dimmed, so after a restart you
see where things were. They count as read. A line read back keeps its time to the second, its
nick and its text, but joins, parts, mode changes and other events all come back as plain info
lines, and highlights are worked out again against your current nick and highlight words.
`backfill_lines = 0` turns this off, and nothing is read back for a server with `log = false`.

## Floods

A burst of private messages from many new nicks can't bury you in windows: after
`new_queries_per_minute` new conversations on a server in a minute, messages from more new
nicks appear in that server's window instead, with a notice, until a minute passes without
any. People you already have a query with, and nicks on your notify list, are not held.
`/query <nick>` opens a conversation by hand. Desktop notifications stop after
`desktop_per_minute` in a minute; window activity still shows everything. swirc keeps at most 32
log files open and reopens one when it needs it again.

## Relay

A relay lets other front-ends, such as a web app, attach to the swirc you are running and share
its servers, buffers, scrollback and read positions. The terminal stays as it is. Each
`[[relay]]` table in the config is its own relay with its own listeners and tokens:

```toml
[[relay]]
name = "local"
socket = "~/.local/state/swirc/local.sock"
max_clients = 8      # front-ends logged in at once
sync_lines = 100     # lines per buffer a front-end gets when it attaches

[[relay.tokens]]
name = "web"
token_command = "security find-generic-password -s swirc-relay-web -w"

[[relay]]
name = "lan"
listen = ["192.168.1.10:9440"]
tls_certificate = "~/.config/swirc/relay.crt"
tls_key = "~/.config/swirc/relay.key"

[[relay.tokens]]
name = "ipad"
token_env = "SWIRC_RELAY_IPAD"
scope = "read"
```

- **Listeners.** `socket` is a Unix socket readable only by you. `listen` takes TCP addresses
  (`127.0.0.1:9440`, `[::1]:9440`). An address that is not loopback needs `tls_certificate`
  and `tls_key` (PEM files); a loopback one may stay plain, which is what a local proxy such
  as cloudflared needs.
- **Tokens.** A token can be `token = "..."`, `token_env` or `token_command`, at least 16
  characters from any of them. A relay with no `[[relay.tokens]]` gets a random token, saved
  readable only by you in `relay-<name>.token` next to `state.json`. A token works only on its
  relay.
- **Scopes.** `full` (the default) can do everything you can at the terminal. `read` sees
  everything and can mark buffers read, but cannot send. `notify` sees buffers, read
  positions and notifications but no lines, for a push-notification service.
- **Browsers.** A connection that sends an `Origin` header must come from a page listed in
  `allowed_origins` (empty by default). Programs that are not browsers send none.
- **Logins.** Logins and failures show in the status window. If `/reload` can't read a token, a
  running relay says so and keeps using the old one. A relay keeps at most twice
  `max_clients` plus 4 connections open (at least 12), counting ones that have not logged in
  yet, and closes any more at once.

Front-ends speak WebSocket: `GET /relay` with the subprotocol `swirc.v1`, then JSON messages,
logging in with a token first. [docs/relay-protocol.md](docs/relay-protocol.md) describes the
protocol for front-end authors, with an example of every message. The status bar shows
`[Relay: N]` while N front-ends are attached. Front-ends page back through history past what
swirc holds in memory: once a buffer's `scrollback_lines` run out, the pages go on into its log
files. Front-ends get nick lists, open queries and close channels and queries without moving
the terminal's focus, browse a server's `/LIST` with their own filter and order, and
ask for tab completion as the terminal would complete. Windows are shared: a front-end can
merge, name, make and close them with `/window` and `/join -here`, and the terminal's windows
change too, though its focus stays where it is. A front-end also says whether it is
visible and which buffer it shows: swirc then skips every notification for a buffer you are
reading there. Otherwise a highlight, private message or `/notify` alert also goes to
front-ends as a notification, limited by `desktop_per_minute`, even when the terminal shows
that buffer, with how long the terminal and each front-end have been idle. A push service can
then alert your phone only when you are away, even under tmux or screen, which often pass on no
focus events, so the terminal counts as focused all the time.

`/reload` applies relay changes: relays start and stop, a relay whose listeners
changed restarts, and front-ends whose token was removed or changed are disconnected. Every
`/reload` also runs token commands and reads token files again, so a rotated secret takes
effect at once, and tries again to start relays that failed to. If a token of a
running relay can't be read, the relay says so and keeps using that token's old value. Other
token changes, such as one you removed, still apply.

## Layout of the code

| Module | What it does |
| --- | --- |
| `TOML` | TOML 1.0 parser for the config file |
| `IRCProtocol` | messages, tags, ISUPPORT, case mapping, formatting codes, CTCP, and the registration state machine (CAP, SASL, nick fallback) |
| `IRCNetwork` | SwiftNIO connections with TLS, reconnect, keepalive and flood control |
| `TerminalUI` | raw mode, the cell grid and diff renderer, Unicode widths, key decoding, the line editor |
| `RelayProtocol` | the shared state and events that front-ends see through a relay |
| `RelayServer` | the relay: WebSocket listeners on Unix sockets and TCP (with TLS), token login and scopes, JSON messages to and from front-ends |
| `SwircCore` | config, servers, buffers, windows, commands, drawing, notify, logging and the relay's core |
| `swirc` | the command-line entry point |
| `IRCTestServer` | a small IRC server used by the tests |

The architecture document is at https://claude.ai/artifact/AS4quBUknujwEiSFzJohEp.

[docs/PRODUCT.md](docs/PRODUCT.md) says what swirc is for, [docs/DESIGN.md](docs/DESIGN.md) how it should
behave and be built, and [docs/SECURITY.md](docs/SECURITY.md) what it defends against, and how to
report a vulnerability.

## License

Copyright (C) 2026 Derek Lewis

swirc is free software: you can redistribute it and/or modify it under the terms of the GNU
General Public License as published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version. It is distributed in the hope that it will be
useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full text.
