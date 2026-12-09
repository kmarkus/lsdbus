/*
 * sd_event based event loop
 */

#include "lsdbus.h"
#include "lua.h"
#include "string.h"
#include <stdlib.h>

__thread lua_State *evl_L = NULL;

/* userdata for a callback registered from L: the state to fall back
 * to if it is dispatched from elsewhere (e.g. a loop of another user
 * of a shared default bus). The main thread, which unlike L can not
 * be collected; Lua 5.1 and LuaJIT have no way to get at it. */
void* evl_cb_userdata(lua_State *L)
{
#if LUA_VERSION_NUM >= 502
	lua_State *mainL;

	lua_rawgeti(L, LUA_REGISTRYINDEX, LUA_RIDX_MAINTHREAD);
	mainL = lua_tothread(L, -1);
	lua_pop(L, 1);
	return mainL;
#else
	return L;
#endif
}

/* the state to run a callback on */
lua_State* evl_cb_state(void *userdata)
{
	if (evl_L == NULL)
		return (lua_State*) userdata;

#if LUA_VERSION_NUM >= 502
	/* dispatched from the loop of another Lua state, with which
	 * this one shares a default bus */
	if (evl_cb_userdata(evl_L) != userdata)
		return (lua_State*) userdata;
#endif

	return evl_L;
}

static int evsrc_tostring(lua_State *L)
{
	int ret, enabled;
	const char *desc;

	sd_event_source *evsrc = *((sd_event_source**) luaL_checkudata(L, -1, EVSRC_MT));


	ret = sd_event_source_get_enabled(evsrc, &enabled);
	if (ret<0)
		luaL_error(L, "event_source_get_enabled failed: %s", strerror(-ret));

	ret = sd_event_source_get_description(evsrc, &desc);
	lua_pushfstring(L, "event_source [%s, %s] %p", (ret<0)?"unknown":desc, (enabled==-1?"oneshot":(enabled==1?"enabled":"disabled")), evsrc);
	return 1;
}

static int evsrc_set_enabled(lua_State *L)
{
	int ret, enabled;

	sd_event_source *evsrc = *((sd_event_source**) luaL_checkudata(L, -2, EVSRC_MT));
	enabled = luaL_checkinteger(L, -1);

	ret = sd_event_source_set_enabled(evsrc, enabled);

	if (ret<0)
		luaL_error(L, "event_source_set_enabled failed: %s", strerror(-ret));

	return 0;
}

static int evsrc_get_enabled(lua_State *L)
{
	int ret, enabled;

	sd_event_source *evsrc = *((sd_event_source**) luaL_checkudata(L, -1, EVSRC_MT));

	ret = sd_event_source_get_enabled(evsrc, &enabled);

	if (ret<0)
		luaL_error(L, "event_source_get_enabled failed: %s", strerror(-ret));

	lua_pushinteger(L, enabled);
	return 1;
}

/* the signals blocked for event sources (the mask is per thread):
 * number of sources, and if the signal was blocked before the first.
 * It may be in use by another source, also of another bus, or have
 * been blocked by the application. */
static __thread struct {
	unsigned int cnt;
	int was_blocked;
} sigref[NSIG];

/* block sig for an event source. returns 0 or -errno */
static int sig_block(int sig)
{
	sigset_t ss, old;

	if (sig <= 0 || sig >= NSIG)
		return -EINVAL;

	if (sigref[sig].cnt == 0) {
		if (sigemptyset(&ss) < 0 || sigaddset(&ss, sig) < 0 ||
		    sigprocmask(SIG_BLOCK, &ss, &old) < 0)
			return -errno;

		sigref[sig].was_blocked = sigismember(&old, sig) == 1;
	}

	sigref[sig].cnt++;
	return 0;
}

/* undo sig_block */
static void sig_unblock(int sig)
{
	sigset_t ss;

	if (sig <= 0 || sig >= NSIG || sigref[sig].cnt == 0)
		return;

	if (--sigref[sig].cnt > 0 || sigref[sig].was_blocked)
		return;

	sigemptyset(&ss);
	sigaddset(&ss, sig);
	sigprocmask(SIG_UNBLOCK, &ss, NULL);
}

static void evsrc_destroy(lua_State *L, sd_event_source *evsrc)
{
	pid_t pid;
	int sig = sd_event_source_get_signal(evsrc);

	if (sig > 0)
		sig_unblock(sig);
	else if (sd_event_source_get_child_pid(evsrc, &pid) >= 0)
		sig_unblock(SIGCHLD);

	regtab_clear(L, REG_EVSRC_TABLE, evsrc);
	sd_event_source_unref(evsrc);
}

