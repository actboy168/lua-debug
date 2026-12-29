#pragma once

#include "compat/lua.h"

#ifdef LUAJIT_VERSION
#    include <lj_debug.h>
#else
#    include <lstate.h>
#endif

namespace luadebug {
    // Calls made by the debugger must not trigger the target's hooks.
    inline int debug_pcall(lua_State* hL, int nargs, int nresults) {
#ifdef LUAJIT_VERSION
        global_State* g = G(hL);
        bool active     = hook_active(g);
        hook_enter(g);
        int status = lua_pcall(hL, nargs, nresults, 0);
        if (!active) {
            hook_leave(g);
        }
#else
        lu_byte allow = hL->allowhook;
        hL->allowhook = 0;
        int status    = lua_pcall(hL, nargs, nresults, 0);
        hL->allowhook = allow;
#endif
        return status;
    }

    // Consume the userdata and leave the iterator, state and initial key.
    inline bool begin_pairs(lua_State* hL) {
        if (!lua_getmetatable(hL, -1)) {
            lua_pop(hL, 1);
            return false;
        }
        lua_getfield(hL, -1, "__pairs");
        if (!lua_isfunction(hL, -1)) {
            lua_pop(hL, 3);
            return false;
        }
        lua_remove(hL, -2);
        lua_insert(hL, -2);
        if (debug_pcall(hL, 1, 3) != LUA_OK) {
            lua_pop(hL, 1);
            return false;
        }
        return true;
    }

    // Keep iterator, state, key, value on success. Pop the value to advance.
    inline int next_pair(lua_State* hL) {
        lua_pushvalue(hL, -3);
        lua_pushvalue(hL, -3);
        lua_pushvalue(hL, -3);
        lua_remove(hL, -4);
        if (debug_pcall(hL, 2, 2) != LUA_OK) {
            lua_pop(hL, 3);
            return LUA_TNONE;
        }
        int type = lua_type(hL, -2);
        if (type == LUA_TNIL) {
            lua_pop(hL, 4);
        }
        return type;
    }
}
