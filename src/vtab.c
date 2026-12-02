#include <stdlib.h>
#include <stdarg.h>
#include "lsdbus.h"

#define SDBUS_VTAB	"sd_bus_vtable"

/* size of the error messages composed here */
#define VT_ERRMSG_MAX	512

/* where a getter leaves the reason of its failure while
 * lsdbus_emit_prop_changed runs (VT_ERRMSG_MAX bytes), otherwise
 * NULL: sd-bus passes on an errno only */
static __thread char *emit_reason;

/* userdata of a vtable slot. sd-bus uses the vtable until it frees
 * the slot, which is later than the unref of the Lua slot object if
 * a handler of the slot does that: freed by vtab_ud_destroy */
struct vtab_ud {
	lua_State *L;
	sd_bus_vtable *vt;
};

/* the handlers of a slot unref'ed by one of its handlers can still be
 * called until that handler returns, the slottab is gone then */
static int object_removed(sd_bus_error *ret_error)
{
	return sd_bus_error_set(ret_error, SD_BUS_ERROR_UNKNOWN_OBJECT, "object removed");
}


static int tolstring_p(lua_State *L)
{
	luaL_tolstring(L, 1, NULL);
	return 1;
}

/* the error object on the top of the stack as a string, for logging */
static const char* errstr(lua_State *L)
{
	const char *s = lua_tostring(L, -1);
	return s ? s : "-";
}

/* make msg fit for a D-Bus error message and for a Lua error that
 * is not taken for a D-Bus error ("name|message"): ASCII without
 * '|'. A reason can hold parts of a value, e.g. a typestring */
static void errmsg_clean(char *msg)
{
	for (; *msg; msg++) {
		if (*msg == '\n' || *msg == '\t')
			continue;

		if (*msg < 0x20 || *msg > 0x7e || *msg == '|')
			*msg = '?';
	}
}

/* set the error of a result that can not be converted to D-Bus,
 * which is the fault of the handler: say which one and why */
static void result_error(sd_bus_error *ret_error, const char *name,
			 const char *what, const char *member, const char *reason)
{
	char msg[VT_ERRMSG_MAX];

	snprintf(msg, sizeof(msg), "invalid return value of %s %s: %s", what, member, reason);
	errmsg_clean(msg);
	sd_bus_error_set(ret_error, name, msg);
}

/* keep the reason a getter failed for lsdbus_emit_prop_changed */
__attribute__((format(printf, 1, 2)))
static void emit_note(const char *fmt, ...)
{
	va_list ap;

	if (emit_reason == NULL)
		return;

	va_start(ap, fmt);
	vsnprintf(emit_reason, VT_ERRMSG_MAX, fmt, ap);
	va_end(ap);
	errmsg_clean(emit_reason);
}

/** handle a callback error.
 * This function expects the error obj on the top of the stack. It will pop it.
 */
static int handle_error(lua_State *L,
			const char *ctx,
			const char *path,
			const char *intf,
			const char *member,
			sd_bus_error *ret_error)
{
	int ret=0;
	const char *errmsg=NULL, *message=NULL;
	char name[DBUS_NAME_MAXLEN+1] = {0};

	/* renders non-string error objects (e.g. tables with a
	 * __tostring metamethod) too, protected as that can raise. The
	 * result stays on the stack until sd_bus_error_set has copied it */
	lua_pushcfunction(L, tolstring_p);
	lua_pushvalue(L, -2);

	if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
		lua_pop(L, 1);
		lua_pushliteral(L, "error object is not convertible to a string");
	}

	errmsg = lua_tostring(L, -1);
	message = errparse(errmsg, name, sizeof(name));

	dbg("name=%s, message=%s, valid_name=%i, errmsg=%s\n",
	    name, message, sd_bus_interface_name_is_valid(name),
	    errmsg);

	/* no dbus error, just some failure */
	if (sd_bus_interface_name_is_valid(name) <= 0) {
		fprintf(stderr, "'%s' %s failed: %s (%s, %s)\n",
			member, ctx, errmsg?errmsg:"-", path, intf);

		ret = sd_bus_error_set(ret_error, SD_BUS_ERROR_FAILED, errmsg);
		goto out;
	}

	/* we have a valid dbus error name, perhaps a message */
	ret = sd_bus_error_set(ret_error, name, message);

out:
	lua_pop(L, 2);	/* error obj and its string representation */
	return ret;

}

/* create the REG_VTAB_USER_ARG tab if it doesn't exist and mark it
 * weak. This must be run during module init. */
void init_reg_vtab_user(lua_State *L)
{
	lua_newtable(L); 		/* {} push VTAB_USER_ARG table */
	lua_newtable(L); 		/* {}, {} metatable */
	lua_pushstring(L, "v"); 	/* {}, {}, "v" */
	lua_setfield(L, -2, "__mode");  /* {}, { __mode="v" } */
	lua_setmetatable(L, -2);        /* {} */
	lua_setfield(L, LUA_REGISTRYINDEX, REG_VTAB_USER_ARG);
}

/* how far the protected part of a vtable callback got */
enum vt_stage {
	VT_LOOKUP,	/* find the handler */
	VT_ARGS,	/* convert the arguments to Lua */
	VT_CALL,	/* call the handler */
	VT_REPLY,	/* create the reply */
	VT_RESULT,	/* convert the results to D-Bus */
	VT_SEND,	/* send the reply */
};

/* argument of the protected part of a vtable callback */
struct vt_ctx {
	sd_bus_slot *slot;
	const char *member;	/* method or property */
	sd_bus_message *m;	/* call, property reply or value */
	sd_bus_message *reply;	/* method reply, unref'ed by the caller */
	enum vt_stage stage;
};

