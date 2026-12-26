# Review instructions

Failure in this repo means a stranger on IRC gets to run something on the user's machine, read
their secrets or speak as them, or the user's own messages get lost or go to the wrong place.
That's always Important.

Judge changes against swirc's
[SECURITY.md](https://github.com/derekelewis/swirc/blob/main/docs/SECURITY.md),
[PRODUCT.md](https://github.com/derekelewis/swirc/blob/main/docs/PRODUCT.md) and
[DESIGN.md](https://github.com/derekelewis/swirc/blob/main/docs/DESIGN.md). Where the existing
code disagrees with them, they win.

## Important

- A crash, a hang, or a connection that doesn't come back.
- Something people do every day that stops working, or fails without saying so. That includes
  after a reconnect, with several networks, in a merged window and through the relay.
- A security problem SECURITY.md rates "Fix now" or "Fix before merging". Name the attacker from
  its table, the steps, what they gain, and what the fix costs the user.
- A control stricter than the threat model needs: a prompt, refusal, lockout, limit or required
  setting that stops no attacker in that table, refuses where a warning would do, can't be turned
  off, or repeats a layer that already works. Say who it gets in the way of and what would be
  enough. Often that is deleting it.
- Something PRODUCT.md says the project won't do, or a new dependency the maintainer hasn't
  agreed to.

## Not a finding

- Style, naming, refactoring ideas and missing tests. Report no Nits at all.
- "Could be hardened" or "best practice" with no attacker named.
- Anything SECURITY.md rates "Mention" or "Leave out", or lists as out of scope or already
  decided.
- A risk the user chose in their own config, such as turning off TLS or a login.
- Lockfiles, generated code, and anything CI already checks.

## Every finding

- A claim about behavior needs a file and a line as evidence.
- If a bug is part of a pattern, say so, so every case gets fixed.
- Don't suggest a fix that adds a control these rules would flag.
- No findings is a good result.

## When these change

- **Connecting and reconnecting:** check that channels, their keys and away status come back, and
  that `/connect` and `/reconnect` work in every state.
- **Windows:** check that focus stays put, every buffer still has a window, and no pane jumps when
  a front-end makes the change.
- **`/reload`:** check that changed settings take effect, and that a mistake in the file changes
  nothing.
- **Parsing what servers send:** check that absurd numbers and missing fields can't crash it.
- **Anywhere IRC text is written**, such as the screen, logs or notifications: check that control
  characters are cleaned.
- **The relay protocol:** check that existing messages still mean the same.
