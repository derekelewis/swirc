# swirc

A terminal IRC client written in Swift, for macOS and Linux. It draws its own full-screen
interface with ANSI escape sequences (no curses) and talks to servers with SwiftNIO.

- Several servers at once, each with its own nick, user name and real name, falling back to
  global defaults.
- TLS (with optional client certificates) and SASL PLAIN or EXTERNAL, plus IRCv3 capabilities
  such as `server-time`, `multi-prefix`, `away-notify`, `account-notify`, `extended-join`,
  `chghost` and `MONITOR`.
- A window per channel and per private conversation, and a status window for everything the
  servers say.
- BitchX-style merged windows: one window can show any mix of channels and queries from any
  server, chosen with patterns. `Ctrl-X` picks which of them your typing goes to.
- A nick list beside each channel.
- A channel list browser (`/list`) that sorts by users or name and filters as you type.
- A global notify list: you are told when a watched nick comes online on any server.
- Highlights on your nick and chosen words, copied to the status window, with desktop
  notifications through the terminal (OSC 777, OSC 9 or the bell).
- Plain-text logs, one file per channel or query per day.
- Automatic reconnect with backoff, lag checks, and flood control.

DCC, scripting and inline media are intentionally left out.

## Building

swirc needs Swift 6.0 or later.

```sh
swift build -c release
cp .build/release/swirc ~/.local/bin/        # or anywhere on your PATH
```

On Linux, `swift build -c release --static-swift-stdlib` makes a binary that runs without
the Swift runtime installed.

Run the tests with `swift test`. They include a small in-process IRC server, so they need no
network.

## Configuration

swirc reads `$XDG_CONFIG_HOME/swirc/config.toml`, which is usually `~/.config/swirc/config.toml`.
Without a config file it starts with defaults and you can `/connect` by hand.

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
paste_confirm_lines = 1     # pastes with more lines than this ask before sending

[notify]
nicks = ["alice", "bob"]    # alert when they come online on any server
highlight_words = ["swirc"]
desktop = "osc777"          # osc777, osc9, bell or none
highlights_to_status = true

[logging]
enabled = true
directory = "~/.local/share/swirc/logs"
strip_formatting = true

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
`alt_nicks`, `sasl_required` (default true: give up rather than connect without logging in).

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

Pasting several lines asks first: `Enter` sends them, `Esc` cancels, `E` keeps only the
first line in the input for editing.

## Commands

`/help` lists them all and `/help <command>` explains one. The main ones:

- `/connect <name>` connects to a configured server; `/connect irc.example.net 6697` connects
  to any server (`-notls` for plain text). `/disconnect`, `/reconnect`, `/servers`.
- `/join`, `/part`, `/cycle`, `/topic`, `/names`, `/invite`, `/kick`, `/ban`, `/unban`,
  `/kickban`, `/op`, `/deop`, `/voice`, `/devoice`, `/mode`.
- `/msg`, `/query`, `/me`, `/notice`, `/ctcp`, `/say`.
- `/nick`, `/away`, `/back`, `/whois`, `/whowas`, `/who`.
- `/list [-min N] [-max N] [-sort users|name] [-cached] [filter]` opens the channel list
  browser. Type to filter, `↑`/`↓` to choose, `Enter` to join.
- `/notify`, `/notify add <nick>`, `/notify del <nick>` show and change the global notify list.
- `/ignore <nick or mask>`, `/unignore`.
- `/window new|close|add|remove|name|list|goto|move|show|hide|only|nicklist|target`;
  `/window show 3` splits the screen to show window 3 below the current one.
- `/close` (`/wc`) closes the window, leaving the channel; `/clear`; `/quote` sends a raw line;
  `/quit [message]`.

`/notify add` and `/ignore` are saved in `$XDG_STATE_HOME/swirc/state.json`
(`~/.local/state/swirc/state.json`).

## Logs

Logs go to `<logging.directory>/<server>/<channel or nick>/<YYYY-MM-DD>.log`. Server messages
go to `<server>/@server/` and the status window to `@status/`. Folders are created readable
only by you.

## Layout of the code

| Module | What it does |
| --- | --- |
| `TOML` | TOML 1.0 parser for the config file |
| `IRCProtocol` | messages, tags, ISUPPORT, case mapping, formatting codes, CTCP, and the registration state machine (CAP, SASL, nick fallback) |
| `IRCNetwork` | SwiftNIO connections with TLS, reconnect, keepalive and flood control |
| `TerminalUI` | raw mode, the cell grid and diff renderer, Unicode widths, key decoding, the line editor |
| `SwircCore` | config, servers, buffers, windows, commands, drawing, notify and logging |
| `swirc` | the command-line entry point |
| `IRCTestServer` | a small IRC server used by the tests |

The architecture document is at https://claude.ai/artifact/AS4quBUknujwEiSFzJohEp.