/* call the protected part f of a vtable callback. returns 0 if OK,
 * otherwise the error object is on the top of the stack.
 *
 * A Lua error must not longjmp through the sd-bus frames (the event
 * loop is unusable after that), and besides the handler the
 * conversions of arguments and results can raise one too. */
static int vt_pcall(lua_State *L, lua_CFunction f, struct vt_ctx *c)
{
	c->stage = VT_LOOKUP;
	lua_pushcfunction(L, f);
	lua_pushlightuserdata(L, c);
	return lua_pcall(L, 1, 0, 0) != LUA_OK;
}

/* property get, protected part [ctx] */
static int prop_get_handler_p(lua_State *L)
{
	const char *type;
	struct vt_ctx *c = (struct vt_ctx*) lua_touserdata(L, 1);

	if (regtab_get(L, REG_SLOT_TABLE, c->slot) != LUA_TTABLE) /* slottab */
		return luaL_error(L, "object removed");

	lua_pushfstring(L, "p#%s", c->member);
	lua_rawget(L, -2);			                /* slottab, {type,get,set} */
	assert(lua_type(L, -1) == LUA_TTABLE);

	lua_rawgeti(L, -1, 1);				        /* slottab, {type,get,set}, type */
	assert(lua_type(L, -1) == LUA_TSTRING);

	/* stays alive in {type,get,set} */
	type = lua_tostring(L, -1);
	lua_pop(L, 1);						/* slottab, {type,get,set} */

	lua_rawgeti(L, -1, 2);					/* slottab, {type,get,set}, get */
	assert(lua_type(L, -1) == LUA_TFUNCTION);

	regtab_get(L, REG_VTAB_USER_ARG, c->slot);              /* slottab, {type,get,set}, get, user-arg */

	c->stage = VT_CALL;
	lua_call(L, 1, 1);

	c->stage = VT_RESULT;

	if (msg_fromlua(L, c->m, type, -1) < 0)
		return lua_error(L);

	return 0;
}

static int prop_get_handler(sd_bus *bus,
			    const char *path, const char *interface, const char *property,
			    sd_bus_message *reply, void *userdata, sd_bus_error *ret_error)
{
	int ret = 1, top;
	lua_State *L = evl_cb_state(((struct vtab_ud*) userdata)->L);
	struct vt_ctx c = {
		.slot = sd_bus_get_current_slot(bus),
		.member = property,
		.m = reply,
	};

	dbg("%s, %s, %s, slot: %p", path, interface, property, c.slot);

	top = lua_gettop(L);

	if (vt_pcall(L, prop_get_handler_p, &c)) {
		switch (c.stage) {
		case VT_LOOKUP:
			ret = object_removed(ret_error);
			break;
		case VT_CALL:
			ret = handle_error(L, "property get", path, interface, property, ret_error);
			break;
		default:
			fprintf(stderr, "property %s get: failed to convert result: %s\n",
				property, errstr(L));
			result_error(ret_error, SD_BUS_ERROR_FAILED, "property", property, errstr(L));
		}

		/* the conversion error names the property already */
		if (c.stage == VT_LOOKUP || c.stage == VT_CALL)
			emit_note("getter of property %s failed: %s: %s", property,
				  ret_error->name ? ret_error->name : "-",
				  ret_error->message ? ret_error->message : "-");
		else
			emit_note("%s", ret_error->message ? ret_error->message : "-");
	}

	lua_settop(L, top);
	return ret;
}

/* write-only properties cannot be read */
static int prop_writeonly_get_handler(sd_bus *bus,
				      const char *path, const char *interface, const char *property,
				      sd_bus_message *reply, void *userdata, sd_bus_error *ret_error)
{
	(void) bus; (void) path; (void) interface; (void) property;
	(void) reply; (void) userdata;
	return sd_bus_error_set(ret_error, SD_BUS_ERROR_NOT_SUPPORTED, "write-only property");
}

/**
 * property set, protected part [ctx]
 *
 * Note: sd-bus is very picky about the state of the message after
 * calling the getter. Make sure only the value is read and nothing
 * more.
 */
static int prop_set_handler_p(lua_State *L)
{
	int nargs;
	struct vt_ctx *c = (struct vt_ctx*) lua_touserdata(L, 1);

	if (regtab_get(L, REG_SLOT_TABLE, c->slot) != LUA_TTABLE) /* slottab */
		return luaL_error(L, "object removed");

	lua_pushfstring(L, "p#%s", c->member);

	lua_rawget(L, -2);					/* slottab, {type,get,set} */
	assert(lua_type(L, -1) == LUA_TTABLE);

	lua_rawgeti(L, -1, 3);					/* slottab, {type,get,set}, setter */
	assert(lua_type(L, -1) == LUA_TFUNCTION);

	regtab_get(L, REG_VTAB_USER_ARG, c->slot);              /* slottab, {type,get,set}, setter, user-arg */

	c->stage = VT_ARGS;
	nargs = msg_tolua(L, c->m, 0);

	if (nargs<0)
		return lua_error(L);

	c->stage = VT_CALL;
	lua_call(L, 1+nargs, 0);
	return 0;
}

