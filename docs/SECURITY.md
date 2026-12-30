# Security

This is swirc's threat model: what we protect, from whom, and how far we go. It is for anyone who
writes or reviews swirc's code, people and coding agents alike. [PRODUCT.md](PRODUCT.md) says
what swirc is for and [DESIGN.md](DESIGN.md) how it should behave.

**The short version.** swirc is a personal chat client that runs as you, on your own machine, and
talks to servers you chose. Treat everything that arrives from IRC as hostile. Treat the person at
the keyboard, their config file and their account as trusted. Prefer protection nobody notices,
warn rather than refuse, and don't add a guard unless you can name who it stops.

The code is not the standard. "swirc already does it" is no reason to do more of the same.

## What is worth protecting

1. **Your machine and terminal.** Text from IRC must never run a command, control the terminal or
   write a file outside the log folder.
2. **Your credentials.** Server and SASL passwords, client certificate keys and relay tokens.
3. **Your voice.** Nobody else should be able to send as you, and you shouldn't send by accident.
4. **Your private messages and logs.** Not from the servers, which see everything you send, but
   from other people on the network or the same machine.
5. **A client that stays up.** One stranger shouldn't be able to crash swirc or bury you.

## Who we defend against

| Who | What they can do | What we expect of swirc |
| --- | --- | --- |
| **Anyone on IRC.** The likely one: it takes a nick and no skill | Send any bytes in messages, nicks, topics, reasons and CTCP; flood; use many nicks | No escape sequences, no crash, no way out of the log folder, floods bounded |
| **A hostile or broken server** | All of that, plus malformed protocol, false numbers and very long lines | No crash, bounded memory for each line, no commands run. It can lie about the chat, and that is accepted |
| **Someone on the network path** | Read or change traffic | Verified TLS by default |
| **Someone who can reach a relay**, on the LAN or through a tunnel | Connect and guess | Nothing without a token |
| **A web page you visit** | Open connections to `localhost` from your browser | Nothing without a token, and its origin is checked |
| **Another user on the same machine** | Read files and sockets that permissions allow | Private modes on logs, tokens and sockets |
| **A hijacked dependency or action** | Run code in the build | Few dependencies, pinned, with a delay before updates |

## What we don't defend against

These are out of scope. Code that only helps here is cost without benefit.

- **Anyone who already runs code as you, or is root.** They can read swirc's memory, config and
  keychain items, and replace the binary.
- **You.** The config file, `/quote`, aliases, `perform` and `*_command` settings do what they
  say, `/bin/sh` included. They are features, not injection holes.
- **A script you loaded.** Scripts are files you put in your config folder, and run as you, without a
  sandbox. The time limit on them is for accidents.
- **Someone you gave a `full` relay token.** It means "everything I can do at the terminal".
- **A proxy, tunnel or VPN you set up.** If you put one in front of a relay, you decide what it lets in.
- **The IRC network itself.** Operators can read, drop and forge messages. swirc has no
  end-to-end encryption.
- **Being recognised.** Timing, capabilities and quirks can identify any client. We avoid needless
  tells but don't hide.
- **A flood from a server you chose.** Limits keep swirc usable, not perfect. The remedy is `/disconnect`.
- **Bugs in your terminal, OS or keychain**, beyond not passing escape sequences through.
- **Two swirc processes sharing the same files.**

## How to decide

1. **Name the attacker.** Finish this sentence before adding a guard: "Without this, *someone from
   the table above* can *do something that matters*, in a setup people really use." If you can't, leave it out.
2. **Best is protection nobody sees.** Cleaning text, private file modes and verified TLS cost the
   user nothing, so do them without asking. A prompt, a refusal or a required setting costs
   something every day, so it needs a likely attacker and real harm.
3. **Safe by default, with a way out.** The user may know their network better than we do. If they
   turn a protection off in the config, say once what that means and carry on.
4. **Warn, don't refuse.** Refuse only when the thing can't work, or when nobody could want the result.
5. **A guard must not do the attacker's job.** A lockout that strangers can trigger, or a limit
   that drops real messages, may be worse than what it prevents.
