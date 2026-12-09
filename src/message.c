#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <fcntl.h>
#include <unistd.h>
#include "lsdbus.h"

/* set in luaopen_lsdbus_core if the running VM is LuaJIT */
int lsdbus_vm_is_luajit = 0;

/* lua_checkstack for msg_fromlua and msg_tolua.
 *
 * LuaJIT's lua_checkstack refuses sizes beyond LUAI_MAXCSTACK (8000)
 * and any size once more than 8000 slots are in use, although its
 * stack grows automatically on push, so large messages work
 * regardless. This cannot be decided at compile time, because a
 * core.so built against the PUC Lua 5.1 headers is loaded by LuaJIT
 * too (both share the lua/5.1 module path). */
static int msg_checkstack(lua_State *L, int n)
{
	return lua_checkstack(L, n) || lsdbus_vm_is_luajit;
}

/* LuaJIT has no 64bit Lua number - it is a double - so 64bit D-Bus
 * integers are exchanged with Lua as FFI cdata. Both helpers are gated
 * on LUA_VERSION_NUM < 502, which covers LuaJIT 2.x and plain Lua 5.1;
 * there lsdbus_vm_is_luajit is 0 and they do nothing. Lua 5.2+ has a
 * 64bit lua_Integer and needs none of this. */

/* Push an integer wider than 32 bit. lua_pushinteger would truncate it
 * where lua_Integer is narrower than 64 bit (Lua 5.1 and LuaJIT on 32 bit
 * targets); a lua_Number holds it exactly up to 2^53, and push_int64
 * hands out cdata beyond that. */
static void push_wide_int(lua_State *L, int64_t v)
{
	if (sizeof(lua_Integer) < 8)
		lua_pushnumber(L, (lua_Number)v);
	else
		lua_pushinteger(L, (lua_Integer)v);
}

void lsdbus_push_uint64(lua_State *L, uint64_t v)
{
	if (sizeof(lua_Integer) < 8)
		lua_pushnumber(L, (lua_Number)v);
	else
		lua_pushinteger(L, (lua_Integer)v);
}

/* Check / get an optional unsigned 64bit argument, such as a time in usec.
 * Unlike luaL_checkinteger this works where lua_Integer is 32 bit, where
 * a CLOCK_MONOTONIC usec value exceeds it after ~36 minutes of uptime. */
uint64_t lsdbus_checkuint64(lua_State *L, int idx)
{
	uint64_t v;

	if (lua_type(L, idx) == LUA_TNUMBER && lua_tonumber(L, idx) < 0)
		luaL_argerror(L, idx, "must not be negative");

	if (!lsdbus_toint64(L, idx, &v))
		luaL_argerror(L, idx, "integer expected");

	/* negative in disguise: "-1", -1LL, or 2^63.. on 5.1/5.2/LuaJIT */
	if (v > INT64_MAX)
		luaL_argerror(L, idx, "out of range");

	return v;
}

/* usec, or infinity (UINT64_MAX): math.huge or a UINT64_MAX cdata */
uint64_t lsdbus_checkusec(lua_State *L, int idx)
{
	if (lua_type(L, idx) == LUA_TNUMBER && lua_tonumber(L, idx) == HUGE_VAL)
		return UINT64_MAX;

	/* 10: LuaJIT's LUA_TCDATA. lsdbus_toint64 maps -1LL to UINT64_MAX
	 * too: compare the text, which keeps the sign */
	if (lua_type(L, idx) == 10) {
		int inf = !strcmp(luaL_tolstring(L, idx, NULL), "18446744073709551615ULL");

		lua_pop(L, 1);
		if (inf)
			return UINT64_MAX;
	}

	return lsdbus_checkuint64(L, idx);
}

uint64_t lsdbus_optuint64(lua_State *L, int idx, uint64_t def)
{
	return lua_isnoneornil(L, idx) ? def : lsdbus_checkuint64(L, idx);
}

/* lua_tointegerx widened to 64 bit, plus LuaJIT cdata.
 *
 * lua_tointegerx cannot see cdata, but tostring() renders int64_t and
 * uint64_t as "<digits>LL" / "<digits>ULL", while every other ctype
 * renders as "cdata<...>: 0x...". Parsing that therefore converts and
 * type-checks in one step, with no FFI needed on this side. Either
 * signedness is accepted in any slot; callers truncate to their slot
 * width, as the plain Lua number path does. Returns 1 on success. */
