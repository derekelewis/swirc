#include "swirc_lua.h"

#include <stdlib.h>
#include <time.h>

#include "lua/lua.h"
#include "lua/lauxlib.h"
#include "lua/lualib.h"

/* How many instructions run between looks at the clock. */
#define HOOK_INTERVAL 10000

struct swirc_lua {
    lua_State *main;
    lua_State *current;
    swirc_lua_host host;
    void *context;
    /* True while Swift works on the stack. There is no protected call to jump back to then. */
    bool unprotected;
    int depth;
    double limit;
    double deadline;
    bool timed_out;
};

static swirc_lua *owner(lua_State *L) { return *(swirc_lua **)lua_getextraspace(L); }

/* A script that asks for too much memory gets an error. If Swift can't get the little it needs to
 * pass a value, the process is out of memory, and stops as it would anywhere else in swirc. */
static void *allocate(void *context, void *block, size_t old_size, size_t size) {
    swirc_lua *lua = context;
    (void)old_size;
    if (size == 0) {
        free(block);
        return NULL;
    }
    void *moved = realloc(block, size);
    if (moved == NULL && lua->unprotected) abort();
    return moved;
}

/* Processor time, so that waiting for a program or a slow disk doesn't count. */
static double processor_time(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) != 0) return 0;
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

/* Raises the message on top of the stack, saying where in the script it was: the first function
 * from `level` down that isn't C or in a "=" chunk, which are the ones that wrap host. */
static void raise_from_script(lua_State *L, int level) {
    lua_Debug function;
    for (; lua_getstack(L, level, &function); level++) {
        lua_getinfo(L, "Sl", &function);
        if (function.source[0] == '=' || function.currentline < 0) continue;
        lua_pushfstring(L, "%s:%d: ", function.short_src, function.currentline);
        lua_insert(L, -2);
        lua_concat(L, 2);
        break;
    }
    lua_error(L);
}

/* Lua calls this between instructions, but not inside a C function, such as a slow string.find, nor
 * while a __gc function runs. */
static void check_time(lua_State *L, lua_Debug *activation) {
    swirc_lua *lua = owner(L);
    (void)activation;
    if (lua->depth == 0 || processor_time() < lua->deadline) {
        if (lua_gethookcount(L) != HOOK_INTERVAL) lua_sethook(L, check_time, LUA_MASKCOUNT, HOOK_INTERVAL);
        return;
    }
    lua->timed_out = true;
    /* Again at every instruction, so that a pcall inside the script can't carry on. */
    lua_sethook(L, check_time, LUA_MASKCOUNT, 1);
    lua_pushfstring(L, "stopped: it ran for more than %d seconds", (int)lua->limit);
    raise_from_script(L, 0);
}

static int call_host(lua_State *L) {
    swirc_lua *lua = owner(L);
    if (lua->host == NULL) return luaL_error(L, "the script is being unloaded");
    lua_State *outer = lua->current;
    /* A collection could run a script's __gc function in the middle of Swift's work. */
    bool collecting = lua_gc(L, LUA_GCISRUNNING) != 0;
    if (collecting) lua_gc(L, LUA_GCSTOP);
    lua->current = L;
    lua->unprotected = true;
    int results = lua->host(lua->context, L);
    lua->unprotected = false;
    lua->current = outer;
    if (collecting) lua_gc(L, LUA_GCRESTART);
    if (results >= 0) return results;
    raise_from_script(L, 1);
    return 0;
}

static int open_libraries(lua_State *L) {
    /* Scripts find modules in their own folder, not where LUA_PATH says. */
    lua_pushboolean(L, 1);
    lua_setfield(L, LUA_REGISTRYINDEX, "LUA_NOENV");
    luaL_openlibs(L);
    lua_pushcfunction(L, call_host);
    lua_setglobal(L, "host");
    return 0;
}

swirc_lua *swirc_lua_new(swirc_lua_host host, void *context) {
    swirc_lua *lua = calloc(1, sizeof *lua);
    if (lua == NULL) return NULL;
    lua->main = lua_newstate(allocate, lua, luaL_makeseed(NULL));
    if (lua->main == NULL) {
        free(lua);
        return NULL;
    }
    lua->current = lua->main;
    lua->host = host;
    lua->context = context;
    *(swirc_lua **)lua_getextraspace(lua->main) = lua;
    lua_sethook(lua->main, check_time, LUA_MASKCOUNT, HOOK_INTERVAL);
    lua_pushcfunction(lua->main, open_libraries);
    if (lua_pcall(lua->main, 0, 0, 0) != LUA_OK) {
        lua_close(lua->main);
        free(lua);
        return NULL;
    }
    lua->unprotected = true;
    return lua;
}

