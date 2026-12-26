---
name: verify
description: Check a change to swirc by running the real client in a terminal against local test IRC servers. Use after changing anything under Sources, before saying the change works or opening a pull request.
---

# Verify a change by using swirc

Run the real `swirc` in a real terminal (tmux), connected to real IRC servers on this machine, and use the
part you changed as a person would. Unit tests don't replace this, and this doesn't replace them.

Written for a cloud session: a fresh clone on Ubuntu 24.04, no screen, no Swift installed. Everything lives in
`/tmp/swirc-verify`, and the servers, people and passwords are made up. Never use a real config, a real IRC
network or a real password.

## For every change

1. **Say what to look at.** From `git diff origin/main`, name what a user would see differently and where: a key,
   a command, a window, a config setting, a relay message.
2. **Go through the part that changed**, with the steps below. If the change fixes a bug, make the bug happen on
   `main` first when that is practical.
3. **Try something that should fail**: bad input, a refused login, a dropped connection. swirc should say what
   went wrong and carry on. The table under "Things that should fail" has one for each area.
4. **Look at the result.** Read the screen, and check the other side too: what `people.log`, the log files or
   the relay received.
5. **Show it.** Put the commands and the output in your answer, and a screenshot if anything on screen changed.
   Say plainly what you did not check.

If the change can't be seen by running swirc (comments, docs, CI), say so and stop there.

## Install

From the root of the clone:

```sh
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends inspircd atheme-services tmux openssl
.claude/skills/verify/verify.sh build
```

This starts Docker if it isn't running, and builds with the Swift image `ci.yml` names, because swift.org is
blocked in cloud sessions. The first build takes about 2 minutes, plus the image download; give the command a
10-minute timeout. Later builds only compile what changed. The binary is `/tmp/swirc-verify/build/debug/swirc`
and runs outside Docker.

## Start it, with test data

```sh
.claude/skills/verify/verify.sh up
.claude/skills/verify/verify.sh start
.claude/skills/verify/verify.sh wait 'Act: 2,3'
.claude/skills/verify/verify.sh screen
```

`up` starts from nothing each time: it clears the old config, state and logs, starts the servers, and connects the
people. `start` restarts only swirc, so state and logs from the last run are kept. Anything after `start` goes to
swirc, such as `start --no-connect`.

| Server | Address | Who and what is there |
| --- | --- | --- |
| `testnet` | 127.0.0.1:16697 (TLS), 16667 | SASL account `tester` / `test-password`, NickServ, alice (op) and bob in `#swift` and `#ops`, 30 channels `#room01`... for `/list` |
| `othernet` | 127.0.0.1:26667 | dave (op) in `#debian` |

swirc opens with window 1 `status`, window 2 `merged` (`#ops` and `#debian` together) and window 3 `#swift`.
The config is `/tmp/swirc-verify/config/swirc/config.toml`. Edit it for your change, then `start` again or type
`/reload`.

A first conversation:

```sh
.claude/skills/verify/verify.sh keys M-3
.claude/skills/verify/verify.sh say alice 'PRIVMSG #swift :hi tester, did the deploy finish?'
.claude/skills/verify/verify.sh wait 'did the deploy'
.claude/skills/verify/verify.sh type 'yes, all green'
.claude/skills/verify/verify.sh wait 'all green'
grep 'all green' /tmp/swirc-verify/people.log     # alice and bob got it
.claude/skills/verify/verify.sh shot /tmp/swirc-verify/screen.png
```

Open the PNG and look at it before you show it.

## The commands

```
build                    build swirc
test [args]              the project's own tests, e.g. test --filter ReloadTests
up                       fresh servers, people, config, state and logs
start [swirc args]       (re)start swirc in tmux; SWIRC_VERIFY_SIZE=80x24 sets the terminal size
type '<text>'            type a line and press Enter
keys <key>...            press keys, in tmux's names: M-3 (Alt-3), C-x, PPage, Tab, Escape
paste '<text>'           a bracketed paste; $'one\ntwo' for several lines
say <person> '<line>'    a person sends a raw IRC line; <person> CONNECT brings someone new online
cut|restore <server>     stop testnet or othernet; restore brings its people back too
relay <token> [json]...  log in to the relay and send requests
screen                   the screen as text
wait '<regex>' [secs]    wait for text on the screen; prints the screen and fails if it doesn't come
shot <file.png>          the screen as a picture, with colours
down                     stop everything
```