static int prop_set_handler(sd_bus *bus,
			    const char *path, const char *interface, const char *property,
			    sd_bus_message *value, void *userdata, sd_bus_error *ret_error)
{
	int ret = 1, top;
	lua_State *L = evl_cb_state(((struct vtab_ud*) userdata)->L);
	struct vt_ctx c = {
		.slot = sd_bus_get_current_slot(bus),
		.member = property,
		.m = value,
	};

	dbg("%s, %s, %s, slot: %p", path, interface, property, c.slot);

	top = lua_gettop(L);

	if (vt_pcall(L, prop_set_handler_p, &c)) {
		switch (c.stage) {
		case VT_LOOKUP:
			ret = object_removed(ret_error);
			break;
		case VT_CALL:
			ret = handle_error(L, "property set", path, interface, property, ret_error);
			break;
		default:
			fprintf(stderr, "property %s set: failed to convert arg to Lua: %s\n",
				property, errstr(L));
			ret = sd_bus_error_set(ret_error, SD_BUS_ERROR_FAILED, "invalid arg");
		}
	}

	lua_settop(L, top);
	return ret;
}

/**
 * lookup the REG_VTAB[slot] table t, push t, the handler t[3] and
 * the user_vtable onto the stack. Assign the result typestring
 * t[2] if it non-nil.
 *
 * @return 0 if OK, -1 if the slot has no slottab (nothing is pushed)
 */
static int push_method(lua_State *L, sd_bus_slot *slot, const char* member, const char **result)
{
	int ret;
	dbg("getting slottab with slot %p", slot);

	if (regtab_get(L, REG_SLOT_TABLE, slot) != LUA_TTABLE) { /* slottab */
		lua_pop(L, 1);
		return -1;
	}

	lua_pushfstring(L, "m#%s", member);			/* slottab, "m#member" */
	ret = lua_rawget(L, -2);		                /* slottab, {sig,res,hdlr} */
	assert(ret == LUA_TTABLE);

	ret = lua_rawgeti(L, -1, 2);                            /* slottab, {sig,res,hdlr}, res-typestr */

	if (ret==LUA_TSTRING)
		*result = lua_tostring(L, -1);
	else
		*result = NULL;

	lua_pop(L, 1);						/* slottab, {sig,res,hdrl} */

	ret = lua_rawgeti(L, -1, 3);				/* slottab, {sig,res,hdlr}, handler */
	assert(ret == LUA_TFUNCTION);

	regtab_get(L, REG_VTAB_USER_ARG, slot);                 /* slottab, {sig,res,hdlr}, handler, user-arg */
	/* remove the slottab. the memtab stays, as it alone keeps the
	 * result typestring alive if the handler unrefs the slot */
	lua_remove(L, -4);					/* {sig,res,hdlr}, handler, user-arg */
	return 0;
}

/* method call, protected part [ctx] */
static int method_handler_p(lua_State *L)
{
	int ret, nargs;
	const char *result;
	struct vt_ctx *c = (struct vt_ctx*) lua_touserdata(L, 1);
	sd_bus_message *call = c->m;

	if (push_method(L, c->slot, c->member, &result) < 0)    /* ctx, {sig,res,hdlr}, handler, user-arg */
		return luaL_error(L, "object removed");

	c->stage = VT_ARGS;
	nargs = msg_tolua(L, call, 0);

	if (nargs<0)
		return lua_error(L);

	c->stage = VT_CALL;
	lua_call(L, 1+nargs, LUA_MULTRET);                      /* ctx, {sig,res,hdlr}, results... */

        if (!sd_bus_message_get_expect_reply(call)) {
		dbg("no reply expected");
		return 0;
	}

	c->stage = VT_REPLY;
        ret = sd_bus_message_new_method_return(call, &c->reply);

        if (ret < 0)
		return luaL_error(L, "%s", strerror(-ret));

	c->stage = VT_RESULT;

	if (result != NULL && msg_fromlua(L, c->reply, result, 3) < 0)
		return lua_error(L);

	c->stage = VT_SEND;
        ret = sd_bus_send(sd_bus_message_get_bus(call), c->reply, NULL);

	if (ret < 0)
		return luaL_error(L, "%s", strerror(-ret));

	return 0;
}

static int method_handler(sd_bus_message *call, void *userdata, sd_bus_error *ret_error)
{
	int ret = 1, top, failed;
	lua_State *L = evl_cb_state(((struct vtab_ud*) userdata)->L);
	const char *mem = sd_bus_message_get_member(call);
	struct vt_ctx c = {
		.slot = sd_bus_get_current_slot(sd_bus_message_get_bus(call)),
		.member = mem,
		.m = call,
		.reply = NULL,
	};

	top = lua_gettop(L);

	failed = vt_pcall(L, method_handler_p, &c);
	sd_bus_message_unref(c.reply);

	if (failed) {
		switch (c.stage) {
		case VT_LOOKUP:
			ret = object_removed(ret_error);
			break;
		case VT_ARGS:
			fprintf(stderr, "method %s: failed to convert arg to Lua: %s\n",
				mem, errstr(L));
			sd_bus_error_set(ret_error, SD_BUS_ERROR_FAILED, "invalid arg");
			break;
		case VT_CALL:
			ret = handle_error(L, "method",
					   sd_bus_message_get_path(call),
					   sd_bus_message_get_interface(call),
					   mem, ret_error);
			break;
		case VT_REPLY:
			fprintf(stderr, "method %s: failed to create return message: %s\n",
				mem, errstr(L));
			sd_bus_error_set(ret_error, SD_BUS_ERROR_FAILED, "failed to create return message");
			break;
		case VT_RESULT:
			fprintf(stderr, "method %s: failed to convert result: %s\n",
				mem, errstr(L));
			result_error(ret_error, SD_BUS_ERROR_INVALID_ARGS, "method", mem, errstr(L));
			break;
		case VT_SEND:
			fprintf(stderr, "method %s: sd_bus_send failed: %s\n", mem, errstr(L));
			sd_bus_error_set(ret_error, SD_BUS_ERROR_FAILED, "sending reply failed");
			break;
		}
	}

	lua_settop(L, top);
	return ret;
}

