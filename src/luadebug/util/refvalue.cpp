#include "util/refvalue.h"

#include <bee/nonstd/unreachable.h>

#include <cassert>
#include <cstring>

#include "compat/table.h"
#include "rdebug_lua.h"
#include "util/host_call.h"

namespace luadebug::refvalue {
    static int eval(FRAME_LOCAL v, lua_State* hL, value*) {
        lua_Debug ar;
        if (!lua_getstack(hL, v.frame, &ar) || !lua_getlocal(hL, &ar, v.n)) {
            return LUA_TNONE;
        }
        return lua_type(hL, -1);
    }

    static int eval(FRAME_FUNC v, lua_State* hL, value*) {
        lua_Debug ar;
        return lua_getstack(hL, v.frame, &ar) && lua_getinfo(hL, "f", &ar) ? LUA_TFUNCTION : LUA_TNONE;
    }

    static int eval(GLOBAL, lua_State* hL, value*) {
#if LUA_VERSION_NUM == 501
        lua_pushvalue(hL, LUA_GLOBALSINDEX);
        return LUA_TTABLE;
#else
        return lua::rawgeti(hL, LUA_REGISTRYINDEX, LUA_RIDX_GLOBALS);
#endif
    }

    static int eval(REGISTRY v, lua_State* hL, value*) {
        switch (v.type) {
        case REGISTRY_TYPE::REGISTRY:
            lua_pushvalue(hL, LUA_REGISTRYINDEX);
            return LUA_TTABLE;
        case REGISTRY_TYPE::DEBUG_REF:
            return lua::getfield(hL, LUA_REGISTRYINDEX, "__debugger_ref");
        case REGISTRY_TYPE::DEBUG_WATCH:
            return lua::getfield(hL, LUA_REGISTRYINDEX, "__debugger_watch");
        default:
            std::unreachable();
        }
    }

    static int eval(STACK v, lua_State* hL, value*) {
        lua_pushvalue(hL, v.index);
        return lua_type(hL, -1);
    }

    // A failed lookup must leave the target stack unchanged.
    static bool push_parent(lua_State* hL, value* parent, int expected) {
        int type = eval(parent, hL);
        if (type == expected) {
            return true;
        }
        if (type != LUA_TNONE) {
            lua_pop(hL, 1);
        }
        return false;
    }

    static int replace_parent(lua_State* hL, bool found) {
        if (!found) {
            lua_pop(hL, 1);
            return LUA_TNONE;
        }
        lua_replace(hL, -2);
        return lua_type(hL, -1);
    }

    static int eval(UPVALUE v, lua_State* hL, value* parent) {
        if (!push_parent(hL, parent, LUA_TFUNCTION)) {
            return LUA_TNONE;
        }
        return replace_parent(hL, lua_getupvalue(hL, -1, v.n) != nullptr);
    }

    static bool push_metatable_target(lua_State* hL, value* parent, int type) {
        switch (type) {
        case LUA_TNIL:
            lua_pushnil(hL);
            break;
        case LUA_TBOOLEAN:
            lua_pushboolean(hL, 0);
            break;
        case LUA_TNUMBER:
            lua_pushinteger(hL, 0);
            break;
        case LUA_TSTRING:
            lua_pushstring(hL, "");
            break;
        case LUA_TLIGHTUSERDATA:
            lua_pushlightuserdata(hL, nullptr);
            break;
        case LUA_TTABLE:
        case LUA_TUSERDATA: {
            int t = eval(parent, hL);
            if (t == LUA_TTABLE || t == LUA_TUSERDATA) {
                return true;
            }
            if (t != LUA_TNONE) {
                lua_pop(hL, 1);
            }
            return false;
        }
        default:
            return false;
        }
        return true;
    }

    static int eval(METATABLE v, lua_State* hL, value* parent) {
        if (!push_metatable_target(hL, parent, v.type)) {
            return LUA_TNONE;
        }
        return replace_parent(hL, lua_getmetatable(hL, -1));
    }

    static int eval(USERVALUE v, lua_State* hL, value* parent) {
        if (!push_parent(hL, parent, LUA_TUSERDATA)) {
            return LUA_TNONE;
        }
        int t = lua_getiuservalue(hL, -1, v.n);
        lua_replace(hL, -2);
        return t;
    }

    using table_access = bool (*)(lua_State*, const void*, unsigned int);

    static int eval_table(lua_State* hL, value* parent, unsigned int index, table_access get) {
        if (!push_parent(hL, parent, LUA_TTABLE)) {
            return LUA_TNONE;
        }
        const void* t = lua_topointer(hL, -1);
        return replace_parent(hL, t && get(hL, t, index));
    }

    static int eval(TABLE_ARRAY v, lua_State* hL, value* parent) {
        return eval_table(hL, parent, v.index, table::get_array);
    }

