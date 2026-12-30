# Scripting

swirc runs scripts written in [Lua](https://www.lua.org/manual/5.5/) 5.5, which is built in. A script can
react to what happens on IRC, change what you see and send, add commands and settings, and keep data of its own.

**This API is experimental.** It may still change between releases, until enough scripts have shown what it lacks.

Scripts can do anything you can: read your files, run programs, send as you. There is no sandbox, so
load only scripts you have read or trust. swirc comes with none and has no way to download any.

## A first script

Save this as `~/.config/swirc/scripts/rejoin.lua`:

```lua
-- rejoin.lua: joins a channel again after a kick.
local delay = swirc.setting("delay", 5, "Seconds to wait before joining again")

swirc.on("kick", function(e)
  if not e.user.me then return end
  e.channel:print("Joining again in " .. delay() .. " seconds")
  swirc.after(delay(), function() e.server:join(e.channel.name, e.channel.key) end)
end)
```

Then, in swirc:

```
/script load rejoin                  load it now
/set scripts.rejoin.delay 10         change its setting
/set scripts.load rejoin             load it whenever swirc starts
/save                                keep both settings
```

`/script` lists scripts, `/script reload rejoin` loads one again after you change it, and `/script unload rejoin`
takes it out with everything it added. In `config.toml` the settings above look like this:

```toml
[scripts]
load = ["rejoin"]

[scripts.rejoin]
delay = 10
```

Scripts live in the `scripts` folder next to `config.toml`. A name is made of letters, digits, `-` and `_`.
`require` finds other Lua files in the same folder. Compiled Lua modules can't be loaded.

## Handlers

Each of these returns a handle, and `handle:remove()` takes it back.

| Function | What it does |
| --- | --- |
| `swirc.on(event, fn)` | Calls `fn(e)` after something happened |
| `swirc.filter(what, fn)` | Calls `fn(e)` before text is shown or sent, to change or drop it |
| `swirc.command(name, options, fn)` | Adds `/name`. `options` may have `usage` and `help`, and may be left out |
| `swirc.after(seconds, fn)` | Calls `fn()` once, later |
| `swirc.every(seconds, fn)` | Calls `fn()` again and again, at most ten times a second |

### Events

A handler gets one table. It always has `e.server` and `e.time` (seconds since 1970, like `os.time()`), and:

| Event | When | Fields |
| --- | --- | --- |
| `connect` | You are logged in to a server | |
| `disconnect` | The connection ended | `text`: why |
| `join` | Someone joined, you included | `channel`, `user` |
| `part` | Someone left a channel | `channel`, `user`, `text`: the reason, if any |
| `quit` | Someone left the server | `user`, `channels`: where you saw them, `text` |
| `kick` | Someone was kicked | `channel`, `user`: who was kicked, `by`: who did it, `text` |
| `nick` | A nick changed | `user`: with the new nick, `old`: the old one |
| `mode` | A channel's modes changed | `channel`, `user`: who did it, `text`: such as `+o alice` |
| `topic` | A topic changed | `channel`, `user`, `text` |
| `message` | Someone else wrote | `user`, `text`, `channel` (nil when private), `action`: true for `/me` |
| `notice` | Someone else, or a server, sent a notice | the same |
| `invite` | Someone invited you | `channel`, `user` |
| `away` | Someone went away or came back | `user`, `text`: the away message, or nil |
| `host` | Someone's user name or host changed | `user` |
| `raw` | Any line from the server, after swirc handled it | `command`, `params`, `user` |

`e.user.me` is true when it is you. Messages from people you `/ignore` are left out, except from `raw`. `away` and `host`
only happen on servers that tell clients about them.

### Filters

`swirc.filter("message", fn)` and `swirc.filter("notice", fn)` see what others write before it is shown, logged or
sent to front-ends. `swirc.filter("send", fn)` sees what you send to a channel or person before it goes out. The
table is the one the `message` event has, with `e.user` as who it goes to in a private conversation. Change
`e.text`, or return `false` to drop the message.

```lua
-- tidy.lua: hides a bot's status lines, takes colors out, and expands a shorthand you type.
swirc.filter("message", function(e)
  if e.user.nick == "buildbot" and e.text:find("^Build %d+ started") then return false end
  e.text = swirc.strip(e.text)
end)

swirc.filter("send", function(e)
  e.text = e.text:gsub("%f[%w]shrug%f[%W]", "¯\\_(ツ)_/¯")
end)
```

Filters run in the order the scripts were loaded, each on the text the one before left. What scripts send
themselves is not filtered.

### Commands

The function gets one table: `c.args` (a list of words), `c.text` (everything after the name), `c.server`, and
`c.channel` or `c.user` for where it was typed. `c:print(...)` shows text there and `c:usage()` shows how to use
the command. Commands work with `/help`, completion, aliases and relay front-ends. They can't have the name of one of
swirc's own.

```lua
-- seen.lua: remembers when people last spoke.
local seen = swirc.store("seen")

local function key(server, nick) return server.name .. "/" .. nick:lower() end

swirc.on("message", function(e) seen[key(e.server, e.user.nick)] = e.time end)

swirc.command("seen", { usage = "<nick>", help = "When a nick last spoke" }, function(c)
  local nick = c.args[1]
  if not nick or not c.server then return c:usage() end
  local at = seen[key(c.server, nick)]
  c:print(at and nick .. " last spoke " .. os.date("%Y-%m-%d %H:%M", at) or "No record of " .. nick)
end)
```

## Objects

### Servers

| | |
| --- | --- |
| `name` | Its name in swirc |
| `connected` | Whether you are logged in |
| `nick`, `me` | Your nick, and you as a user |
| `account` | The account you are logged in to, if any |
| `network` | What the network calls itself |
| `server:channels()`, `server:channel(name)` | The channels you are in, or one of them, or nil |
| `server:users([mask])`, `server:user(nick)` | Everyone in those channels, once each, or one of them, or nil |
| `server:join(name[, key])` | Joins a channel |
| `server:whois(nick, fn)` | Asks about someone, then calls `fn(w)`; see below |
| `server:send(command, ...)` | Sends any IRC command, such as `server:send("MODE", nick, "+i")`. Only the last part may have spaces |
| `server:run(line)` | Runs a command, such as `"/away lunch"`, as if you typed it in the server's window |
| `server:print(...)` | Shows text in the server's window |

`swirc.servers()` lists the servers, and `swirc.server(name)` gives one, or nil.

`w` is nil when nobody has that nick, or no answer came within a minute. Otherwise it has `nick`, `user`, `host`,
`realname` and `server`, and what the server chose to tell: `account`, `channels` (a list of names, some with `@` or `+`
in front), `idle` (seconds), `signon` (a time), `away` (the message), `oper`, `secure`, and `node` (the server they are on).

### Channels

| | |
| --- | --- |
| `name`, `server` | |
| `joined` | Whether you are in it |
| `topic`, `modes` | nil or empty when there is none |
| `key` | The key you joined with, also after you left |
| `me` | You as a user there: `channel.me.op` |
| `channel:users([mask])`, `channel:user(nick)` | Who is in it, or one of them, or nil |
| `channel:say(text)`, `:action(text)`, `:notice(text)` | Sends to it, one message for each line |
| `channel:print(...)` | Shows text in its window that nobody else sees |
| `channel:op(user, ...)`, `:deop`, `:voice`, `:devoice` | One or more users or nicks |
| `channel:kick(user[, reason])`, `channel:part([reason])` | |
| `channel:run(line)` | Runs a command as if you typed it there, such as `"/ban *!*@example.org"` |

Server and channel objects always show how things are now.

### Users

| | |
| --- | --- |
| `nick`, `user`, `host`, `account` | The last three are nil when swirc doesn't know them |
| `server` | |
| `me` | Whether it is you |
| `away` | |
| `op`, `voice`, `prefix` | Their rank, for a user that came from a channel or an event in one |
| `user:matches(mask)` | A nick, or `nick!user@host`, with `*` and `?` as wildcards |
| `user:channels()` | The channels you share |
| `user:say(text)`, `user:notice(text)` | |
| `user:print(...)` | Shows text in your conversation with them, or in the server's window |

A user object is how someone was when you got it. Two are equal when they are the same nick on the same server.

```lua
-- autoop.lua: makes your friends operators.
local friends = swirc.setting("friends", {}, "Masks of who to op, such as *!*@example.org")

swirc.on("join", function(e)
  if not e.channel.me.op then return end
  for _, mask in ipairs(friends()) do
    if e.user:matches(mask) then return e.channel:op(e.user) end
  end
end)
```

Not every server gives hosts in its list of names. When a script is loaded and hosts are missing, swirc asks for
them with `WHO`, once for each channel you join, without showing it. It leaves out channels with more than 1000 people.

Doing something with a channel you left or a server that isn't connected is an error, which stops the handler.

## Settings and data

| | |
| --- | --- |
| `swirc.setting(name, default[, help])` | Adds a setting and returns a function that gives its value |
| `swirc.store(name)` | A table that is still there next time |
| `swirc.path(name)` | The path of a file of the script's own, for `io.open` and `io.lines` |
| `swirc.logs(fn[, done])` | Calls `fn(line)` for every line in your logs, oldest first, then `done()` |

**Settings** are text, whole numbers, true or false, or lists of text, like their default. They work with `/set`,
`/save` and `/reload`, so call the function each time you need the value.

**Stores** hold text, numbers, booleans and tables of those. A table in one is either a list or has text for keys. swirc saves a
changed store a few seconds later, when the script is unloaded and when swirc quits. The whole store is written each
time, so for a lot of data, add lines to a file from `swirc.path` instead.

**Files** are in `~/.local/state/swirc/scripts/<script>/`, readable only by you. `swirc.path` makes the file if it isn't there.

**Log lines** have `server` (its name), `buffer` (the channel or nick, in lower case), `kind` (`message`, `action`, `notice`, or `event` for
joins, modes and the like), `nick`, `text` and `time`. They come a few at a time, so typing goes on meanwhile.
The function returns a handle: `remove()` stops it.

## Output

| | |
| --- | --- |
| `swirc.print(...)` | Shows text in the status window. `print` does the same |
| `swirc.notify(title[, text])` | A desktop notification, within the limit for the others |
| `swirc.strip(text)` | The text without colors and formatting |

Use these rather than `io.stdout`, which would write over swirc's screen. The same goes for the output of programs you run
with `os.execute`: send it somewhere, or use `io.popen` to read it.

## Mistakes and limits

- An error stops the handler it happened in. It shows once in the status window, with the file and line.
- Scripts share a thread with swirc, so typing waits while one runs. A handler that computes for more than 2 seconds is
  stopped and not called again until you reload the script. Loading may take 30 seconds. Time spent waiting, such as for a
  program from `io.popen`, isn't counted, and does freeze swirc.
- The limit can't stop a single call into Lua's library or a `__gc` function. A pattern with many `*` or `-` in a row can
  take very long on a long line, so keep patterns for other people's text simple.
- Everything a script sends goes through the same flood control as what you type.
