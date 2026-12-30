/// The Lua side of the scripting API: the `swirc` global and its objects. It runs in every script's
/// state before the script does, with the script's name and folder as arguments.
///
/// All of it goes through one Swift function, `host(name, ...)`, answered in `Client+ScriptAPI.swift`.
/// Swift passes servers as their name, and channels and users as plain tables, which get their
/// methods here. docs/scripting.md describes the API; change them together.
let scriptPrelude = #"""
local script, folder = ...
local host = host
_G.host = nil

swirc = {}

-- One object per server and channel, so that they compare equal and work as table keys.
local servers = setmetatable({}, { __mode = "v" })
local channels = setmetatable({}, { __mode = "v" })
local Server, Channel, User, Command, Handle = {}, {}, {}, {}, {}

local function live(methods, get, name)
  return {
    __name = name,
    __index = function(object, key)
      local method = methods[key]
      if method ~= nil then return method end
      return get(object, key)
    end,
    __tostring = function(object) return object.name end,
  }
end

local user, serverMeta, channelMeta

local function server(name)
  if not name then return nil end
  local object = servers[name]
  if not object then
    object = setmetatable({ name = name }, serverMeta)
    servers[name] = object
  end
  return object
end

local function channel(data)
  if not data then return nil end
  local id = data.server .. "/" .. data.key
  local object = channels[id]
  if not object then
    object = setmetatable({ server = server(data.server), id = data.key }, channelMeta)
    channels[id] = object
  end
  object.name = data.name
  return object
end

serverMeta = live(Server, function(object, key)
  local value = host("server.get", object.name, key)
  if key == "me" then return user(value) end
  return value
end, "server")

channelMeta = live(Channel, function(object, key)
  local value = host("channel.get", object.server.name, object.id, key)
  if key == "me" then return user(value) end
  return value
end, "channel")

local userMeta = {
  __name = "user",
  __index = User,
  __eq = function(a, b) return a.id == b.id and a.server == b.server end,
  __tostring = function(object) return object.nick end,
}

function user(data)
  if not data then return nil end
  data.server = server(data.server)
  return setmetatable(data, userMeta)
end

local function each(list, make)
  for i = 1, #list do list[i] = make(list[i]) end
  return list
end

-- A user object or a nick, as its nick.
local function nickOf(who)
  if type(who) == "table" then return who.nick end
  return who
end

local function nicksOf(...)
  local nicks = {}
  for i = 1, select("#", ...) do nicks[i] = nickOf((select(i, ...))) end
  return nicks
end

-- What print gets, as one text: scripts print numbers, nil and objects too.
local function line(...)
  local words = table.pack(...)
  for i = 1, words.n do words[i] = tostring(words[i]) end
  return table.concat(words, "\t")
end

local function event(e)
  e.server = server(e.server)
  e.channel = channel(e.channel)
  e.user = user(e.user)
  e.by = user(e.by)
  if e.channels then each(e.channels, channel) end
  return e
end

-- Handlers

Handle.__index = Handle
Handle.__name = "handle"
function Handle:remove() host("remove", self.id) end
local function handle(id) return setmetatable({ id = id }, Handle) end

local function callable(fn, what)
  if type(fn) ~= "function" then error(what .. " needs a function", 3) end
  return fn
end

function swirc.on(name, fn)
  callable(fn, "swirc.on")
  return handle(host("on", name, function(e) fn(event(e)) end))
end

function swirc.filter(name, fn)
  callable(fn, "swirc.filter")
  return handle(host("filter", name, function(e)
    if fn(event(e)) == false then return false end
    return e.text
  end))
end

Command.__index = Command
Command.__name = "command"
function Command:print(...) host("command.print", self.out, line(...)) end
function Command:usage() host("command.usage", self.out, self.name) end

function swirc.command(name, options, fn)
  if fn == nil then options, fn = {}, options end
  callable(fn, "swirc.command")
  return handle(host("command", name, options.usage, options.help, function(c)
    fn(setmetatable(event(c), Command))
  end))
end

function swirc.after(seconds, fn) return handle(host("after", seconds, callable(fn, "swirc.after"))) end
function swirc.every(seconds, fn) return handle(host("every", seconds, callable(fn, "swirc.every"))) end

-- State

function swirc.servers() return each(host("servers"), server) end
function swirc.server(name) return server(host("server", name)) end
function swirc.users(mask) return each(host("users", mask), user) end

function swirc.setting(name, default, help)
  host("setting", name, default, help)
  return function() return host("setting.get", name) end
end

local stores = {}
function swirc.store(name)
  if not stores[name] then
    local data = host("store.load", name)
    stores[name] = data
    host("store.watch", name, function() return data end)
  end
  return stores[name]
end

function swirc.path(name) return host("path", name) end
function swirc.logs(fn, done)
  callable(fn, "swirc.logs")
  if done ~= nil then callable(done, "swirc.logs") end
  return handle(host("logs", fn, done))
end

-- Output

function swirc.print(...) host("print", line(...)) end
function swirc.notify(title, text) host("notify", title, text) end
function swirc.strip(text) return host("strip", text) end

-- Servers

function Server:channels() return each(host("server.channels", self.name), channel) end
function Server:channel(name) return channel(host("server.channel", self.name, name)) end
function Server:users(mask) return each(host("server.users", self.name, mask), user) end
function Server:user(nick) return user(host("server.user", self.name, nick)) end
function Server:join(name, key) host("server.join", self.name, name, key) end
function Server:run(command) host("server.run", self.name, command) end
function Server:send(...) host("server.send", self.name, ...) end
function Server:print(...) host("server.print", self.name, line(...)) end
function Server:whois(nick, fn)
  callable(fn, "server:whois")
  host("server.whois", self.name, nickOf(nick), function(w)
    if w then w.server = server(w.server) end
    fn(w)
  end)
end

-- Channels

local function channelMethod(name, arguments)
  Channel[name] = function(self, ...)
    if arguments then return host("channel." .. name, self.server.name, self.id, arguments(...)) end
    return host("channel." .. name, self.server.name, self.id, ...)
  end
end
for _, name in ipairs { "say", "action", "notice", "part", "run" } do channelMethod(name) end
channelMethod("print", line)
for _, name in ipairs { "op", "deop", "voice", "devoice" } do channelMethod(name, nicksOf) end
function Channel:kick(who, reason) host("channel.kick", self.server.name, self.id, nickOf(who), reason) end
function Channel:users(mask) return each(host("channel.users", self.server.name, self.id, mask), user) end
function Channel:user(nick) return user(host("channel.user", self.server.name, self.id, nick)) end

-- Users

function User:say(text) host("user.say", self.server.name, self.nick, text) end
function User:notice(text) host("user.notice", self.server.name, self.nick, text) end
function User:print(...) host("user.print", self.server.name, self.nick, line(...)) end
function User:matches(mask) return host("user.matches", mask, self.nick, self.user, self.host) end
function User:channels() return each(host("user.channels", self.server.name, self.nick), channel) end

-- Lua's own library, where a full-screen program needs something else

print = swirc.print
os.exit = function() error("a script can't end swirc; /script unload " .. script .. " ends the script", 2) end
io.output("/dev/null")
io.input("/dev/null")
package.path = folder .. "/?.lua;" .. folder .. "/?/init.lua"
package.cpath = ""
"""#