    static int eval(TABLE_HASH_KEY v, lua_State* hL, value* parent) {
        return eval_table(hL, parent, v.index, table::get_hash_k);
    }

    static int eval(TABLE_HASH_VAL v, lua_State* hL, value* parent) {
        return eval_table(hL, parent, v.index, table::get_hash_v);
    }

    static int eval_userdata(lua_State* hL, value* parent, unsigned int index, bool key) {
        if (!push_parent(hL, parent, LUA_TUSERDATA) || !begin_pairs(hL)) {
            return LUA_TNONE;
        }
        for (unsigned int i = 0;; ++i) {
            int type = next_pair(hL);
            if (type == LUA_TNONE || type == LUA_TNIL) {
                return LUA_TNONE;
            }
            if (i == index) {
                // Keep just the requested key or value.
                lua_remove(hL, key ? -1 : -2);
                lua_remove(hL, -2);
                lua_remove(hL, -2);
                return lua_type(hL, -1);
            }
            lua_pop(hL, 1);
        }
    }

    static int eval(USERDATA_KEY v, lua_State* hL, value* parent) {
        return eval_userdata(hL, parent, v.index, true);
    }

    static int eval(USERDATA_VAL v, lua_State* hL, value* parent) {
        return eval_userdata(hL, parent, v.index, false);
    }

    static int eval(FENV, lua_State* hL, value* parent) {
#if LUA_VERSION_NUM == 501
        if (push_parent(hL, parent, LUA_TFUNCTION)) {
            lua_getfenv(hL, -1);
            lua_replace(hL, -2);
            return lua_type(hL, -1);
        }
#endif
        return LUA_TNONE;
    }

    int eval(value* v, lua_State* hL) {
        return visit([hL, v](auto&& arg) { return eval(arg, hL, v + 1); }, *v);
    }

    template <typename T>
    static bool assign(T, lua_State*, value*) {
        return false;
    }

    static bool assign(FRAME_LOCAL v, lua_State* hL, value*) {
        lua_Debug ar;
        if (lua_getstack(hL, v.frame, &ar) == 0) {
            return false;
        }
        return lua_setlocal(hL, &ar, v.n) != nullptr;
    }

    static bool assign(UPVALUE v, lua_State* hL, value* parent) {
        if (!push_parent(hL, parent, LUA_TFUNCTION)) {
            return false;
        }
        lua_insert(hL, -2);
        return lua_setupvalue(hL, -2, v.n) != nullptr;
    }

    static bool assign(METATABLE v, lua_State* hL, value* parent) {
        if (!push_metatable_target(hL, parent, v.type)) {
            return false;
        }
        lua_insert(hL, -2);
        int metattype = lua_type(hL, -1);
        if (metattype != LUA_TNIL && metattype != LUA_TTABLE) {
            return false;
        }
        lua_setmetatable(hL, -2);
        return true;
    }

    static bool assign(USERVALUE v, lua_State* hL, value* parent) {
        if (!push_parent(hL, parent, LUA_TUSERDATA)) {
            return false;
        }
        lua_insert(hL, -2);
        lua_setiuservalue(hL, -2, v.n);
        return true;
    }

    static bool assign_table(lua_State* hL, value* parent, unsigned int index, table_access set) {
        if (!push_parent(hL, parent, LUA_TTABLE)) {
            return false;
        }
        lua_insert(hL, -2);
        const void* t = lua_topointer(hL, -2);
        return t && set(hL, t, index);
    }

    static bool assign(TABLE_ARRAY v, lua_State* hL, value* parent) {
        return assign_table(hL, parent, v.index, table::set_array);
    }

    static bool assign(TABLE_HASH_VAL v, lua_State* hL, value* parent) {
        return assign_table(hL, parent, v.index, table::set_hash_v);
    }

    bool assign(value* v, lua_State* hL) {
        int top = lua_gettop(hL);
        bool ok = visit([hL, v](auto&& arg) { return assign(arg, hL, v + 1); }, *v);
        lua_settop(hL, top - 2);
        return ok;
    }

    value* create_userdata(luadbg_State* L, int n) {
        return (value*)luadbg_newuserdatauv(L, n * sizeof(value), 0);
    }

    value* create_userdata(luadbg_State* L, int n, int parent) {
        assert(luadbg_type(L, parent) == LUADBG_TUSERDATA);
        void* parent_data  = luadbg_touserdata(L, parent);
        size_t parent_size = static_cast<size_t>(luadbg_rawlen(L, parent));
        void* v            = luadbg_newuserdatauv(L, n * sizeof(value) + parent_size, 0);
        memcpy((std::byte*)v + n * sizeof(value), parent_data, parent_size);
        return (value*)v;
    }
}
