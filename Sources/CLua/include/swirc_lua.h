#ifndef SWIRC_LUA_H
#define SWIRC_LUA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* The parts of Lua that LuaRuntime uses. None of these functions raise a Lua error, so none of
 * them jump over the Swift code that called them. */

typedef struct lua_State lua_State;
typedef struct swirc_lua swirc_lua;

/* Runs a call a script made with the global function `host`. Its arguments are at 1 and up on the
 * stack. Returns how many results it pushed, or -1 with an error message on top. The message gets
 * the script's file and line. */
typedef int (*swirc_lua_host)(void *context, lua_State *L);

enum {
    SWIRC_LUA_NIL = 0,
    SWIRC_LUA_BOOLEAN,
    SWIRC_LUA_INTEGER,
    SWIRC_LUA_NUMBER,
    SWIRC_LUA_STRING,
    SWIRC_LUA_TABLE,
    SWIRC_LUA_FUNCTION,
    SWIRC_LUA_OTHER
};

/* Makes a state with Lua's standard library. NULL when there is no memory for it. */
swirc_lua *swirc_lua_new(swirc_lua_host host, void *context);
void swirc_lua_close(swirc_lua *lua);
/* The stack to use now: a coroutine's while one of its calls runs, else the main one. */
lua_State *swirc_lua_stack(swirc_lua *lua);

/* Compiles source text and pushes it as a function, or pushes an error message and returns false.
 * `name` is "@" and a file name, or "=" and a name for code that errors shouldn't point to. */
bool swirc_lua_load(swirc_lua *lua, const char *source, size_t length, const char *name);
/* Calls the function below `arguments` values. Leaves its first result, or an error message and
 * returns false. The outermost call may use `seconds` of processor time. */
bool swirc_lua_call(swirc_lua *lua, int arguments, double seconds);
/* Whether the last outermost call was stopped for using too much time. */
bool swirc_lua_timed_out(swirc_lua *lua);

int swirc_lua_count(lua_State *L);
bool swirc_lua_reserve(lua_State *L, int slots);
void swirc_lua_pop(lua_State *L, int count);
int swirc_lua_absolute(lua_State *L, int index);

int swirc_lua_kind(lua_State *L, int index);
bool swirc_lua_boolean(lua_State *L, int index);
int64_t swirc_lua_integer(lua_State *L, int index);
double swirc_lua_number(lua_State *L, int index);
/* Only for strings. The bytes last while the string is on the stack. */
const char *swirc_lua_string(lua_State *L, int index, size_t *length);

void swirc_lua_push_copy(lua_State *L, int index);
void swirc_lua_push_nil(lua_State *L);
void swirc_lua_push_boolean(lua_State *L, bool value);
void swirc_lua_push_integer(lua_State *L, int64_t value);
void swirc_lua_push_number(lua_State *L, double value);
void swirc_lua_push_string(lua_State *L, const char *bytes, size_t length);

void swirc_lua_push_table(lua_State *L, int items, int fields);
/* Pops a value into item `position` of the table at `index`. */
void swirc_lua_set_item(lua_State *L, int index, int64_t position);
/* Pops a value and the key below it into the table at `index`. */
void swirc_lua_set_field(lua_State *L, int index);
/* Pops a key and pushes the next key and value of the table at `index`, or nothing at its end. */
bool swirc_lua_next(lua_State *L, int index);

/* Pops a value and keeps it until it is released. */
int swirc_lua_keep(lua_State *L);
void swirc_lua_push_kept(lua_State *L, int reference);
void swirc_lua_release(lua_State *L, int reference);

#endif
