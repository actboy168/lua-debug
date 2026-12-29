#pragma once

#include <array>
#include <cstdint>
#include <new>
#include <type_traits>
#include <utility>

#include "util/variant.h"

struct lua_State;
struct luadbg_State;

namespace luadebug::refvalue {
    struct FRAME_LOCAL {
        uint16_t frame;
        int16_t n;
    };
    struct FRAME_FUNC {
        uint16_t frame;
    };
    struct GLOBAL {};
    enum class REGISTRY_TYPE {
        REGISTRY,
        DEBUG_REF,
        DEBUG_WATCH,
    };
    struct REGISTRY {
        REGISTRY_TYPE type;
    };
    struct STACK {
        int index;
    };
    struct UPVALUE {
        int n;
    };
    struct METATABLE {
        int type;
    };
    struct USERVALUE {
        int n;
    };
    struct TABLE_ARRAY {
        unsigned int index;
    };
    struct TABLE_HASH_KEY {
        unsigned int index;
    };
    struct TABLE_HASH_VAL {
        unsigned int index;
    };
    struct USERDATA_KEY {
        unsigned int index;
    };
    struct USERDATA_VAL {
        unsigned int index;
    };
    struct FENV {};
    using value = variant<
        FRAME_LOCAL,
        FRAME_FUNC,
        GLOBAL,
        REGISTRY,
        STACK,
        UPVALUE,
        METATABLE,
        USERVALUE,
        TABLE_ARRAY,
        TABLE_HASH_KEY,
        TABLE_HASH_VAL,
        USERDATA_KEY,
        USERDATA_VAL,
        FENV>;
    static_assert(std::is_trivially_copyable_v<value>);

    int eval(value* v, lua_State* hL);
    bool assign(value* v, lua_State* hL);
    value* create_userdata(luadbg_State* L, int n);
    value* create_userdata(luadbg_State* L, int n, int parent);

    template <typename T, typename... Types>
    constexpr bool one_of = (std::is_same_v<T, Types> || ...);

    template <typename T>
    constexpr bool is_root = one_of<T, FRAME_LOCAL, FRAME_FUNC, GLOBAL, REGISTRY, STACK, METATABLE>;

    template <typename T>
    constexpr bool is_child = one_of<T, UPVALUE, METATABLE, USERVALUE, TABLE_ARRAY, TABLE_HASH_KEY, TABLE_HASH_VAL, USERDATA_KEY, USERDATA_VAL, FENV>;

    template <typename Root>
    inline void create(luadbg_State* L, Root root) {
        static_assert(is_root<Root>);
        new (create_userdata(L, 1)) value(std::move(root));
    }

    template <typename Child>
    inline void create(luadbg_State* L, int parent, Child child) {
        static_assert(is_child<Child>);
        new (create_userdata(L, 1, parent)) value(std::move(child));
    }

    template <typename Child, typename Root>
    inline void create(luadbg_State* L, Child child, Root root) {
        static_assert(is_child<Child> && is_root<Root>);
        new (create_userdata(L, 2)) std::array<value, 2> { std::move(child), std::move(root) };
    }
}