int lsdbus_toint64(lua_State *L, int idx, uint64_t *out)
{
	int ok;
#if LUA_VERSION_NUM < 502
	int absidx = lua_absindex(L, idx);
#endif

	/* Where lua_Integer is narrower than 64 bit (Lua 5.1 and LuaJIT on
	 * 32 bit targets, where it is ptrdiff_t), lua_tointegerx rejects
	 * every number beyond it. On 5.1, 5.2 and LuaJIT the compat
	 * lua_tointegerx casts out-of-range numbers, which is undefined
	 * (aarch64 saturates 2^63 to INT64_MAX). Convert the lua_Number
	 * directly instead: any integral value in the int64/uint64 range
	 * is accepted. */
	if ((sizeof(lua_Integer) < 8 || LUA_VERSION_NUM <= 502) &&
	    lua_type(L, idx) == LUA_TNUMBER) {
		lua_Number d = lua_tonumber(L, idx);

		if (d != d)	/* NaN: the casts below would be undefined */
			return 0;

		if (d < 0) {
			if (d < -9223372036854775808.0 || (lua_Number)(int64_t)d != d)
				return 0;
			*out = (uint64_t)(int64_t)d;
		} else {
			if (d >= 18446744073709551616.0 || (lua_Number)(uint64_t)d != d)
				return 0;
			*out = (uint64_t)d;
		}
		return 1;
	}

#if LUA_VERSION_NUM <= 502
	/* a numeric string takes the compat cast too: reject it outside
	 * the int64 range, where that cast is undefined */
	if (lua_type(L, idx) == LUA_TSTRING && lua_isnumber(L, idx)) {
		lua_Number d = lua_tonumber(L, idx);

		if (!(d >= -9223372036854775808.0 && d < 9223372036854775808.0))
			return 0;
	}
#endif

	*out = (uint64_t)lua_tointegerx(L, idx, &ok);

#if LUA_VERSION_NUM < 502
	if (!ok && lsdbus_vm_is_luajit) {
		const char *s;
		char *end;

		lua_getglobal(L, "tostring");
		lua_pushvalue(L, absidx);
		if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
			lua_pop(L, 1);
			return 0;
		}

		s = lua_tostring(L, -1);
		if (s) {
			*out = (*s == '-') ? (uint64_t)strtoll(s, &end, 10)
					   : strtoull(s, &end, 10);
			ok = end != s && (!strcmp(end, "LL") || !strcmp(end, "ULL"));
		}
		lua_pop(L, 1);
	}
#endif
	return ok;
}

#if LUA_VERSION_NUM < 502

#define REG_CDATA_BOX	"lsdbus.cdata_box"

/* Push a 64bit value as cdata, but only where a Lua number would lose
 * it: 2^53 is the largest integer a double still holds exactly, so
 * anything smaller keeps returning a plain Lua number as before.
 *
 * LuaJIT has no C API for creating cdata, so the boxing is done by a
 * Lua closure casting a pointer to the value. It is compiled on first
 * use and cached in the registry, which keeps it per lua_State; false
 * is cached instead if this LuaJIT was built without the FFI.
 *
 * Returns 0 if nothing was pushed and the caller should push a plain
 * Lua number. */
static int push_int64(lua_State *L, uint64_t v, int is_signed)
{
	const int64_t exact = 1LL << 53;

	if (!lsdbus_vm_is_luajit)
		return 0;

	if (is_signed ? ((int64_t)v >= -exact && (int64_t)v <= exact)
		      : (v <= (uint64_t)exact))
		return 0;

	lua_getfield(L, LUA_REGISTRYINDEX, REG_CDATA_BOX);

	if (lua_isnil(L, -1)) {
		lua_pop(L, 1);
		if (luaL_dostring(L,
			"local ffi = require('ffi')\n"
			"local u64p, i64p = ffi.typeof('uint64_t *'), ffi.typeof('int64_t *')\n"
			"return function(p, signed)\n"
			"   if signed then return ffi.cast(i64p, p)[0] end\n"
			"   return ffi.cast(u64p, p)[0]\n"
			"end\n") != LUA_OK) {
			lua_pop(L, 1);
			lua_pushboolean(L, 0);
		}
		lua_pushvalue(L, -1);
		lua_setfield(L, LUA_REGISTRYINDEX, REG_CDATA_BOX);
	}

	if (!lua_isfunction(L, -1)) {
		lua_pop(L, 1);
		return 0;
	}

	lua_pushlightuserdata(L, &v);
	lua_pushboolean(L, is_signed);
	lua_call(L, 2, 1);
	return 1;
}

#else
# define push_int64(L, v, is_signed)	0
#endif

/**
 * table_explode - unpack the table at src onto the top of the stack
 *
 * @param L
 * @pos relative or absolute stack position of table to unpack
 * @return number of elements unpacked or -1 in case of error.

 * The table stays at pos. msg_fromlua drops the elements by resetting
 * the stack on container close, the table itself goes with the
 * enclosing container or the final reset. In the error case, the
 * reason is pushed on top of the stack. The caller checks that pos
 * holds a table.
 *
 * limit: a container is unpacked onto the Lua stack as a whole, so
 * its size is bound by the stack: about 8000 elements on Lua 5.1
 * (LUAI_MAXCSTACK), 65000 on LuaJIT and 1000000 on Lua 5.3 and later
 * (LUAI_MAXSTACK), half of that for dicts. To lift it, convert the
 * elements one by one (lua_geti, lua_next) instead of exploding.
 */
static int table_explode(lua_State *L, int pos)
{
	int len;

	pos = lua_absindex(L, pos);
	lua_len(L, pos);
	len = lua_tointeger(L, -1);
	lua_pop(L, 1);

	if (len < 0) {
		lua_pushliteral(L, "invalid table length");
		return -1;
	}

	if (!msg_checkstack(L, len+2)) {
		lua_pushliteral(L, "table too large");
		return -1;
	}

	for (int i=1; i<=len; i++) {
		lua_geti(L, pos, i);
		dbg("pushed %s value", lua_typename(L, lua_type(L, -1)));
	}

	return len;
}

/**
 * dict_explode - unpack the table at src onto the top of the stack
 *
 * this function is identical to the one above except that the table
 * is traversed as a dictionary (pairs) instead of as an array
 * (ipairs). The function returns the sum of keys and values pushed
 * onto the stack.
 */
static int dict_explode(lua_State *L, int pos)
{
	int len=0;

	pos = lua_absindex(L, pos);
	lua_pushnil(L);  /* first key */
	while (lua_next(L, pos) != 0) {
		if (!msg_checkstack(L, 4)) {
			lua_pushliteral(L, "table too large");
			return -1;
		}

		dbg("pushed %s - %s to pos %i",
		    lua_typename(L, lua_type(L, -2)),
		    lua_typename(L, lua_type(L, -1)), pos+len-1);
		/* duplicate key to top for next iteration */
		lua_pushvalue(L, -2);
		len++;
	}

	return len*2;
}