#ifdef DEBUG
static void vtable_dump(sd_bus_vtable *vt)
{
	for(sd_bus_vtable *i = vt;; i++) {
		if (i->type == _SD_BUS_VTABLE_END) {
			dbg("_SD_BUS_VTABLE_END");
			break;
		} else if (i->type == _SD_BUS_VTABLE_START) {
			dbg("_SD_BUS_VTABLE_START");
		} else if (i->type == _SD_BUS_VTABLE_METHOD) {
			dbg("method %s, sig: %s, res: %s, names: %p, handler: %p",
			    i->x.method.member,
			    i->x.method.signature, i->x.method.result,
			    i->x.method.names, i->x.method.handler);
		} else if (i->type == _SD_BUS_VTABLE_PROPERTY) {
			dbg("ro property %s, sig: %s, get: %p, set: %p",
			    i->x.property.member, i->x.property.signature,
			    i->x.property.get, i->x.property.set);
		} else if (i->type == _SD_BUS_VTABLE_WRITABLE_PROPERTY) {
			dbg("rw property %s, sig: %s, get: %p, set: %p",
			    i->x.property.member, i->x.property.signature,
			    i->x.property.get, i->x.property.set);
		} else if (i->type == _SD_BUS_VTABLE_SIGNAL) {
			dbg("signal %s, sig: %s, names: %p",
			    i->x.signal.member, i->x.signal.signature, i->x.signal.names);
		} else {
			dbg("unknown type");
		}
	}
}
#endif

static void vtable_free(sd_bus_vtable *vt)
{
	if (!vt)
		return;

	for (int i=1; vt[i].type != _SD_BUS_VTABLE_END; i++) {
		if (vt[i].type == _SD_BUS_VTABLE_METHOD) {
			free((char*)vt[i].x.method.member);
			free((char*)vt[i].x.method.signature);
			free((char*)vt[i].x.method.result);
			free((char*)vt[i].x.method.names);
		} else if (vt[i].type == _SD_BUS_VTABLE_SIGNAL) {
			free((char*)vt[i].x.signal.member);
			free((char*)vt[i].x.signal.signature);
			free((char*)vt[i].x.signal.names);
		} else if (vt[i].type == _SD_BUS_VTABLE_PROPERTY ||
			   vt[i].type == _SD_BUS_VTABLE_WRITABLE_PROPERTY) {
			free((char*)vt[i].x.property.member);
			free((char*)vt[i].x.property.signature);
		}
	}
	free(vt);
}

static void vtab_ud_destroy(void *userdata)
{
	struct vtab_ud *ud = (struct vtab_ud*) userdata;
	vtable_free(ud->vt);
	free(ud);
}

/* resize the given vtable to size i (excluding start and stop entries). */
static void vtable_resize(lua_State *L, sd_bus_vtable **vtp, int i)
{
	sd_bus_vtable *vt = realloc(*vtp, sizeof(struct sd_bus_vtable) * (i+2));

	if(!vt) {
		vtable_free(*vtp);
		luaL_error(L, "vtable allocation failed");
	}

	/* zero the new entry so that vtable_free can safely skip it
	 * if populating it fails halfway */
	if (i >= 1)
		memset(&vt[i], 0, sizeof(struct sd_bus_vtable));

	vt[0] = (sd_bus_vtable)	SD_BUS_VTABLE_START(0);
	vt[i+1] = (sd_bus_vtable) SD_BUS_VTABLE_END;
	*vtp = vt;
}

/* like lua_getfield, but expects the value to be a string of which a
 * copy is returned. The memory must be freed by the caller. In case
 * of error NULL is returned and an error is pushed on the stack.
 */
static char* lua_getstrfield(lua_State *L, int index,
			     const char* field, size_t* len, const char* member)
{
	size_t l;
	char *res;
	const char *tmp;

	dbg("%s: field: %s", member, field);

	int typ = lua_getfield(L, index, field);

	if (typ != LUA_TSTRING) {
		lua_pushfstring(L, "%s: field %s value not a string but %s",
				member, field, lua_typename(L, typ));
		dbg("%s: not a string", member);
		return NULL;
	}

	tmp = lua_tolstring(L, -1, &l);
	lua_pop(L, 1);

	dbg("%s: tolstring len: %zu, tmp: '%s'", member, l, tmp);

	/* two NULs: sd-bus reads "names", a list of NUL terminated
	 * strings, up to an empty one. the caller may give none */
	res = calloc(1, l+2);

	if (res == NULL) {
		lua_pushfstring(L, "%s: failed to alloc memory for field %s value", member, field);
		return NULL;
	}

	memcpy(res, tmp, l);

	if (len != NULL)
		*len = l;

	dbg("member: %s, res: '%s' <%p>, len: %zu", member, res, res, len!=NULL?*len:0);
	return res;
}

