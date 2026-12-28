# Product

What swirc is for, and how to decide what goes in it. [DESIGN.md](DESIGN.md) covers how it looks,
behaves and is built, and [SECURITY.md](SECURITY.md) the threat model.

## What swirc is

swirc is a small, modern, ircII-style IRC client for the terminal, written in Swift, for macOS and
Linux. It is for people who want to be on IRC all day, on several networks, without configuring a
client for an afternoon first or keeping up with a plugin ecosystem afterwards.

It should be good enough to be the only client you use. Being small is no excuse for a missing
basic or a rough edge.

## What it must do well

- **Many networks at once**, each with its own identity, sharing defaults.
- **Connect securely**, with TLS and SASL, and stay connected: reconnect, rejoin, carry on.
- **Windows your way.** One per channel and query, or ircII-style windows that merge any mix of
  them from any network.
- **Tell you what matters.** Highlights, private messages and friends coming online on any
  network, and not much else.
- **The everyday tools.** Nick list, a channel list you can sort and filter, logs, search,
  completion and aliases.
- **Bend to your habits.** Lua scripts can react, change text and add commands, for what only some
  people need. swirc is complete without any.
- **Follow you to other screens.** The relay lets a web app or another front-end share the running
  client. The terminal is complete without it.

## What it won't do

- **DCC**, or file transfer of any kind.
- **A plugin ecosystem.** There is no script repository, installer or bundled scripts.
- **Embeds**: no inline images, link previews or fetching of URLs people post.
- **A graphical interface.** Front-ends are separate projects that speak the relay protocol.
- **A bouncer or a daemon.** The relay belongs to a swirc you are running.
- **Other chat protocols.**

## Principles

1. **It works before you configure it.** Every setting has a default that suits most people.
   Connecting to a network should take a nick and a host.
2. **The user is in charge.** They are an adult who chose a terminal IRC client. Do what they
   asked, explain what happened, and don't make them argue with the program.
3. **Friction must pay for itself.** Every prompt, refusal, required setting and extra keypress is
   a cost paid each time. Undo, a warning or a better default is nearly always the better answer.
4. **Few features, finished.** A feature is done when it handles reconnects, several networks,
   merged windows, `/reload` and the relay, and `/help` and the README explain it. Better to leave one out than ship half.
5. **Familiar first.** When irssi or ircII already has a good answer, use its command names, keys
   and behavior. Differ when ours is clearly better, not just different.
6. **Quiet by default.** An interruption is for something the user would want to be interrupted for.
7. **Few dependencies.** Each one is code we ship and trust without having written it.
   [DESIGN.md](DESIGN.md#dependencies) has the rule.
8. **Your data is yours.** Plain-text config, plain-text logs, no telemetry, no update checks, and
   no connections you didn't ask for.
9. **Practical security.** Protect people from the attacks IRC really brings, mostly without their
   noticing. [SECURITY.md](SECURITY.md) says where that line is.

When principles pull against each other, prefer what makes everyday use better, then what is simpler to maintain.

## Deciding on a feature

Say yes when most of these hold:

- Someone who uses IRC daily would miss it within a week.
- It fits what is there: a command, a pattern, a setting or a line in a window.
- It works without a setting. If it needs one, the default is right for most people.
- It adds no dependency and no new kind of thing to maintain.
- It isn't on the list above of things swirc won't do.

A setting is for real differences in taste or circumstance. It is not a way to avoid choosing a good
default, and each one is there for good. If an alias or a short script can do the job, it doesn't need a command.

Small fixes and rough edges come before new features. A crash, a lost message, text sent to the
wrong place or a dropped connection that doesn't come back comes before everything else.