int push_sd_bus_error(lua_State* L, const sd_bus_error* err)
{
	if (!err)
		return -1;
	lua_newtable(L);
	if (err->name)
		lua_pushstring(L, err->name);
	else
		lua_pushnil(L);
	lua_rawseti(L, -2, 1);
	if (err->message)
		lua_pushstring(L, err->message);
	else
		lua_pushnil(L);
	lua_rawseti(L, -2, 2);
	return 1;
}

/*
 * Copied from lsdbus v248-rc2-173-g275334c562
 */
#define BUS_CONTAINER_DEPTH 128

#include <stdbool.h>

#define assert_return(expr, r) do { } while (0)

typedef struct {
        const char *types;
        unsigned n_struct;
        unsigned n_array;
	int stackpos;
	int top;
	int keypos;	/* dict entry: stack index of its key, else -1 */
	const char *label; /* "element", "field" or NULL: names the
			    * position of a value in it in error messages */
} TypeStack;

static int type_stack_push(TypeStack *stack,
			   unsigned max,
			   unsigned *i,
			   const char *types,
			   unsigned n_struct,
			   unsigned n_array,
			   int stackpos,
			   int top,
			   int keypos,
			   const char *label) {
        assert(stack);
        assert(max > 0);

        if (*i >= max)
                return -EINVAL;

        stack[*i].types = types;
        stack[*i].n_struct = n_struct;
        stack[*i].n_array = n_array;
	stack[*i].stackpos = stackpos;
	stack[*i].top = top;
	stack[*i].keypos = keypos;
	stack[*i].label = label;
        (*i)++;

        return 0;
}

static int type_stack_pop(TypeStack *stack,
			  unsigned max,
			  unsigned *i,
			  const char **types,
			  unsigned *n_struct,
			  unsigned *n_array,
			  int *stackpos,
			  int *top) {
	(void) max;

        assert(stack);
        assert(max > 0);
        assert(types);
        assert(n_struct);
        assert(n_array);
        assert(stackpos);

        if (*i <= 0)
                return 0;

        (*i)--;
        *types = stack[*i].types;
        *n_struct = stack[*i].n_struct;
        *n_array = stack[*i].n_array;
	/* -1: no own stack value (dict entry), keep the position */
	if (stack[*i].stackpos >= 0)
		*stackpos = stack[*i].stackpos;
	*top = stack[*i].top;

        return 1;
}

static bool bus_type_is_basic(char c) {
        static const char valid[] = {
                SD_BUS_TYPE_BYTE,
                SD_BUS_TYPE_BOOLEAN,
                SD_BUS_TYPE_INT16,
                SD_BUS_TYPE_UINT16,
                SD_BUS_TYPE_INT32,
                SD_BUS_TYPE_UINT32,
                SD_BUS_TYPE_INT64,
                SD_BUS_TYPE_UINT64,
                SD_BUS_TYPE_DOUBLE,
                SD_BUS_TYPE_STRING,
                SD_BUS_TYPE_OBJECT_PATH,
                SD_BUS_TYPE_SIGNATURE,
                SD_BUS_TYPE_UNIX_FD
        };

        return !!memchr(valid, c, sizeof(valid));
}

static int signature_element_length_internal(
                const char *s,
                bool allow_dict_entry,
                unsigned array_depth,
                unsigned struct_depth,
                size_t *l) {

        int r;

        if (!s)
                return -EINVAL;

        assert(l);

        if (bus_type_is_basic(*s) || *s == SD_BUS_TYPE_VARIANT) {
                *l = 1;
                return 0;
        }

        if (*s == SD_BUS_TYPE_ARRAY) {
                size_t t;

                if (array_depth >= 32)
                        return -EINVAL;

                r = signature_element_length_internal(s + 1, true, array_depth+1, struct_depth, &t);
                if (r < 0)
                        return r;

                *l = t + 1;
                return 0;
        }

        if (*s == SD_BUS_TYPE_STRUCT_BEGIN) {
                const char *p = s + 1;

                if (struct_depth >= 32)
                        return -EINVAL;

                while (*p != SD_BUS_TYPE_STRUCT_END) {
                        size_t t;

                        r = signature_element_length_internal(p, false, array_depth, struct_depth+1, &t);
                        if (r < 0)
                                return r;

                        p += t;
                }

                if (p - s < 2)
                        /* D-Bus spec: Empty structures are not allowed; there
                         * must be at least one type code between the parentheses.
                         */
                        return -EINVAL;

                *l = p - s + 1;
                return 0;
        }

        if (*s == SD_BUS_TYPE_DICT_ENTRY_BEGIN && allow_dict_entry) {
                const char *p = s + 1;
                unsigned n = 0;

                if (struct_depth >= 32)
                        return -EINVAL;

                while (*p != SD_BUS_TYPE_DICT_ENTRY_END) {
                        size_t t;

                        if (n == 0 && !bus_type_is_basic(*p))
                                return -EINVAL;

                        r = signature_element_length_internal(p, false, array_depth, struct_depth+1, &t);
                        if (r < 0)
                                return r;

                        p += t;
                        n++;
                }

                if (n != 2)
                        return -EINVAL;

                *l = p - s + 1;
                return 0;
        }

        return -EINVAL;
}