static int vtable_add_signal(lua_State *L, sd_bus_vtable *vt, int slotref)
{

	char *sig=NULL, *names=NULL, *member = NULL;
	int top = lua_gettop(L);

	if ((member = strdup(lua_tostring(L, 5))) == NULL) {
		lua_pushfstring(L, "failed to allocate memory for signal member");
		goto fail;
	}

	dbg("adding signal %s", member);

	if ((sig = lua_getstrfield(L, 6, "sig", NULL, member)) == NULL)
		goto fail;

	if ((names = lua_getstrfield(L, 6, "names", NULL, member)) == NULL)
		goto fail;

	*vt = (sd_bus_vtable) SD_BUS_SIGNAL_WITH_NAMES(member, sig, names, 0);

	/* populate slottab */
	lua_rawgeti(L, LUA_REGISTRYINDEX, slotref); /* slottab @ 7 */

	lua_pushfstring(L, "s#%s", member);	/* slottab key @8 */
	lua_pushstring(L, sig);			/* ptab @9 */

	lua_rawset(L, 7);                       /* slottab[p#member] = sig */
	lua_pop(L, 1);                          /* pop slottab */

	/* all ok */
	lua_settop(L, top);
	return 0;

fail:
	memset(vt, 0, sizeof(*vt));
	free(member);
	free(sig);
	free(names);
	return -1;
}

/**
 * populate a vtable entry from the property on the stack
 * expects property name at -2 and method arg table at -1
 * @return: 0 if OK, -1 otherwise and an error message at the top of the stack
 */
static int vtable_add_property(lua_State *L, sd_bus_vtable *vt, int slotref)
{
	int typ, top;
	char *type=NULL, *member=NULL;
	const char *access;

	sd_bus_property_get_t getter = NULL;
	sd_bus_property_set_t setter = NULL;
	int has_lua_getter = 0;

	top = lua_gettop(L);

	if ((member = strdup(lua_tostring(L, 5))) == NULL) {
		lua_pushfstring(L, "failed to allocate memory for property member");
		goto fail;
	}

	if ((typ = lua_getfield(L, 6, "access")) != LUA_TSTRING) {
		lua_pushfstring(L, "%s: invalid access, expected string, got %s",
				member,	lua_typename(L, typ));
		goto fail;
	}
	access = lua_tostring(L, -1);
	lua_pop(L, 1);

	if(!strcmp(access, "read")) {
		getter = prop_get_handler;
		has_lua_getter = 1;
	} else if (!strcmp(access, "write")) {
		getter = prop_writeonly_get_handler;
		setter = prop_set_handler;
	} else if (!strcmp(access, "readwrite")) {
		getter = prop_get_handler;
		setter = prop_set_handler;
		has_lua_getter = 1;
	} else {
		lua_pushfstring(L, "%s: invalid access %s", member, access);
		goto fail;
	}

	type = lua_getstrfield(L, 6, "type", NULL, member);
	if (type == NULL)
		goto fail;

	lua_rawgeti(L, LUA_REGISTRYINDEX, slotref); /* slottab @ 7 */

	lua_pushfstring(L, "p#%s", member);	/* slottab key @8 */
	lua_newtable(L);			/* ptab @9 */

	lua_pushstring(L, type);
	lua_rawseti(L, -2, 1);                   /* ptab[1] = type */

	if(has_lua_getter) {
		typ = lua_getfield(L, 6, "get");

		if (typ != LUA_TFUNCTION) {
			lua_pushfstring(L, "%s: invalid get, expected function, got %s",
					member,	lua_typename(L, typ));
			goto fail;
		}

		lua_rawseti(L, -2, 2);                   /* ptab[2] = get */
	}

	if(setter) {
		typ = lua_getfield(L, 6, "set");

		if (typ != LUA_TFUNCTION) {
			lua_pushfstring(L, "%s: invalid set, expected function, got %s",
					member,	lua_typename(L, typ));
			goto fail;
		}

		lua_rawseti(L, -2, 3);			/* ptab[3] = set */
	}

	dbg("adding property %s (%s)", member, access);

	if(!setter) {
		*vt = (sd_bus_vtable) SD_BUS_PROPERTY( member, type, getter, 0,
						       SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE);
	} else if (has_lua_getter) {
		*vt = (sd_bus_vtable) SD_BUS_WRITABLE_PROPERTY( member, type, getter, setter, 0,
								SD_BUS_VTABLE_UNPRIVILEGED |
								SD_BUS_VTABLE_PROPERTY_EMITS_CHANGE);
	} else {
		/* write-only. explicit: not part of GetAll, which calls
		 * each getter and fails as a whole if one of them does */
		*vt = (sd_bus_vtable) SD_BUS_WRITABLE_PROPERTY( member, type, getter, setter, 0,
								SD_BUS_VTABLE_UNPRIVILEGED |
								SD_BUS_VTABLE_PROPERTY_EXPLICIT);
	}

	/* populate slottab */
	lua_rawset(L, 7);                           /* slottab[p#member] = ptab */
	lua_pop(L, 1);                              /* pop slottab */

	/* all ok */
	lua_settop(L, top);
	return 0;
fail:
	memset(vt, 0, sizeof(*vt));
	free(member);
	free(type);
	return -1;
}

/**
 * populate a vtable entry from the method on the stack
 * expects method name at -2 and method arg table at -1
 * @return: 0 if OK, -1 otherwise and an error message at the top of the stack
 */