static int evsrc_gc(lua_State *L)
{
	sd_event_source **evsrc_ptr = (sd_event_source**) luaL_checkudata(L, 1, EVSRC_MT);
	if (*evsrc_ptr) {
		evsrc_destroy(L, *evsrc_ptr);
		*evsrc_ptr = NULL;
	}
	return 0;
}

static int evsrc_unref(lua_State *L)
{
	sd_event_source **evsrc_ptr = (sd_event_source**) luaL_checkudata(L, 1, EVSRC_MT);
	if (*evsrc_ptr) {
		evsrc_destroy(L, *evsrc_ptr);
		*evsrc_ptr = NULL;
	}
	lua_pushnil(L);
	lua_setmetatable(L, 1);
	return 0;
}

const luaL_Reg lsdbus_evsrc_m [] = {
	{ "set_enabled", evsrc_set_enabled },
	{ "get_enabled", evsrc_get_enabled },
	{ "unref", evsrc_unref },
	{ "__tostring", evsrc_tostring },
	{ "__gc", evsrc_gc },
#if LUA_VERSION_NUM >= 504
	{ "__close", evsrc_unref },
#endif
	{ NULL, NULL }
};


static int evl_disconnected(sd_bus_message *m, void *userdata, sd_bus_error *ret_error)
{
	struct lsdbus_bus *lsdbus = (struct lsdbus_bus*) userdata;
	(void)ret_error;

	/* sd-bus rejects this interface on incoming messages, so only
	 * its own synthetic signal gets here */
	if (!sd_bus_message_is_signal(m, "org.freedesktop.DBus.Local", "Disconnected"))
		return 0;

	lsdbus->flags |= LSDBUS_BUS_DISCONNECTED;

	/* a lost connection can not be reopened: end the loop. not via
	 * sd_bus_set_exit_on_disconnect: libsystemd without b5d4862707
	 * (v256, v255.4) calls exit() instead */
	sd_event_exit(lsdbus->loop, EXIT_FAILURE);
	return 0;
}

/* sd-bus dispatches this local signal when the connection is lost.
 * the bus is then closed, but it also is when the loop exits
 * (sd_bus_set_close_on_exit), so the state can not tell.
 * a filter, not a match: a match callback returning non-zero ends
 * the match dispatch and would hide the signal from us. */
static void evl_watch_disconnect(lua_State *L, struct lsdbus_bus *lsdbus)
{
	int ret = sd_bus_add_filter(lsdbus->b, &lsdbus->disc_slot,
				    evl_disconnected, lsdbus);
	if (ret<0)
		luaL_error(L, "failed to watch for disconnect: %s", strerror(-ret));
}

/**
 * evl_get: return event loop (and create if it doesn't exist)
 */
sd_event* evl_get(lua_State *L, struct lsdbus_bus *lsdbus)
{
	int ret;
	sd_event *loop;

	/* sd_bus_close() on disconnect detaches the bus, so keep using
	 * the loop it was attached to instead of creating a new one */
	if (lsdbus->loop)
		return lsdbus->loop;

	/* closed (not closing): Disconnected was dispatched before this
	 * object watched for it, a new loop would never see it */
	if (sd_bus_get_events(lsdbus->b) == -ENOTCONN)
		luaL_error(L, "%s|bus is closed", SD_BUS_ERROR_DISCONNECTED);

	/* default buses are shared: another lsdbus object may have
	 * attached it already */
	loop = sd_bus_get_event(lsdbus->b);

	if (loop) {
		lsdbus->loop = sd_event_ref(loop);
		evl_watch_disconnect(L, lsdbus);
		return loop;
	}

	ret = sd_event_new(&loop);

	if (ret<0)
		luaL_error(L, "failed to create sd_event_loop: %s", strerror(-ret));

	ret = sd_bus_attach_event(lsdbus->b, loop, SD_EVENT_PRIORITY_NORMAL);

	if (ret<0) {
		sd_event_unref(loop);
		luaL_error(L, "failed to attach bus to event loop: %s", strerror(-ret));
	}

	lsdbus->loop = loop;
	evl_watch_disconnect(L, lsdbus);

	return loop;
}