static int signature_element_length(const char *s, size_t *l) {
        return signature_element_length_internal(s, true, 0, 0, l);
}

/* push an error about the value at stack index pos: "message argument
 * #argno", the position of the value in the open containers, then the
 * reason. argno counts the top-level complete types of the signature,
 * the same for every caller, unlike a stack index. returns -EINVAL */
static int argerr(lua_State *L, int argno, const TypeStack *stack, unsigned n,
		  int pos, const char *fmt, ...)
{
	va_list ap;
	int base = lua_gettop(L);

	/* no room for the pieces: push one string, without the
	 * position. the slot is still reserved, by the call itself
	 * or by table_explode */
	if (!msg_checkstack(L, n + 4)) {
		char reason[256], msg[300];

		va_start(ap, fmt);
		vsnprintf(reason, sizeof(reason), fmt, ap);
		va_end(ap);
		snprintf(msg, sizeof(msg), "message argument #%d (%s)", argno, reason);
		lua_pushstring(L, msg);
		return -EINVAL;
	}

	lua_pushfstring(L, "message argument #%d", argno);

	for (unsigned i = 0; i < n; i++) {
		/* the position in container i: the value, or the
		 * container below it, whose frame saved where i resumes */
		int p = (i + 1 < n) ? stack[i + 1].stackpos - 1 : pos;

		if (stack[i].label != NULL)
			lua_pushfstring(L, " %s %d", stack[i].label, p - stack[i].top);
	}

	lua_pushliteral(L, " (");
	va_start(ap, fmt);
	lua_pushvfstring(L, fmt, ap);
	va_end(ap);
	lua_pushliteral(L, ")");
	lua_concat(L, lua_gettop(L) - base);

	return -EINVAL;
}

#define ARGERR(pos, ...) argerr(L, argno, stack, *stack_ptr, pos, __VA_ARGS__)

/* msg_fromlua with the type stack of the caller, which holds the
 * open containers if the conversion fails */