static int vtable_add_method(lua_State *L, sd_bus_vtable *vt, int slotref)
{
	int typ;
	char *member=NULL, *sig=NULL, *res=NULL, *names=NULL;

	if ((member = strdup(lua_tostring(L, 5))) == NULL) {
		lua_pushfstring(L, "failed to allocate memory for method member");
		goto fail;
	}

	dbg("adding method %s", member);

	if ((sig = lua_getstrfield(L, 6, "sig", NULL, member)) == NULL)
		goto fail;

	if ((res = lua_getstrfield(L, 6, "res", NULL, member)) == NULL)
		goto fail;

	if ((names = lua_getstrfield(L, 6, "names", NULL, member)) == NULL)
		goto fail;

	*vt = (sd_bus_vtable) SD_BUS_METHOD(member, sig, res, method_handler, SD_BUS_VTABLE_UNPRIVILEGED);
	vt->x.method.names = names;

	/* store information in slottab */
	lua_rawgeti(L, LUA_REGISTRYINDEX, slotref); /* slottab @ 7 */
	lua_pushfstring(L, "m#%s", member);         /* @ 8 */

	lua_newtable(L);                            /* mtab @ 9 */
	lua_pushstring(L, sig);                     /* sig @ 10  */
	lua_rawseti(L, -2, 1);                      /* mtab[1] = sig */

	lua_pushstring(L, res);
	lua_rawseti(L, -2, 2);                      /* mtab[2] = res */

	typ = lua_getfield(L, 6, "handler");

	if (typ != LUA_TFUNCTION) {
		dbg("method %s: invalid handler, expected function, got %s",
		    member, lua_typename(L, typ));
		lua_pushfstring(L, "method %s: invalid handler, expected function, got %s",
				member, lua_typename(L, typ));
		goto fail;
	}
	lua_rawseti(L, -2, 3);                      /* mtab[3] = handler */
	lua_rawset(L, 7);                           /* slottab[m#member] = mtab */
	lua_pop(L, 1);                              /* pop slottab */

	return 0;

fail:
	/* the entry may already reference the strings freed below;
	 * zero it to prevent vtable_free from double-freeing them */
	memset(vt, 0, sizeof(*vt));
	free(member);
	free(names);
	free(sig);
	free(res);
	return -1;
}

/* create and populate a vtable from the equivalent Lua table at the
 * index idx of the stack. */
int lsdbus_add_object_vtable(lua_State *L)
{
	int ret, slotref;
	sd_bus_slot *slot;
	struct vtab_ud *ud;
	const char *interface, *path;

	sd_bus *b = lua_checksdbus(L, 1);
	path = luaL_checkpath (L, 2);
	luaL_checktype (L, 3, LUA_TTABLE);

	/* the fields of the vtable are expected from index 4 on */
	lua_settop(L, 3);

	/* initialize vtable */
	size_t vt_len = 0;
	struct sd_bus_vtable *vt = NULL;
	vtable_resize(L, &vt, vt_len);

	/* eventually the data belonging to this vtable will be stored
	 * in the REG_SLOT_TABLE. Until we get a slot ptr, we store it
	 * under the a ref in the registry */

	lua_newtable(L);
	slotref = luaL_ref(L, LUA_REGISTRYINDEX);

	/* methods */
	ret = lua_getfield(L, 3, "methods");

	if (ret == LUA_TNIL) {
		goto do_props;
	} else if (ret != LUA_TTABLE) {
		lua_pushfstring(L, "methods: expected table but got %s", lua_typename(L, ret));
		goto fail;
	}

	lua_pushnil(L);
	while (lua_next(L, 4) != 0) {
		/* lua_tostring on another key yields NULL, or converts
		 * a number in place, which breaks lua_next */
		if (lua_type(L, -2) != LUA_TSTRING) {
			lua_pushfstring(L, "method name: expected string but got %s",
					luaL_typename(L, -2));
			goto fail;
		}
		if(lua_type(L, -1) != LUA_TTABLE) {
			lua_pushfstring(L, "method %s: expected table but got %s",
					lua_tostring(L, -2), luaL_typename(L, -1));
			goto fail;
		}
		vtable_resize(L, &vt, ++vt_len);
		if (vtable_add_method(L, &vt[vt_len], slotref) != 0)
			goto fail;

		lua_pop(L, 1); /* pop method table */
	}

do_props:
	lua_pop(L, 1); /* pop methods table */

	/* properties */
	ret = lua_getfield(L, 3, "properties");

	if (ret == LUA_TNIL) {
		goto do_sigs;
	} else if (ret != LUA_TTABLE) {
		lua_pushfstring(L, "properties: expected table but got %s", lua_typename(L, ret));
		goto fail;
	}

	lua_pushnil(L);
	while (lua_next(L, 4) != 0) {
		/* lua_tostring on another key yields NULL, or converts
		 * a number in place, which breaks lua_next */
		if (lua_type(L, -2) != LUA_TSTRING) {
			lua_pushfstring(L, "property name: expected string but got %s",
					luaL_typename(L, -2));
			goto fail;
		}

		if(lua_type(L, -1) != LUA_TTABLE) {
			lua_pushfstring(L, "properties %s: expected table but got %s",
					lua_tostring(L, -2), luaL_typename(L, -1));
			goto fail;
		}

		vtable_resize(L, &vt, ++vt_len);
		if (vtable_add_property(L, &vt[vt_len], slotref) != 0)
			goto fail;
		lua_pop(L, 1); /* pop property table */
	}

do_sigs:
	lua_pop(L, 1); /* pop properties table */
	dbg("top: %i", lua_gettop(L));

	/* signals */
	ret = lua_getfield(L, 3, "signals");

	if (ret == LUA_TNIL) {
		goto reg_vtab;
	} else if (ret != LUA_TTABLE) {
		lua_pushfstring(L, "signals: expected table but got %s", lua_typename(L, ret));
		goto fail;
	}

	lua_pushnil(L);
	while (lua_next(L, 4) != 0) {
		/* lua_tostring on another key yields NULL, or converts
		 * a number in place, which breaks lua_next */
		if (lua_type(L, -2) != LUA_TSTRING) {
			lua_pushfstring(L, "signal name: expected string but got %s",
					luaL_typename(L, -2));
			goto fail;
		}

		if(lua_type(L, -1) != LUA_TTABLE) {
			lua_pushfstring(L, "signals %s: expected table but got %s",
					lua_tostring(L, -2), luaL_typename(L, -1));
			goto fail;
		}

		vtable_resize(L, &vt, ++vt_len);
		if (vtable_add_signal(L, &vt[vt_len], slotref) != 0)
			goto fail;
		lua_pop(L, 1); /* pop signal table */
	}


reg_vtab:
	lua_pop(L, 1); /* signals table */

	/* interface name */
	ret = lua_getfield(L, 3, "name");

	if (ret != LUA_TSTRING) {
		lua_pushfstring(L, "name: expected (interface) string but got %s", lua_typename(L, ret));
		goto fail;
	}

	interface = lua_tostring(L, -1);

	if (sd_bus_interface_name_is_valid(interface) <= 0) {
		lua_pushfstring(L, "invalid interface %s", interface);
		goto fail;
	}

#ifdef DEBUG
	dbg("adding obj vtab: <%p> path: %s, intf: %s", vt, path, interface);
	dbg("------- vtable_dump -------");
	vtable_dump(vt);
	dbg("------- vtable_dump end ------- ");
#endif

	ud = malloc(sizeof(*ud));

	if (ud == NULL) {
		lua_pushliteral(L, "failed to allocate vtable userdata");
		goto fail;
	}

	ud->L = evl_cb_userdata(L);
	ud->vt = vt;

	ret = sd_bus_add_object_vtable(b, &slot, path, interface, vt, ud);

	if (ret < 0) {
		free(ud);
		lua_pushfstring(L, "failed to add vtable: %s", strerror(-ret));
		goto fail;
	}

	/* from here on the slot owns ud and vt */
	sd_bus_slot_set_destroy_callback(slot, vtab_ud_destroy);

	dbg("sd_bus_add_object_vtable slot <%p>", slot);

	lua_pop(L, 1); /* interface */

	/* move the slottab from the registry to REG_SLOT_TABLE[slot] */
	lua_rawgeti(L, LUA_REGISTRYINDEX, slotref);

	/* save user arg (to be passed to hooks) */
	regtab_store(L, REG_VTAB_USER_ARG, slot, 3);

	regtab_store(L, REG_SLOT_TABLE, slot, -1);
	luaL_unref(L, LUA_REGISTRYINDEX, slotref);

	lsdbus_slot_push(L, slot, LSDBUS_SLOT_TYPE_VTAB);

	/* REG_VTAB_USER_ARG is weak, as the user arg may refer to the
	 * slot (lsdbus.server does). the slot keeps it alive instead */
	lua_pushvalue(L, 3);
	lua_setuservalue(L, -2);
	return 1;
fail:
	luaL_unref(L, LUA_REGISTRYINDEX, slotref);
	vtable_free(vt);
	return lua_error(L);
}