void evl_cleanup(struct lsdbus_bus *lsdbus)
{
	if (lsdbus->loop == NULL)
		return;

	if (sd_bus_get_event(lsdbus->b) == lsdbus->loop) {
		int ret = sd_bus_detach_event(lsdbus->b);
		assert(ret >= 0);
		(void)ret;
	}

	lsdbus->loop = sd_event_unref(lsdbus->loop);
}

/* raise if the bus connection is lost. the loop then returns the
 * exit code set by evl_disconnected. */
static void evl_check_disconnect(lua_State *L, struct lsdbus_bus *lsdbus)
{
	if (lsdbus->flags & LSDBUS_BUS_DISCONNECTED)
		luaL_error(L, "%s|bus connection lost", SD_BUS_ERROR_DISCONNECTED);
}

/* a finished loop can not run again, and exiting it closed the bus */
static void evl_check_finished(lua_State *L, struct lsdbus_bus *lsdbus, sd_event *loop)
{
	evl_check_disconnect(L, lsdbus);

	if (sd_event_get_state(loop) == SD_EVENT_FINISHED)
		luaL_error(L, "event loop has exited (bus closed)");
}

int evl_loop(lua_State *L)
{
	int ret;
	lua_State *prev;
	struct lsdbus_bus *lsdbus = lua_checklsdbus(L, 1);
	sd_event *loop = evl_get(L, lsdbus);

	evl_check_finished(L, lsdbus, loop);

	/* not restored if a Lua error escapes the dispatch. the
	 * callbacks are protected: only out of memory can do that */
	prev = evl_L;
	evl_L = L;
	ret = sd_event_loop(loop);
	evl_L = prev;

	evl_check_disconnect(L, lsdbus);

	if(ret<0)
		luaL_error(L, "sd_event_loop exited with error %s", strerror(-ret));

	return 0;
}

int evl_run(lua_State *L)
{
	int ret;
	uint64_t usec;
	lua_State *prev;

	struct lsdbus_bus *lsdbus = lua_checklsdbus(L, 1);
	sd_event *loop = evl_get(L, lsdbus);

	usec = lua_isnoneornil(L, 2) ? 0 : lsdbus_checkusec(L, 2);

	evl_check_finished(L, lsdbus, loop);

	prev = evl_L;
	evl_L = L;
	ret = sd_event_run(loop, usec);
	evl_L = prev;

	evl_check_disconnect(L, lsdbus);

	if(ret<0)
		luaL_error(L, "sd_event_run exited with error %s", strerror(-ret));

	lua_pushinteger(L, ret);

	return 1;
}

int evl_get_fd(lua_State *L)
{
	sd_event *loop = evl_get(L, lua_checklsdbus(L, 1));
	lua_pushinteger(L, sd_event_get_fd(loop));
	return 1;
}

/* call sd_event_exit */
int evl_exit(lua_State *L)
{
	int ret, code;
	sd_event *loop;
	struct lsdbus_bus *lsdbus = lua_checklsdbus(L, 1);

	code = luaL_optinteger(L, 2, 0);

	/* a shared default bus may have been attached by another object */
	loop = lsdbus->loop ? lsdbus->loop : sd_bus_get_event(lsdbus->b);

	if (loop == NULL)
		luaL_error(L, "failed to exit loop: bus not attached");

	ret = sd_event_exit(loop, code);

	if (ret<0)
		luaL_error(L, "sd_event_exit failed: %s", strerror(-ret));

	return 0;
}

static int evl_sig_callback(sd_event_source *s, const struct signalfd_siginfo *si, void *userdata)
{
	int ret;
	(void) si;
	int sig, top;
	sig = sd_event_source_get_signal(s);
	lua_State *L = evl_cb_state(userdata);
	top  = lua_gettop(L);

	dbg("received signal %d", sd_event_source_get_signal(s));

	regtab_get(L, REG_EVSRC_TABLE, s);
	lua_pushvalue(L, 1);		/* bus */
	lua_pushinteger(L, sig);	/* signal */

	ret = lua_pcall(L, 2, 0, 0);

	if (ret != LUA_OK) {
		const char *err = lua_tolstring(L, -1, NULL);
		fprintf(stderr, "error in signal callback: %s\n", err?err:"-");
	}

	lua_settop(L, top);
	return 0;
}