static int fromlua(lua_State *L, sd_bus_message *m, const char *types, int stpos,
		   TypeStack *stack, unsigned *stack_ptr)
{
        unsigned n_array, n_struct;
        int r, top, stpos0, argno = 0;

        assert_return(m, -EINVAL);
        assert_return(types, -EINVAL);
        assert_return(!m->sealed, -EPERM);
        assert_return(!m->poisoned, -ESTALE);

        /* consumed values are skipped instead of removed, which
         * would shift the rest of the stack each time (O(n^2) for
         * arrays). an exploded container is dropped on close by
         * resetting the stack to its frame top. */
        stpos = stpos0 = lua_absindex(L, stpos);
        n_array = (unsigned) -1;
        n_struct = strlen(types);

        for (;;) {
                const char *t;

                if (n_array == 0 || (n_array == (unsigned) -1 && n_struct == 0)) {
                        r = type_stack_pop(stack, BUS_CONTAINER_DEPTH, stack_ptr, &types, &n_struct, &n_array, &stpos, &top);
                        if (r < 0) {
				lua_pushfstring(L, "invalid type string %s, no container to close", types);
                                return r;
			}
                        if (r == 0)
                                break;

                        /* exploded container: drop it with its elements */
                        if (top >= 0)
                                lua_settop(L, top);

                        r = sd_bus_message_close_container(m);
			dbg("sd_bus_message_close_container");
                        if (r < 0) {
				lua_pushfstring(L, "failed to close container %s", strerror(-r));
                                return r;
			}

                        continue;
                }

                /* a top-level value: the next message argument. a
                 * value in a container keeps the one of the container */
                if (*stack_ptr == 0)
                        argno = stpos - stpos0 + 1;

                t = types;
                if (n_array != (unsigned) -1)
                        n_array--;
                else {
                        types++;
                        n_struct--;
                }

                switch (*t) {

                case SD_BUS_TYPE_BYTE: {
			uint64_t v;
			uint8_t x;
			if (!lsdbus_toint64(L, stpos, &v)) {
				return ARGERR(stpos, "integer expected, got %s",
					      luaL_typename(L, stpos));
			}
			x = (uint8_t)v;
			dbg("append BYTE %c", x);
			r = sd_bus_message_append_basic(m, *t, &x);
			stpos++;
			break;
                }

                case SD_BUS_TYPE_BOOLEAN: {
			int type = lua_type(L, stpos);
			if (type != LUA_TBOOLEAN) {
				return ARGERR(stpos, "boolean expected, got %s",
					      lua_typename(L, type));
			}
			int x = lua_toboolean(L, stpos);
			dbg("append bool %i", x);
			r = sd_bus_message_append_basic(m, *t, &x);
			stpos++;
                        break;
		}

                case SD_BUS_TYPE_INT32:
                case SD_BUS_TYPE_UINT32:
                case SD_BUS_TYPE_UNIX_FD: {
                        uint64_t v;
                        uint32_t x;

			static_assert(sizeof(int32_t) == sizeof(int), "int != int32_t");

			if (!lsdbus_toint64(L, stpos, &v)) {
				return ARGERR(stpos, "integer expected, got %s",
					      luaL_typename(L, stpos));
			}

			x = (uint32_t)v;
			dbg("append uint/int/fd %u", x);
			r = sd_bus_message_append_basic(m, *t, &x);
			stpos++;
                        break;
                }

                case SD_BUS_TYPE_INT16:
                case SD_BUS_TYPE_UINT16: {
			uint64_t v;
                        uint16_t x;

			if (!lsdbus_toint64(L, stpos, &v)) {
				return ARGERR(stpos, "integer expected, got %s",
					      luaL_typename(L, stpos));
			}

			x = (uint16_t)v;
			dbg("append UINT16 %u", x);
                        r = sd_bus_message_append_basic(m, *t, &x);
			stpos++;
                        break;
                }

                case SD_BUS_TYPE_INT64:
                case SD_BUS_TYPE_UINT64: {
                        uint64_t x;

			if (!lsdbus_toint64(L, stpos, &x)) {
				return ARGERR(stpos, "integer expected, got %s",
					      luaL_typename(L, stpos));
			}

                        dbg("append UINT64 %lu", x);
                        r = sd_bus_message_append_basic(m, *t, &x);
			stpos++;
                        break;
                }

                case SD_BUS_TYPE_DOUBLE: {
			int ok;
                        double x;

			x = lua_tonumberx(L, stpos, &ok);

			if (!ok) {
				return ARGERR(stpos, "number expected, got %s",
					      luaL_typename(L, stpos));
			}

			dbg("append DOUBLE %f", x);
                        r = sd_bus_message_append_basic(m, *t, &x);
			stpos++;
                        break;
                }

                case SD_BUS_TYPE_STRING:
                case SD_BUS_TYPE_OBJECT_PATH:
                case SD_BUS_TYPE_SIGNATURE: {
			size_t len;
			const char *x = lua_tolstring(L, stpos, &len);

			if (x == NULL) {
				return ARGERR(stpos, "string expected, got %s",
					      luaL_typename(L, stpos));
			}

			/* a D-Bus string ends at its first NUL byte. NUL
			 * padding goes without loss, anything else after
			 * that byte would be cut off */
			for (size_t i = strlen(x); i < len; i++) {
				if (x[i] != '\0') {
					return ARGERR(stpos, "string has data after a NUL byte");
				}
			}

			dbg("append string %s", x);
                        r = sd_bus_message_append_basic(m, *t, x);
			stpos++;
                        break;
                }

                case SD_BUS_TYPE_ARRAY: {
                        size_t k;

                        r = signature_element_length(t + 1, &k);
                        if (r < 0) {
				lua_pushfstring(L, "invalid array type string %s", t);
                                return r;
			}
                        {
                                char s[k + 1];
                                memcpy(s, t + 1, k);
                                s[k] = 0;

                                r = sd_bus_message_open_container(m, SD_BUS_TYPE_ARRAY, s);
                                if (r < 0) {
					lua_pushfstring(L, "failed to open array container for %s: %s",
							t, strerror(-r));
                                        return r;
				}
                        }

                        if (n_array == (unsigned) -1) {
                                types += k;
                                n_struct -= k;
                        }

			if (lua_type(L, stpos) != LUA_TTABLE)
				return ARGERR(stpos, "table expected, got %s",
					      luaL_typename(L, stpos));

			/* exploded before the push, so that an error is
			 * reported at the table in the parent container */
			top = lua_gettop(L);
			if (t[1] == SD_BUS_TYPE_DICT_ENTRY_BEGIN)
				r = dict_explode(L, stpos);
			else
				r = table_explode(L, stpos);

			if (r < 0)
				return ARGERR(stpos, "%s", lua_tostring(L, -1));

			/* a dict entry is named by its key, not by its
			 * position in the stack */
                        r = type_stack_push(stack, BUS_CONTAINER_DEPTH, stack_ptr, types, n_struct, n_array, stpos + 1, top, -1,
					    t[1] == SD_BUS_TYPE_DICT_ENTRY_BEGIN ? NULL : "element");
                        if (r < 0) {
				lua_pushfstring(L, "container depth %d exceeded", BUS_CONTAINER_DEPTH);
                                return r;
			}

                        types = t + 1;
                        n_struct = k;
			n_array = lua_gettop(L) - top;
			if (t[1] == SD_BUS_TYPE_DICT_ENTRY_BEGIN)
				n_array /= 2;

			dbg("appending container %c of size %u", t[1], n_array);

			stpos = top + 1;
                        break;
                }

                case SD_BUS_TYPE_VARIANT: {
			const char* s="v";

			int ltype = lua_type(L, stpos);

			if (ltype != LUA_TTABLE)
				return ARGERR(stpos, "variant table expected, got %s",
					      lua_typename(L, ltype));

			top = lua_gettop(L);
			r = table_explode(L, stpos);

			if (r < 0)
				return ARGERR(stpos, "%s", lua_tostring(L, -1));

			if (r != 2)
				return ARGERR(stpos, "variant table with %d elements, expected 2", r);

			if (lua_type(L, -2) != LUA_TSTRING)
				return ARGERR(stpos, "variant typestring expected, got %s",
					      luaL_typename(L, -2));

			/* the typestring is parsed in the following
			 * iterations, so it must stay on the stack to
			 * keep the Lua string anchored. it is dropped
			 * on variant close, when types is restored to
			 * the parent's */
			s = lua_tostring(L, -2);

			dbg("pushing variant of type %s", s);

                        r = sd_bus_message_open_container(m, SD_BUS_TYPE_VARIANT, s);
                        if (r < 0)
				return ARGERR(stpos, "failed to open variant for typestr '%s': %s",
					      s, strerror(-r));

                        r = type_stack_push(stack, BUS_CONTAINER_DEPTH, stack_ptr, types, n_struct, n_array, stpos + 1, top, -1, NULL);
                        if (r < 0) {
				lua_pushfstring(L, "container depth %d exceeded", BUS_CONTAINER_DEPTH);
                                return r;
			}

			types = s;
			n_struct = strlen(s);
			n_array = (unsigned) -1;
			stpos =	lua_absindex(L,	-1);
			dbg("appending variant %s of size %u", types, n_struct);

                        break;
                }

                case SD_BUS_TYPE_STRUCT_BEGIN:
                case SD_BUS_TYPE_DICT_ENTRY_BEGIN: {
                        size_t k;

                        r = signature_element_length(t, &k);
                        if (r < 0) {
				lua_pushfstring(L, "invalid %s type string %s",
						*t == SD_BUS_TYPE_STRUCT_BEGIN ? "struct" : "dict", t);
                                return r;
			}

                        {
                                char s[k - 1];

                                memcpy(s, t + 1, k - 2);
                                s[k - 2] = 0;

                                r = sd_bus_message_open_container(m, *t == SD_BUS_TYPE_STRUCT_BEGIN ? SD_BUS_TYPE_STRUCT : SD_BUS_TYPE_DICT_ENTRY, s);
                                if (r < 0) {
					lua_pushfstring(L, "failed to open %s container for %s: %s",
							*t == SD_BUS_TYPE_STRUCT_BEGIN ? "struct" : "dict",
							t, strerror(-r));

                                        return r;
				}
                        }

                        if (n_array == (unsigned) -1) {
                                types += k - 1;
                                n_struct -= k - 1;
                        }

                        /* a dict entry has no table of its own, its key
                         * and value follow at stpos. a struct is exploded
                         * before the push, so that an error is reported
                         * at the table in the parent container */
                        if (*t == SD_BUS_TYPE_STRUCT_BEGIN) {
				if (lua_type(L, stpos) != LUA_TTABLE)
					return ARGERR(stpos, "table expected, got %s",
						      luaL_typename(L, stpos));

				top = lua_gettop(L);
				if (table_explode(L, stpos) < 0)
					return ARGERR(stpos, "%s", lua_tostring(L, -1));

                                r = type_stack_push(stack, BUS_CONTAINER_DEPTH, stack_ptr, types, n_struct, n_array, stpos + 1, top, -1, "field");
				stpos = top + 1;
			} else
                                r = type_stack_push(stack, BUS_CONTAINER_DEPTH, stack_ptr, types, n_struct, n_array, -1, -1, stpos, NULL);
                        if (r < 0) {
				lua_pushfstring(L, "container depth %d exceeded", BUS_CONTAINER_DEPTH);
                                return r;
			}

                        types = t + 1;
                        n_struct = k - 2;
                        n_array = (unsigned) -1;

			dbg("struct: %c", *t);
                        break;
                }

                default:
			lua_pushfstring(L, "invalid or unexpected typestring '%c'", *t);
                        return -EINVAL;
                }

                /* a basic value sd-bus refuses, e.g. an invalid object
                 * path. the containers return their errors above */
                if (r < 0)
			return ARGERR(stpos - 1, "failed to append as '%c': %s",
				      *t, strerror(-r));
        }

	lua_settop(L, stpos0 - 1);
	return 1;
}