void swirc_lua_close(swirc_lua *lua) {
    lua->host = NULL;
    lua->unprotected = false;
    /* Closing runs what the script left in __gc and __close. The limit is for the second. */
    lua->depth = 1;
    lua->limit = 1;
    lua->deadline = processor_time() + lua->limit;
    lua_close(lua->main);
    free(lua);
}

lua_State *swirc_lua_stack(swirc_lua *lua) { return lua->current; }

bool swirc_lua_load(swirc_lua *lua, const char *source, size_t length, const char *name) {
    lua->unprotected = false;
    bool loaded = luaL_loadbufferx(lua->current, source != NULL ? source : "", length, name, "t") == LUA_OK;
    lua->unprotected = true;
    return loaded;
}

/* Error values can be anything; swirc shows text. */
static int describe_error(lua_State *L) {
    luaL_tolstring(L, 1, NULL);
    return 1;
}

bool swirc_lua_call(swirc_lua *lua, int arguments, double seconds) {
    lua_State *L = lua->current;
    if (lua->depth == 0) {
        lua->limit = seconds;
        lua->deadline = processor_time() + seconds;
        lua->timed_out = false;
    }
    lua->depth++;
    lua->unprotected = false;
    int function = lua_gettop(L) - arguments;
    lua_pushcfunction(L, describe_error);
    lua_insert(L, function);
    bool succeeded = lua_pcall(L, arguments, 1, function) == LUA_OK;
    lua_remove(L, function);
    lua->unprotected = true;
    lua->depth--;
    if (!succeeded && lua_type(L, -1) != LUA_TSTRING) {
        lua_pop(L, 1);
        lua_pushliteral(L, "error in error handling");
    }
    return succeeded;
}

bool swirc_lua_timed_out(swirc_lua *lua) { return lua->timed_out; }

int swirc_lua_count(lua_State *L) { return lua_gettop(L); }
bool swirc_lua_reserve(lua_State *L, int slots) { return lua_checkstack(L, slots) != 0; }
void swirc_lua_pop(lua_State *L, int count) { lua_pop(L, count); }
int swirc_lua_absolute(lua_State *L, int index) { return lua_absindex(L, index); }

int swirc_lua_kind(lua_State *L, int index) {
    switch (lua_type(L, index)) {
    case LUA_TNONE:
    case LUA_TNIL: return SWIRC_LUA_NIL;
    case LUA_TBOOLEAN: return SWIRC_LUA_BOOLEAN;
    case LUA_TNUMBER: return lua_isinteger(L, index) ? SWIRC_LUA_INTEGER : SWIRC_LUA_NUMBER;
    case LUA_TSTRING: return SWIRC_LUA_STRING;
    case LUA_TTABLE: return SWIRC_LUA_TABLE;
    case LUA_TFUNCTION: return SWIRC_LUA_FUNCTION;
    default: return SWIRC_LUA_OTHER;
    }
}

bool swirc_lua_boolean(lua_State *L, int index) { return lua_toboolean(L, index) != 0; }
int64_t swirc_lua_integer(lua_State *L, int index) { return lua_tointeger(L, index); }
double swirc_lua_number(lua_State *L, int index) { return lua_tonumber(L, index); }

const char *swirc_lua_string(lua_State *L, int index, size_t *length) {
    /* On a number, lua_tolstring would change the value in place. */
    if (lua_type(L, index) != LUA_TSTRING) {
        *length = 0;
        return "";
    }
    return lua_tolstring(L, index, length);
}

void swirc_lua_push_copy(lua_State *L, int index) { lua_pushvalue(L, index); }
void swirc_lua_push_nil(lua_State *L) { lua_pushnil(L); }
void swirc_lua_push_boolean(lua_State *L, bool value) { lua_pushboolean(L, value); }
void swirc_lua_push_integer(lua_State *L, int64_t value) { lua_pushinteger(L, value); }
void swirc_lua_push_number(lua_State *L, double value) { lua_pushnumber(L, value); }
void swirc_lua_push_string(lua_State *L, const char *bytes, size_t length) { lua_pushlstring(L, bytes != NULL ? bytes : "", length); }

void swirc_lua_push_table(lua_State *L, int items, int fields) { lua_createtable(L, items, fields); }
void swirc_lua_set_item(lua_State *L, int index, int64_t position) { lua_rawseti(L, index, position); }
void swirc_lua_set_field(lua_State *L, int index) { lua_rawset(L, index); }
bool swirc_lua_next(lua_State *L, int index) { return lua_next(L, index) != 0; }

int swirc_lua_keep(lua_State *L) { return luaL_ref(L, LUA_REGISTRYINDEX); }
void swirc_lua_push_kept(lua_State *L, int reference) { lua_rawgeti(L, LUA_REGISTRYINDEX, reference); }
void swirc_lua_release(lua_State *L, int reference) { luaL_unref(L, LUA_REGISTRYINDEX, reference); }