6. **One layer is usually enough.** Add a second only where the first is known to fail.
7. **Limits are for accidents and floods.** Set them well above normal use, and make the ones
   people run into configurable, with 0 for "no limit".
8. **Say what happened.** Anything held back, refused or dropped on purpose shows up once, in
   plain words, with how to change it.

## What must stay true

These earn their place. Don't weaken them without saying so in the pull request.

- **IRC text can't control a terminal.** On screen, `Grid` shows control characters as reversed
  letters. In logs, `LogWriter.terminalSafe` writes them as symbols, so `cat` and `tail` are safe.
  `notificationText` cleans what goes into notification sequences. New output paths need the same.
- **IRC text can't become a command.** Aliases expand only what you typed. Incoming text is never run.
  Scripts get it as values, and act through functions that take values.
- **Lua's errors never jump over Swift code.** Everything in Lua that can fail runs inside a protected
  call in `swirc_lua.c`. Lua is C, so this and its source are outside the compiler's memory checks.
- **One message in is one line out.** CR, LF and NUL are stripped from outgoing messages
  (`IRCMessage.serialized`).
- **Names from IRC can't pick a path.** `LogWriter.component` makes each one a single safe folder name.
- **Input from a server never traps.** No force unwraps, unchecked conversions or bare indexing on
  data from the network. `HostileInputTests` feeds random and broken input through the client.
- **Memory safety is checked by the compiler.** Every `unsafe` is marked and has a reason.
- **TLS is on and certificates are verified by default**, for configured servers and `/connect`.
  `tls = false`, `tls_verify = false` and `-notls` are there for those who mean it, and so is a
  plain port 6667 typed by hand.
- **`sasl_required` defaults to true.** SASL itself is optional, and this only applies to a server
  where you set it up. There, going on without logging in can show your host to a channel.
- **Secrets can stay out of the config.** Every password can come from the environment or a
  command. swirc warns when others can read a file with a plain password, and still starts.
- **Logs, tokens and relay sockets are readable only by you.**
- **Every relay needs a token**, on Unix sockets too, because a tunnel makes remote people look
  local. A token swirc makes is 256 random bits. Tokens are never put in URLs or logged.
- **Floods are bounded.** New query windows, desktop notifications, CTCP replies and open log
  files have limits, and a held message is still shown.
- **Pasting several lines never runs commands.** They go out as text.

## Already decided

Please don't raise these again without something new.

- CTCP VERSION isn't answered unless `[ctcp] version = true`. PING and TIME are answered.
- The default quit message is "swirc".
- swirc doesn't comment on SASL or a server password sent without TLS. Turning TLS off is
  a line the user wrote.
- Logs are plain text, not encrypted. Disk encryption is the OS's job.
- Read markers aren't saved.
- Relay tokens are long-lived shared secrets: no accounts, expiry or sessions.
- Dependency updates wait seven days (security fixes don't), and actions are pinned by commit.

## Reviewing a change

Rate a finding by who can do it and what they get, not by its category.

| Level | Means | Examples |
| --- | --- | --- |
| **Fix now** | Someone on IRC or the network can run code, control the terminal, take credentials or send as you, with default settings | An escape sequence reaches the terminal; TLS isn't verified |
| **Fix before merging** | A stranger can crash swirc or make it unusable, or a secret or private message ends up where others can read it | A bad numeric traps; a token file others can read |
| **Mention** | It needs an unusual setup, or the harm is small | A limit that is easy to dodge; a rare log gap |
| **Leave out** | It needs an attacker or a setup listed as out of scope, or repeats a decision above | "The config can run shell commands"; "a full token can `/quit`" |

A finding says who the attacker is, the steps, what they gain, and what the fix costs the user. If you
only suspect something, try it: a short test against the parser or the in-process server settles
most questions. "Could be hardened" with no attacker is not a finding, and a report with none is a good result.

Removing a guard that fails these rules is as welcome as adding one that passes them.

## Reporting a vulnerability

If the repository's Security tab offers "Report a vulnerability", please use it. If it doesn't, open an issue
that says you have found one, without the details, and we will arrange somewhere private. Fixes go
into the latest release only.