#undef ARGERR

/* a dict key fit for an error message: short, printable ASCII */
static int key_printable(const char *key, size_t len)
{
	if (len == 0 || len > 64)
		return 0;

	for (size_t i = 0; i < len; i++) {
		if (key[i] < 0x20 || key[i] > 0x7e)
			return 0;
	}

	return 1;
}

/* append the keys of the dict entries a failed value is in to the
 * error message on the top of the stack: the position of a value in
 * a dict says nothing */
static void add_dict_keys(lua_State *L, const TypeStack *stack, unsigned n)
{
	int msg = lua_gettop(L), nkeys = 0;

	if (lua_type(L, msg) != LUA_TSTRING || !lua_checkstack(L, 3 * n + 1))
		return;

	for (unsigned i = 0; i < n; i++) {
		size_t len;
		const char *key;

		if (stack[i].keypos < 0)
			continue;

		/* a copy, as lua_tolstring converts a number in place */
		lua_pushstring(L, nkeys ? "/'" : " (dict key '");
		lua_pushvalue(L, stack[i].keypos);
		key = lua_tolstring(L, -1, &len);

		if (key == NULL || !key_printable(key, len)) {
			lua_pop(L, 2);
			continue;
		}

		lua_pushliteral(L, "'");
		nkeys++;
	}

	if (nkeys) {
		lua_pushliteral(L, ")");
		lua_concat(L, lua_gettop(L) - msg + 1);
	}
}

/**
 * msg_fromlua
 *
 * @param L
 * @param m message to fill with Lua data
 * @types dbus type string
 * @stpos stack position where message data starts
 *
 * All arguments are popped from the stack.
 *
 * @return 0 if OK, <0 if not. In case of error, an error message is
 * pushed to the top of the stack.
 */
int msg_fromlua(lua_State *L, sd_bus_message *m, const char *types, int stpos)
{
	TypeStack stack[BUS_CONTAINER_DEPTH];
	unsigned stack_ptr = 0;
	int r = fromlua(L, m, types, stpos, stack, &stack_ptr);

	if (r < 0)
		add_dict_keys(L, stack, stack_ptr);

	return r;
}

/* the fds duplicated for the values of a message (MSG_DUP_FDS) */
struct fd_list {
	int *fd;
	int n;
};

/* duplicate fd and add it to fds. returns the new fd or -errno */
static int fd_list_dup(struct fd_list *fds, int fd)
{
	int *tmp, newfd;

	tmp = realloc(fds->fd, (fds->n + 1) * sizeof(int));

	if (tmp == NULL)
		return -ENOMEM;

	fds->fd = tmp;
	newfd = fcntl(fd, F_DUPFD_CLOEXEC, 3);

	if (newfd < 0)
		return -errno;

	fds->fd[fds->n++] = newfd;
	return newfd;
}