int lsdbus_emit_prop_changed(lua_State *L)
{
	int ret;
	lua_State *prev;
	char reason[VT_ERRMSG_MAX], *prev_reason;
	int nprops = lua_gettop(L) - 3;
	sd_bus *b = lua_checksdbus(L, 1);
	const char *path = luaL_checkpath(L, 2);
	const char *intf = luaL_checkintf(L, 3);
	const char* props[nprops+1];

	for (int i=0; i<nprops; i++)
		props[i] = luaL_checkstring (L, i+4);

	props[nprops] = NULL;

	/* calls the getters of the properties. a getter can emit too,
	 * hence the reason is per call */
	prev = evl_L;
	evl_L = L;
	prev_reason = emit_reason;
	emit_reason = reason;
	reason[0] = '\0';
	ret = sd_bus_emit_properties_changed_strv(b, path, intf, (char**) props);
	emit_reason = prev_reason;
	evl_L = prev;

	if (ret < 0)
		luaL_error(L, "emit_properties_changed failed: %s",
			   reason[0] ? reason : strerror(-ret));

	return 0;
}

int lsdbus_emit_signal(lua_State *L)
{
	int ret;

	sd_bus_message *message = NULL;
	sd_bus *b = lua_checksdbus(L, 1);
	const char *path = luaL_checkpath (L, 2);
	const char *intf = luaL_checkintf (L, 3);
	const char *member = luaL_checkmember (L, 4);
	const char *sig = luaL_optstring (L, 5, NULL);

	ret = sd_bus_message_new_signal(b, &message, path, intf, member);
	if (ret < 0)
		goto out;

	if (sig) {
		ret = msg_fromlua_pcall(L, message, sig, 6);

		if (ret < 0) {
			/* error pushed by msg_fromlua_pcall */
			sd_bus_message_unref(message);
			return lua_error(L);
		}
	}

	ret = sd_bus_send(b, message, NULL);

out:
	sd_bus_message_unref(message);

	if (ret < 0)
		luaL_error(L, "emit_signal %s failed: %s", member, strerror(-ret));

	return 0;
}

int lsdbus_context(lua_State *L)
{
	const char *dest, *path, *intf, *member, *sender;

	sd_bus *b = lua_checksdbus(L, 1);
	sd_bus_message* m = sd_bus_get_current_message(b);

	intf = sd_bus_message_get_interface(m);
	path = sd_bus_message_get_path(m);
	member = sd_bus_message_get_member(m);
	sender = sd_bus_message_get_sender(m);
	dest = sd_bus_message_get_destination(m);

	lua_newtable(L);

	lua_pushstring(L, intf);
	lua_setfield(L, -2, "interface");

	lua_pushstring(L, path);
	lua_setfield(L, -2, "path");

	lua_pushstring(L, member);
	lua_setfield(L, -2, "member");

	lua_pushstring(L, sender);
	lua_setfield(L, -2, "sender");

	lua_pushstring(L, dest);
	lua_setfield(L, -2, "destination");

	return 1;
}