## What to use for each part

| Changed | Go through it with |
| --- | --- |
| `TOML`, `Config` | `/tmp/swirc-verify/build/debug/swirc --check-config --config <file>`, then `start` and `/reload` |
| `IRCProtocol`, `IRCNetwork` | `up` and `start` do TLS, SASL and capabilities; `cut othernet`, then `restore othernet`, for reconnecting |
| `TerminalUI`, drawing | `keys`, `paste`, `shot` at 110x32 and at 80x24; `say bob "PRIVMSG #swift :$(printf '\00304red\003 \002bold\002 日本語 👍')"` |
| Commands, windows | `type`, in a channel, in the merged window (`keys M-2`, `C-x` changes target) and in `status` |
| Channel list | `type /list`, `wait 'of 32'`, `keys r o o m 0 7`, `wait '1 of 32'`, `keys Enter`, `wait 'joined #room07'`; `keys M-s` changes the sort |
| Notify, highlights | `say carol CONNECT` (carol is on the notify list); a message with `tester` or `deploy` in it |
| Logs, scrollback | files under `/tmp/swirc-verify/logs`; `/quit` and `start` reads them back |
| Aliases, ignores | `type '/alias hi /say hello $0'`; saved in `/tmp/swirc-verify/state/swirc/state.json` |
| `RelayServer`, `RelayProtocol` | `relay verify-relay-token-0001 '{"type":"sync","lines":5}'`; requests are in `docs/relay-protocol.md` |

## Things that should fail

| Area | Do this | swirc should |
| --- | --- | --- |
| Config | `printf 'nonsense = 1\n' > /tmp/swirc-verify/bad.toml`, then `--check-config --config` on it | name the setting and exit with 78 |
| Reload | add `nonsense = 1` as the first line of the config and type `/reload` | show the error and keep its settings |
| TLS | `sed -i 's/tls_verify = false/tls_verify = true/' /tmp/swirc-verify/config/swirc/config.toml`, then `start` | refuse the self-signed certificate, and still join othernet |
| SASL | the same with `s/test-password/wrong/` | say the login failed and not connect to testnet |
| Commands | `type '/bogus'`, `type '/msg nobody hi'` | say the command is unknown; show "No such nick" |
| Channels | `say alice 'MODE #room99 +k key'` after `say alice 'JOIN #room99'`, then `type '/join #room99'` | say the channel needs a key |
| Paste | `paste $'one\ntwo'`, then `keys C-c` | ask first, then send nothing (check `people.log`) |
| Network | `cut othernet` | count down to a reconnect, with testnet still working |
| Relay | `relay wrong-token-000000000` | close with 4001 |

If the message has scrolled off the screen, it is in `/tmp/swirc-verify/logs/testnet/@server/`. Run `up` afterwards
to get the good config back.

## Before you finish

```sh
.claude/skills/verify/verify.sh type /quit
.claude/skills/verify/verify.sh wait 'swirc exited with 0'
.claude/skills/verify/verify.sh down
.claude/skills/verify/verify.sh test
```

`swirc exited with` anything else is a crash or an error: show it. `test` has its own build folder, so the first one
takes another 2 minutes; the tests themselves take under half a minute.

## Good to know

- **swirc paces what it sends**: 5 lines at once, then one every 2.2 seconds, joins included. Your own line shows
  on screen before it is sent. So use `wait`, not `sleep`, and check `people.log` for what really went out.
- `wait` also matches text that was already on the screen. Wait for something new.
- A `/join` moves you to the new window when the server answers, not when you type it. Wait for "You have joined".
- All windows share one input line. Text left in it, such as a filter typed in the channel list, comes along when
  you change windows, and the next `type` is added to it. Clear it with `keys C-u`.
- `Enter` in the channel list does nothing until the list has loaded.
- Use `othernet` to test reconnecting. After `restore testnet` the login service links a second later than the server,
  and swirc stays offline if it reconnects in between (it gives up when it can't log in): type `/connect testnet`.
- After `start`, logs from the last run are read back in, dimmed. Use `up` for a clean slate.
- Can't start? `/tmp/dockerd.log` for Docker, `/tmp/swirc-verify/irc/run/*.log` for the servers,
  `/tmp/swirc-verify/people.log` for the people.
- On a Mac, `swift build` and `swift test` work directly; the servers here are Ubuntu packages.