/* mt: stack index of the ARRAY_MT, STRUCT_MT, VARIANT_MT metatables,
 * pushed once by msg_tolua to save a registry lookup per table */
static int __msg_tolua(lua_State *L, sd_bus_message* m, char ctype, int raw, int mt,
		       struct fd_list *fds)
{
	int r;
	/* next index of the table filled by this frame, a raw variant
	 * table already holds its typestring at 1 */
	lua_Integer idx = (raw && ctype == SD_BUS_TYPE_VARIANT) ? 2 : 1;

        for (;;) {
                /* _cleanup_free_ char *prefix = NULL; */
                const char *contents = NULL;
                char type;
                union {
                        uint8_t u8;
                        uint16_t u16;
                        int16_t s16;
                        uint32_t u32;
                        int32_t s32;
                        uint64_t u64;
                        int64_t s64;
                        double d64;
			const char *string;
                        int i;
                } basic;

                r = sd_bus_message_peek_type(m, &type, &contents);

                if (r < 0) {
                        lua_pushfstring(L, "msg_tolua: peek_type failed: %s", strerror(-r));
                        return r;
                }

                if (r == 0) {
			if(ctype==0)
				return 0;

                        r = sd_bus_message_exit_container(m);
                        if (r < 0) {
				lua_pushfstring(L, "msg_tolua: failed to exit container: %s", strerror(-r));
				return r;
			}

			dbg("exit container ctype %c", ctype);
                        return 0;
                }

                /* only top-level values and containers grow the
                 * stack: a value inside a container goes into its
                 * table right away, within the slots reserved on
                 * container entry. 4 covers the pushes of one
                 * iteration, the error message included */
                if ((ctype == 0 || type == SD_BUS_TYPE_ARRAY ||
                     type == SD_BUS_TYPE_STRUCT || type == SD_BUS_TYPE_VARIANT ||
                     type == SD_BUS_TYPE_DICT_ENTRY) && !msg_checkstack(L, 4)) {
                        /* drop the partial result to make room */
                        lua_settop(L, mt - 1);
                        lua_pushliteral(L, "msg_tolua: Lua stack overflow");
                        return -ENOMEM;
                }

		if (type == SD_BUS_TYPE_ARRAY || type == SD_BUS_TYPE_STRUCT) {
			dbg("enter ARRAY/STRUCT container: %c", type);

                        r = sd_bus_message_enter_container(m, type, contents);

                        if (r < 0) {
				lua_pushfstring(L, "msg_tolua: failed to enter container: %s", strerror(-r));
				return r;
			}

			lua_newtable(L);

			lua_pushvalue(L, type == SD_BUS_TYPE_ARRAY ? mt : mt + 1);
			lua_setmetatable(L, -2);

			r = __msg_tolua(L, m, type, raw, mt, fds);
			if (r < 0)
				return r;
			goto update_table;

		} else if (type == SD_BUS_TYPE_DICT_ENTRY) {
			dbg("enter DICT_ENTRY container: %c", type);

                        r = sd_bus_message_enter_container(m, type, contents);

                        if (r < 0) {
				lua_pushfstring(L, "msg_tolua: failed to enter container: %s", strerror(-r));
				return r;
			}

			r = __msg_tolua(L, m, type, raw, mt, fds);
			if (r < 0)
				return r;
			/* lua_rawset raises on a NaN key (type d), which is
			 * under control of the peer */
			if (lua_type(L, -2) == LUA_TNUMBER && isnan(lua_tonumber(L, -2))) {
				lua_pushliteral(L, "msg_tolua: NaN dict key");
				return -EINVAL;
			}
			dbg("rawset into parent at -3");
			lua_rawset(L, -3);
			continue;

		} else if (type == SD_BUS_TYPE_VARIANT) {
			dbg("enter VARIANT container: %c", type);

			r = sd_bus_message_enter_container(m, type, contents);

                        if (r < 0) {
				lua_pushfstring(L, "msg_tolua: failed to enter container: %s", strerror(-r));
				return r;
			}
			if (raw) {
				lua_newtable(L);
				lua_pushvalue(L, mt + 2);
				lua_setmetatable(L, -2);
				lua_pushstring(L, contents);
				lua_rawseti(L, -2, 1);
			}

			r = __msg_tolua(L, m, type, raw, mt, fds);
			if (r < 0)
				return r;
			goto update_table;
		}

                r = sd_bus_message_read_basic(m, type, &basic);
                if (r < 0) {
			lua_pushfstring(L, "msg_tolua: read_basic error: %s", strerror(-r));
			return r;
		}

                assert(r > 0);

                switch (type) {
                case SD_BUS_TYPE_BYTE:
			dbg("push BYTE");
			lua_pushinteger(L, basic.u8);
                        break;

                case SD_BUS_TYPE_BOOLEAN:
			dbg("push BOOLEAN");
			lua_pushboolean(L, basic.i);
                        break;

                case SD_BUS_TYPE_INT16:
			dbg("push INT16");
			lua_pushinteger(L, basic.s16);
			break;

                case SD_BUS_TYPE_UINT16:
			dbg("push UINT16");
			lua_pushinteger(L, basic.u16);
                        break;

                case SD_BUS_TYPE_INT32:
			dbg("push INT32 %i", basic.s32);
			lua_pushinteger(L, basic.s32);
			break;

                case SD_BUS_TYPE_UNIX_FD:
			/* the fd is closed with the message. for values
			 * that outlive it, hand out a duplicate, which
			 * the receiver owns */
			if (fds != NULL) {
				r = fd_list_dup(fds, basic.i);
				if (r < 0) {
					lua_pushfstring(L, "msg_tolua: failed to duplicate fd: %s", strerror(-r));
					return r;
				}
				basic.i = r;
			}
			dbg("push FD %i", basic.i);
			lua_pushinteger(L, basic.i);
			break;

                case SD_BUS_TYPE_UINT32:
			dbg("push UINT32");
			lsdbus_push_uint64(L, basic.u32);
                        break;

                case SD_BUS_TYPE_INT64:
			dbg("push INT64");
			if (!push_int64(L, (uint64_t)basic.s64, 1))
				push_wide_int(L, basic.s64);
			break;

                case SD_BUS_TYPE_UINT64:
			dbg("push UINT64");
			if (!push_int64(L, basic.u64, 0))
				lsdbus_push_uint64(L, basic.u64);
                        break;

                case SD_BUS_TYPE_DOUBLE:
			dbg("push DOUBLE");
			lua_pushnumber(L, basic.d64);
                        break;

                case SD_BUS_TYPE_STRING:
                case SD_BUS_TYPE_OBJECT_PATH:
                case SD_BUS_TYPE_SIGNATURE:
			dbg("push STRING/OBJ/sig %s", basic.string);
			lua_pushstring(L, basic.string);
                        break;

                default:
			lua_pushfstring(L, "msg_tolua: unknown basic type: %c", type);
			return -EINVAL;
                }

	update_table:
		if (ctype == SD_BUS_TYPE_ARRAY ||
		    ctype == SD_BUS_TYPE_STRUCT ||
		    (raw && ctype == SD_BUS_TYPE_VARIANT)) {
			if (lua_type(L, -2) != LUA_TTABLE) {
				lua_pushfstring(L, "%c rawseti: not table at -2", ctype);
				return -EINVAL;
			}

			dbg("rawseti t[%lld]", (long long)idx);
			lua_rawseti(L, -2, idx++);
		}
        }