int lsdbus_credentials(lua_State *L)
{
	uid_t euid;
	pid_t pid;
	const char *unique_name;

	sd_bus *b = lua_checksdbus(L, 1);
	sd_bus_message* m = sd_bus_get_current_message(b);
	__attribute__((cleanup(sd_bus_creds_unrefp))) sd_bus_creds *creds = NULL;
	int ret = sd_bus_query_sender_creds(m, _SD_BUS_CREDS_ALL, &creds);

	if(ret < 0)
		luaL_error(L, "failed to get credentials: %s", strerror(-ret));

	lua_newtable(L);

	if(sd_bus_creds_get_euid(creds, &euid) >= 0) {
		lua_pushinteger(L, (lua_Integer)euid);
		lua_setfield(L, -2, "euid");
	}

	if(sd_bus_creds_get_pid(creds, &pid) >= 0) {
		lua_pushinteger(L, (lua_Integer)pid);
		lua_setfield(L, -2, "pid");
	}

	if(sd_bus_creds_get_unique_name(creds, &unique_name) >= 0) {
		lua_pushstring(L, unique_name);
		lua_setfield(L, -2, "unique_name");
	}

	return 1;
}

int lsdbus_negotiate_credentials(lua_State *L)
{
	int ret;
	sd_bus *b = lua_checksdbus(L, 1);

	ret = sd_bus_negotiate_creds(b, 1, _SD_BUS_CREDS_ALL);
	if(ret < 0)
		luaL_error(L, "negotiate_creds failed: %s", strerror(-ret));

	return 0;
}

int lsdbus_slot_push(lua_State *L, sd_bus_slot *slot, uint32_t flags)
{
	struct lsdbus_slot *s = (struct lsdbus_slot*) lua_newuserdata(L, sizeof(struct lsdbus_slot));
	s->slot = slot;
	s->flags = flags;
	luaL_setmetatable(L, SLOT_MT);
	dbg("slot_push: <%p, %p>, type:0x%x (sz: %lu)",
	    s, s->slot, (s->flags & LSDBUS_SLOT_TYPE_MASK), sizeof(struct lsdbus_slot));
	return 1;
}

int lsdbus_slot_gc(lua_State *L)
{
	struct lsdbus_slot *s = (struct lsdbus_slot*) luaL_checkudata(L, 1, SLOT_MT);

	uint8_t type = s->flags & LSDBUS_SLOT_TYPE_MASK;

	dbg("slot_gc: <%p, %p>, type:0x%x", s, s->slot, type);

	switch(type) {
	case LSDBUS_SLOT_TYPE_VTAB:
	case LSDBUS_SLOT_TYPE_ASYNC:
	case LSDBUS_SLOT_TYPE_MATCH:
		regtab_clear(L, REG_SLOT_TABLE, s->slot);
		sd_bus_slot_unref(s->slot);
		s->slot = NULL;
		break;
	default:
		dbg("invalid slot type (flags 0x%x)", s->flags);
	}

	return 0;
}

/* for debugging only */
int lsdbus_rawslot(lua_State *L)
{
	struct lsdbus_slot *s = (struct lsdbus_slot*) luaL_checkudata(L, 1, SLOT_MT);
	lua_pushlightuserdata(L, s->slot);
	return 1;
}

int lsdbus_slot_unref(lua_State *L)
{
	struct lsdbus_slot *s = (struct lsdbus_slot*) luaL_checkudata(L, 1, SLOT_MT);
	uint8_t type = s->flags & LSDBUS_SLOT_TYPE_MASK;

	dbg("slot_unref: <%p, %p>, type:0x%x", s, s->slot, type);

	switch(type) {
	case LSDBUS_SLOT_TYPE_VTAB:
	case LSDBUS_SLOT_TYPE_ASYNC:
	case LSDBUS_SLOT_TYPE_MATCH:
		regtab_clear(L,	REG_SLOT_TABLE, s->slot);
		regtab_clear(L,	REG_ASYNC_TABLE, s->slot);
		sd_bus_slot_unref(s->slot);
		s->slot = NULL;
		break;
	default:
		dbg("invalid slot type (flags 0x%x)", s->flags);
	}

	/* invalidate the slot object, this will "deactivate" it for
	 * the user but also prevent it being gc'ed again */
	lua_pushnil(L);
	lua_setmetatable(L, 1);
	return 0;
}

const char* slot_flags_tostr(int32_t flags)
{
	uint8_t t = flags & LSDBUS_SLOT_TYPE_MASK;

	switch(t) {
	case LSDBUS_SLOT_TYPE_VTAB: return "vtab";
	case LSDBUS_SLOT_TYPE_MATCH: return "match";
	case LSDBUS_SLOT_TYPE_ASYNC: return "async";
	}
	return "unknown";
}

int lsdbus_slot_tostring(lua_State *L)
{
	struct lsdbus_slot *s = (struct lsdbus_slot*) luaL_checkudata(L, 1, SLOT_MT);
	lua_pushfstring(L, "slot <%p> [%s]", s->slot, slot_flags_tostr(s->flags));
	return 1;
}


const luaL_Reg lsdbus_slot_m [] = {
	{ "unref", lsdbus_slot_unref },
	{ "rawslot", lsdbus_rawslot },
	{ "__tostring", lsdbus_slot_tostring },
	{ "__gc", lsdbus_slot_gc },
#if LUA_VERSION_NUM >= 504
	{ "__close", lsdbus_slot_unref },
#endif
	{ NULL, NULL }
};
