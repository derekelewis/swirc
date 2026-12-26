# Working on swirc

swirc is a minimalistic Swift IRC client for the terminal. Read these before you change or review code:

- [docs/PRODUCT.md](docs/PRODUCT.md): what swirc is for, and what it won't do.
- [docs/DESIGN.md](docs/DESIGN.md): how it looks, behaves and is built.
- [docs/SECURITY.md](docs/SECURITY.md): the threat model. Read it before you add a guard, limit, prompt or
  refusal, and before you report a security finding.

If the code and these documents disagree, the documents say where we are going. Don't take existing
strictness as the standard to match.

Build with `swift build` and test with `swift test` (Swift 6.4). Strict memory safety warnings are errors.