int evl_add_signal(lua_State *L)
{
	int ret, sig;
	sd_event_source *source, **sourcep;

	sig = luaL_checkinteger(L, 2);
	luaL_checktype(L, 3, LUA_TFUNCTION);

	sd_event *loop = evl_get(L, lua_checklsdbus(L, 1));

	dbg("adding signal %d", sig);

	ret = sig_block(sig);

	if (ret<0)
		luaL_error(L, "blocking signal %d failed: %s", sig, strerror(-ret));

	ret = sd_event_add_signal(loop, &source, sig, evl_sig_callback, evl_cb_userdata(L));

	if (ret<0) {
		sig_unblock(sig);
		luaL_error(L, "adding signal failed: %s", strerror(-ret));
	}

	regtab_store(L,	REG_EVSRC_TABLE, source, 3);

	sourcep = (sd_event_source**) lua_newuserdata(L, sizeof(sd_event_source*));
	*sourcep = source;

	luaL_setmetatable(L, EVSRC_MT);
	sd_event_source_set_description(source, "unix_signal");

	return 1;
}

static int timer_callback(sd_event_source *evsrc, uint64_t usec, void* userdata)
{
	int ret, top;
	uint64_t period, now;
	sd_event *loop;

	lua_State *L = evl_cb_state(userdata);

	top = lua_gettop(L);

	regtab_get(L, REG_EVSRC_TABLE, evsrc);

	lua_rawgeti(L, -1, 2);
	if (!lsdbus_toint64(L, -1, &period))
		period = 0;
	lua_pop(L, 1);

	lua_rawgeti(L, -1, 1);
	lua_pushvalue(L, 1);		/* bus */
	lsdbus_push_uint64(L, usec);	/* usec */
	ret = lua_pcall(L, 2, 0, 0);

	if (ret != LUA_OK) {
		const char *err = lua_tolstring(L, -1, NULL);
		fprintf(stderr, "error in periodic callback: %s\n", err?err:"-");
	}

	/* the callback may have unref'd its own event source, in which
	 * case it is detached from the loop and must not be rearmed.
	 * detect this via the regtab entry that unref clears. */
	if (regtab_get(L, REG_EVSRC_TABLE, evsrc) == LUA_TNIL) {
		lua_settop(L, top);
		return 0;
	}
	lua_pop(L, 1);

	/* rearm */
	loop = sd_event_source_get_event(evsrc);

	ret = sd_event_now(loop, CLOCK_MONOTONIC, &now);

	if (ret<0) {
		/* must not raise a Lua error here (it would longjmp
		 * through the sd-event C frames); also don't return an
		 * error, as that propagates out of the event loop and
		 * terminates it. log and keep the loop running. */
		fprintf(stderr, "timer_callback: failed to retrieve now: %s\n",
			strerror(-ret));
		lua_settop(L, top);
		return 0;
	}

	/* compute next trigger time, since the event source may have
	 * been disabled. without a loop: many periods can have passed */
	if (period > 0 && usec <= now)
		usec += ((now - usec) / period + 1) * period;

	sd_event_source_set_time(evsrc, usec);

	lua_settop(L, top);
	return 0;
}

int evl_add_periodic(lua_State *L)
{
	int ret, enabled = SD_EVENT_ON;
	uint64_t now, usec, accuracy;
	sd_event_source *evsrc, **evsrcp;

	if (lua_gettop(L) > 5) {
		luaL_error(L, "too many arguments");
	}

	uint64_t period = lsdbus_checkuint64(L, 2);
	luaL_argcheck(L, period > 0, 2, "period must be > 0");
	usec = period;
	accuracy = lsdbus_optuint64(L, 3, 0);
	luaL_checktype(L, 4, LUA_TFUNCTION);

	if (!lua_isnoneornil(L, 5))
		enabled = lua_toboolean(L, 5) ? SD_EVENT_ON : SD_EVENT_OFF;

	/* drop the enabled arg (if any), the stack is used further down */
	lua_settop(L, 4);

	sd_event *loop = evl_get(L, lua_checklsdbus(L, 1));

	if(!loop)
		luaL_error(L, "bus has no loop");

	ret = sd_event_now(loop, CLOCK_MONOTONIC, &now);

	if(ret<0)
		luaL_error(L, "failed get current time: %s", strerror(-ret));

	ret = sd_event_add_time(
		loop, &evsrc, CLOCK_MONOTONIC, now+usec, accuracy, timer_callback, evl_cb_userdata(L));

	if(ret<0)
		luaL_error(L, "failed add monotonic time source: %s", strerror(-ret));

	ret = sd_event_source_set_enabled(evsrc, enabled);
	if(ret<0)
		luaL_error(L, "failed to set event mode: %s", strerror(-ret));

	lua_newtable(L);
	lua_pushvalue(L, 4);
	lua_rawseti(L, 5, 1);
	lsdbus_push_uint64(L, usec);
	lua_rawseti(L, 5, 2);

	regtab_store(L,	REG_EVSRC_TABLE, evsrc, -1);

	evsrcp = (sd_event_source**) lua_newuserdata(L, sizeof(sd_event_source*));
	*evsrcp = evsrc;

	luaL_setmetatable(L, EVSRC_MT);
	sd_event_source_set_description(evsrc, "periodic");

	return 1;
}

