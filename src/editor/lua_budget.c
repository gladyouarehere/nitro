#include <lua5.4/lua.h>
#include <lua5.4/lauxlib.h>

/* The error unwinds only Lua/C frames back to lua_pcall, never a Zig callback. */
static void budget_hook(lua_State *state, lua_Debug *unused) {
    (void)unused;
    unsigned *remaining = (unsigned *)lua_getextraspace(state);
    if (--*remaining == 0) luaL_error(state, "extension exceeded its instruction budget");
}

int nitro_lua_call(lua_State *state, int arguments, int results) {
    *(unsigned *)lua_getextraspace(state) = 200;
    lua_sethook(state, budget_hook, LUA_MASKCOUNT, 1000);
    int status = lua_pcall(state, arguments, results, 0);
    lua_sethook(state, NULL, 0, 0);
    return status;
}
