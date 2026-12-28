# Design

How swirc should look, behave and be built. [PRODUCT.md](PRODUCT.md) says what it is for and
[SECURITY.md](SECURITY.md) what it defends against. The [README](../README.md) documents
the features themselves.

## The screen

- **The conversation gets the space.** One top bar, one status bar per pane, one input line and an
  optional nick list. Nothing else is permanent. No boxes, banners, splash screens or logos.
- **It is always clear where typing goes.** The prompt names the target. In a merged window
  every line says where it came from.
- **Nothing moves on its own.** Scrolled-back text stays still when new lines arrive. Focus changes
  only because of something the user did in this terminal, never because of an incoming message or a front-end.
- **Text looks as it was sent.** Wrap it and color it, but don't rewrite it or hide it without
  saying so. When space runs out, cut the least important part first.
- **Any size works.** Panes shrink sensibly, the nick list goes before the text does, and wide
  characters and emoji line up.

### Color

- Use the terminal's own colors for text and background, so light and dark themes both work.
- Color means something: who is speaking, how much a window wants you, what went wrong.
  Decoration alone is not a reason.
- Never rely on color by itself. A number, symbol or word carries the same meaning.
- Styles live in `Theme.swift`, not in drawing code.

### Attention

There are three levels: something happened, someone spoke, someone spoke to you. Only the last may
raise a desktop notification, along with a watched nick coming online. Don't notify about something
the user is already looking at. Floods collapse into one line that says so.

## Keys and commands

- **Everything can be done from the keyboard**, and everything important by a command. The mouse only helps.
- **irssi's keys and names where they exist.** Emacs-style editing in the input line.
- Many terminals can't send every combination, so a feature needs a key that works in all of them, or a command.
- **Commands act at once** on the current window, channel or server, and take a name to act on
  another. Repeating one does no harm.
- **Ask before acting only when it can't be undone and is easy to do by accident.** Today that is
  sending a large paste. Don't add confirmations for things the user typed on purpose.
- A new command comes with `/help`, completion and a line in the README.

## Words

- Say what happened, then what to do about it: `Not connected to libera`,
  `Disconnected: Ping timeout. Reconnecting in 8s (/disconnect to stop).`
- Plain and short. No exclamation marks, apologies, jokes or internal names.
- Put a message where the user is looking or where it belongs, once. Don't repeat an error
  until something changes.
- Nothing fails silently. If swirc didn't do what was asked, it says so.

## Configuration

- One TOML file, written by the user. swirc changes it only when they type `/save`, and then only
  what they changed with `/set` and `/server`: comments, order and everything else stay as they were.
- Lists built up with commands (`/alias`, `/notify`, `/ignore`) are kept in `state.json` and apply on top.
- An unknown key or a wrong type is an error that names the key, because a typo that is quietly ignored
  wastes an evening. A choice that is unusual or risky but valid is at most a warning.
- `/reload` applies what it can without dropping a connection, and says what waits. If the file has
  a mistake, everything stays as it was.
- Name settings after what the user sees. Use 0 for "off" or "no limit". An old config must keep working after an upgrade.

## Front-ends

- One swirc, one shared state: servers, buffers, windows and read positions. Focus, scrolling
  and the input line belong to each screen.
- The terminal is not a relay client and doesn't depend on one being there.
- A front-end can do what a person at the terminal can, through the same commands. Don't build a second set of rules for it.
- [relay-protocol.md](relay-protocol.md) is a contract. Add to it freely; don't change what a
  message already means. Its examples are tested.

## Scripts

- [scripting.md](scripting.md) is the reference. The API is small, and every addition is a promise.
- Handlers get one table with named fields, so that adding a field breaks nothing.
- Give scripts objects and methods. Text a stranger chose should never have to be pasted into a command.
- A script's commands and settings work like swirc's own: `/help`, completion, `/set`, the relay.
- A mistake in a script stops that handler, says where it was, and leaves swirc running.
- Scripts are trusted, like the config file. Limits on them are for accidents.

## The code

- **Layers point one way.** `IRCProtocol` and `TOML` do no I/O. `IRCNetwork`, `TerminalUI`, `LuaRuntime`
  and `RelayServer` don't know about the client. `SwircCore` ties them together.
- **One owner for state.** The client's state lives on the main actor. Network code sends it events.
- **Drawing is a function of state.** `draw(into:)` fills a grid and the renderer sends the difference.
  Only the terminal layer writes escape sequences, apart from notifications.
- **Write the simple version.** No abstraction for a second case that doesn't exist, no options
  nobody asked for, no handling for states that can't happen. Deleting code is a good change.
- **It has to feel instant.** Typing, switching windows and scrolling don't wait for the network,
  the disk or a large channel.
- **Test behavior.** Use the in-process server and the drawn grid rather than private details, and
  add a test with each bug fix. No test needs the network.
- **macOS and Linux are equals.** CI runs both. A feature may differ only where the system does.

### Dependencies

swirc depends on swift-nio, swift-nio-ssl and swift-argument-parser, all from Apple, and on Lua, whose
source is in `Sources/CLua`. A new one needs
the maintainer's agreement first, and a reason that covers these:

- What it does is hard to get right, such as TLS, and isn't in the standard library or Foundation.
- Writing the part we need would be clearly worse. A few hundred lines we understand, like
  the TOML parser, is fine.
- It is maintained, has a license that fits GPL-3.0, and brings little with it.

Few dependencies doesn't mean writing our own cryptography. If something needs real crypto, use what
swift-nio-ssl or the system provides, or find a design that doesn't need it.