/* io */
static int evl_io_callback(sd_event_source *s, int fd, uint32_t revents, void *userdata)
{
	int ret, top;
	lua_State *L = evl_cb_state(userdata);

	top  = lua_gettop(L);
	dbg("received io event %i on fd %i", revents, fd);
	regtab_get(L, REG_EVSRC_TABLE, s);

	lua_pushvalue(L, 1);	/* bus */
	lua_pushinteger(L, fd);
	lua_pushinteger(L, revents);

	ret = lua_pcall(L, 3, 0, 0);

	if (ret != LUA_OK) {
		const char *err = lua_tolstring(L, -1, NULL);
		fprintf(stderr, "error in io callback: %s\n", err?err:"-");
	}

	lua_settop(L, top);
	return 0;
}

int evl_add_io(lua_State *L)
{
	int fd, ret;
	uint32_t events;
	sd_event_source *source, **sourcep;

	fd = luaL_checkinteger(L, 2);
	events = luaL_checkinteger(L, 3);
	luaL_checktype(L, 4, LUA_TFUNCTION);

	sd_event *loop = evl_get(L, lua_checklsdbus(L, 1));

	ret = sd_event_add_io(loop, &source, fd, events, evl_io_callback, evl_cb_userdata(L));

	if (ret<0)
		luaL_error(L, "adding io event src failed: %s", strerror(-ret));

	regtab_store(L,	REG_EVSRC_TABLE, source, 4);

	sourcep = (sd_event_source**) lua_newuserdata(L, sizeof(sd_event_source*));
	*sourcep = source;

	luaL_setmetatable(L, EVSRC_MT);
	sd_event_source_set_description(source, "io");

	return 1;
}

static int evl_child_callback(sd_event_source *s, const siginfo_t *si, void *userdata)
{
	int ret, top;
	lua_State *L = evl_cb_state(userdata);

	top  = lua_gettop(L);
	dbg("received wait child (pid %i) event", si->si_pid);

	regtab_get(L, REG_EVSRC_TABLE, s);
	lua_pushvalue(L, 1);		/* bus */

	lua_newtable(L);		/* si */

	lua_pushinteger(L, si->si_pid);
	lua_setfield(L, -2, "pid");

	lua_pushinteger(L, si->si_uid);
	lua_setfield(L, -2, "uid");

	lua_pushinteger(L, si->si_status);
	lua_setfield(L, -2, "status");

	lua_pushinteger(L, si->si_code);
	lua_setfield(L, -2, "code");

	ret = lua_pcall(L, 2, 0, 0);

	if (ret != LUA_OK) {
		const char *err = lua_tolstring(L, -1, NULL);
		fprintf(stderr, "error in child callback: %s\n", err?err:"-");
	}

	lua_settop(L, top);
	return 0;
}

int evl_add_child(lua_State *L)
{
	int options, ret;
	pid_t pid;
	sd_event_source *source, **sourcep;

	pid = luaL_checkinteger(L, 2);
	options = luaL_checkinteger(L, 3);
	luaL_checktype(L, 4, LUA_TFUNCTION);

	sd_event *loop = evl_get(L, lua_checklsdbus(L, 1));

	ret = sig_block(SIGCHLD);

	if (ret<0)
		luaL_error(L, "blocking SIGCHLD failed: %s", strerror(-ret));

	dbg("add callback for pid %i (%i)", pid, options);

	ret = sd_event_add_child(loop, &source, pid, options, evl_child_callback, evl_cb_userdata(L));

	if (ret<0) {
		sig_unblock(SIGCHLD);
		luaL_error(L, "adding child pid event src failed: %s", strerror(-ret));
	}

	regtab_store(L,	REG_EVSRC_TABLE, source, 4);

	sourcep = (sd_event_source**) lua_newuserdata(L, sizeof(sd_event_source*));
	*sourcep = source;

	sd_event_source_set_enabled(source, SD_EVENT_ON);

	luaL_setmetatable(L, EVSRC_MT);
	sd_event_source_set_description(source, "child_pid");

	return 1;
}
