#include <bee/lua/module.h>
#include <io.h>
#include <limits.h>
#include <stdio.h>

// Even with _IONBF, the UCRT can read one byte past an odd-sized fread.
// PeekNamedPipe cannot see that byte. Read directly from the binary descriptor.
static int readstdin(lua_State* L) {
    lua_Integer size = luaL_checkinteger(L, 1);
    luaL_argcheck(L, size > 0 && size <= INT_MAX, 1, "invalid read size");
    luaL_Buffer b;
    char* buf = luaL_buffinitsize(L, &b, (size_t)size);
    int n     = _read(_fileno(stdin), buf, (unsigned int)size);
    if (n < 0) {
        return luaL_fileresult(L, 0, NULL);
    }
    luaL_pushresultsize(&b, (size_t)n);
    return 1;
}

static int luaopen_readstdin(lua_State* L) {
    lua_pushcfunction(L, readstdin);
    return 1;
}

static bee::lua::callfunc init(bee::lua::register_module, "frontend.readstdin", luaopen_readstdin);