        return 0;
}

/**
 * msg_tolua
 *
 * @param L
 * @param m message to convert, its values are pushed onto the stack
 * @param flags MSG_RAW, MSG_DUP_FDS
 *
 * @return the number of values pushed, <0 if not OK. In case of
 * error, an error message is pushed to the top of the stack.
 *
 * Not protected: a Lua error raised while converting, which takes
 * running out of memory, skips the cleanup here (the duplicated fds)
 * and that of a caller outside of a callback (its messages). So does
 * one raised by lua_pushcfunction in msg_fromlua_pcall, which
 * allocates on Lua 5.1 and LuaJIT.
 */
int msg_tolua(lua_State *L, sd_bus_message* m, int flags)
{
	int ret, nargs;
	struct fd_list fds = { NULL, 0 };

	nargs = lua_gettop(L);
	/* 3 metatables plus the error message of __msg_tolua. on
	 * failure the message takes one slot of the caller's budget */
	if (!msg_checkstack(L, 4)) {
		lua_pushliteral(L, "msg_tolua: Lua stack overflow");
		return -ENOMEM;
	}
	luaL_getmetatable(L, ARRAY_MT);
	luaL_getmetatable(L, STRUCT_MT);
	luaL_getmetatable(L, VARIANT_MT);
	ret = __msg_tolua(L, m, 0, flags & MSG_RAW, nargs + 1,
			  (flags & MSG_DUP_FDS) ? &fds : NULL);

	/* no values, so nobody to close the fds duplicated for them */
	if (ret < 0) {
		for (int i=0; i<fds.n; i++)
			close(fds.fd[i]);
	}

	free(fds.fd);

	if (ret < 0)
		return ret;
	/* drop the metatables below the results */
	lua_rotate(L, nargs + 1, -3);
	lua_pop(L, 3);
	return lua_gettop(L) - nargs;
}

struct fromlua_ctx {
	sd_bus_message *m;
	const char *types;
	int stpos;
};

static int msg_fromlua_p(lua_State *L)
{
	struct fromlua_ctx *c = (struct fromlua_ctx*) lua_touserdata(L, -1);

	lua_pop(L, 1);

	if (msg_fromlua(L, c->m, c->types, c->stpos) < 0)
		return lua_error(L);

	/* the values below stpos */
	return lua_gettop(L);
}

/**
 * msg_fromlua_pcall - msg_fromlua in a protected call
 *
 * The conversion calls metamethods of the values and allocates
 * memory. A Lua error raised by that is returned like a failed
 * conversion. For callers outside of a protected call, which would
 * leak m otherwise.
 *
 * Parameters and return value are those of msg_fromlua. In case of
 * error, the error object is the only value left on the stack.
 */
int msg_fromlua_pcall(lua_State *L, sd_bus_message *m, const char *types, int stpos)
{
	int top = lua_gettop(L);
	struct fromlua_ctx c = { .m = m, .types = types, .stpos = lua_absindex(L, stpos) };

	/* called with the whole stack, as stpos is an index into it. a
	 * light C function with the context as extra last argument: a
	 * closure would be allocated on every call */
	lua_pushcfunction(L, msg_fromlua_p);
	lua_insert(L, 1);
	lua_pushlightuserdata(L, &c);

	if (lua_pcall(L, top + 1, LUA_MULTRET, 0) != LUA_OK)
		return -1;

	return 1;
}
