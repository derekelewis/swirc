# Lua

`lua/` is the source of Lua 5.5.1, unchanged, without the `lua` and `luac` programs. Its license is in
`LICENSE`, copied from the end of `lua/lua.h`. To update it, replace those files with the ones in `src/` of a release from https://www.lua.org/ftp/,
leaving out `lua.c` and `luac.c`.

`swirc_lua.c` is swirc's: the few functions `LuaRuntime` calls. Lua reports errors with `longjmp`, which must never
jump over Swift code. So everything that can raise an error runs inside a protected call here, and Swift reports its own
errors by returning.
