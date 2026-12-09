local lu=require("luaunit")
local lsdb = require("lsdbus")
local fmt = string.format

local testconfig = debug.getregistry()['lsdbus.testconfig']

-- private connections: the tests change the bus' call timeout, and the
-- hanging peer must be a separate connection
local new_bus = { default='new', default_system='system', default_user='user' }

local DBUS = 'org.freedesktop.DBus'
local DBUS_PATH = '/org/freedesktop/DBus'
local PROPS = 'org.freedesktop.DBus.Properties'

local TestCallTimeout = {}

local b, peer, hang
local cnt = 0

local function open_bus()
   return lsdb.open(new_bus[testconfig.bus] or testconfig.bus)
end

-- dispatch until cond() holds or the deadline (~2s) has passed
local function run_until(cond)
   for _=1,20 do
      if cond() then return true end
      b:run(100*1000)
   end
   return cond()
end

-- call_async_timeout, returning a table that the callback fills in
local function call_async_timeout(usec, ...)
   local res = {}
   b:call_async_timeout(usec, function(_, ...)
      res.done = true
      res.args = { ... }
   end, ...)
   return res
end

local function wait_done(res)
   lu.assert_true(run_until(function() return res.done end))
   return res.args
end

function TestCallTimeout:setup()
   b = open_bus()
   peer = open_bus()
   -- peer never dispatches: a call to it hangs until it times out
   cnt = cnt + 1
   hang = fmt("lsdbus.test.calltimeout.n%d_%d", os.time(), cnt)
   peer:request_name(hang)
end

function TestCallTimeout:teardown()
   peer = nil
   b = nil
   collectgarbage()
end

-- the per-call timeout overrides the bus default
function TestCallTimeout:TestOverridesBusDefault()
   local _, id = b:call(DBUS, DBUS_PATH, DBUS, 'GetId')
   b:set_method_call_timeout(1)

   for _,usec in ipairs{ 5e6, math.huge } do
      lu.assert_equals({ b:call_timeout(usec, DBUS, DBUS_PATH, DBUS, 'GetId') }, { true, id })
      lu.assert_equals({ b:callr_timeout(usec, DBUS, DBUS_PATH, DBUS, 'GetId') }, { true, id })
      lu.assert_equals(wait_done(call_async_timeout(usec, DBUS, DBUS_PATH, DBUS, 'GetId')), { id })
   end
end

-- the plain methods use the bus default
function TestCallTimeout:TestPlainUsesBusDefault()
   b:set_method_call_timeout(100*1000)
   local ok, err = b:call(hang, '/', 'lsdbus.test', 'Hang')
   lu.assert_false(ok)
   lu.assert_equals(err[1], lsdb.error.TIMEOUT)

   local res = {}
   b:call_async(function(_, ...) res.done = true; res.args = { ... } end,
		hang, '/', 'lsdbus.test', 'Hang')
   local args = wait_done(res)
   lu.assert_equals(args[1], '__error__')
   lu.assert_equals(args[2][1], lsdb.error.NO_REPLY)
end

-- a short timeout fails the call long before the bus default (25s)
function TestCallTimeout:TestExpires()
   for _,f in ipairs{ 'call_timeout', 'callr_timeout' } do
      local t0 = os.time()
      local ok, err = b[f](b, 100*1000, hang, '/', 'lsdbus.test', 'Hang')
      lu.assert_false(ok)
      lu.assert_equals(err[1], lsdb.error.TIMEOUT)
      lu.assert_true(os.time() - t0 < 5, f)
   end

   local args = wait_done(call_async_timeout(100*1000, hang, '/', 'lsdbus.test', 'Hang'))
   lu.assert_equals(args[1], '__error__')
   lu.assert_equals(args[2][1], lsdb.error.NO_REPLY)
end

-- sd-bus handles expired timers before queued replies: a reply that
-- arrived while the loop was blocked is lost to a timer that expired
-- meanwhile. Without a timer the call gets its reply.
function TestCallTimeout:TestBlockedLoop()
   local _, id = b:call(DBUS, DBUS_PATH, DBUS, 'GetId')
   local none = call_async_timeout(math.huge, DBUS, DBUS_PATH, DBUS, 'GetId')
   local short = call_async_timeout(100*1000, DBUS, DBUS_PATH, DBUS, 'GetId')
   -- blocks the loop, and reads both replies
   lu.assert_false(b:call_timeout(200*1000, hang, '/', 'lsdbus.test', 'Hang'))

   lu.assert_equals(wait_done(none), { id })
   local args = wait_done(short)
   lu.assert_equals(args[1], '__error__')
   lu.assert_equals(args[2][1], lsdb.error.NO_REPLY)
end

-- a call without a timer ends when the peer disconnects, or is unref'ed
function TestCallTimeout:TestNoTimeoutLifetime()
   local res = call_async_timeout(math.huge, hang, '/', 'lsdbus.test', 'Hang')
   peer = nil
   collectgarbage()
   local args = wait_done(res)
   lu.assert_equals(args[1], '__error__')

   local before = 0
   for _ in pairs(debug.getregistry()['lsdbus.async_table'] or {}) do before = before + 1 end
   local s = b:call_async_timeout(math.huge, function() end, DBUS, DBUS_PATH, DBUS, 'GetId')
   s:unref()
   local after = 0
   for _ in pairs(debug.getregistry()['lsdbus.async_table'] or {}) do after = after + 1 end
   lu.assert_equals(after, before)
end

-- typestr and args follow the timeout
function TestCallTimeout:TestArgs()
   local function check(ok, res)
      lu.assert_true(ok)
      lu.assert_equals(res, DBUS)
   end
   check(b:call_timeout(5e6, DBUS, DBUS_PATH, DBUS, 'GetNameOwner', 's', DBUS))
   -- callr_timeout is callr: variants stay raw
   local ok, res = b:call_timeout(5e6, DBUS, DBUS_PATH, PROPS, 'Get', 'ss', DBUS, 'Features')
   lu.assert_true(ok)
   local okr, resr = b:callr_timeout(5e6, DBUS, DBUS_PATH, PROPS, 'Get', 'ss', DBUS, 'Features')
   lu.assert_true(okr)
   lu.assert_equals(resr, { 'as', res })
   lu.assert_equals(wait_done(call_async_timeout(5e6, DBUS, DBUS_PATH, DBUS, 'GetNameOwner', 's', DBUS)),
		    { DBUS })
   lu.assert_error_msg_contains("string expected, got table",
      b.call_timeout, b, 5e6, DBUS, DBUS_PATH, DBUS, 'GetNameOwner', 's', {})

   lu.assert_error(b.call_timeout, b, 5e6, "not a name", DBUS_PATH, DBUS, 'GetId')
   lu.assert_error(b.callr_timeout, b, 5e6, "not a name", DBUS_PATH, DBUS, 'GetId')
   lu.assert_error(b.call_async_timeout, b, 5e6, function() end, "not a name",
		   DBUS_PATH, DBUS, 'GetId')
   lu.assert_error_msg_contains("function expected",
      b.call_async_timeout, b, 5e6, DBUS, DBUS_PATH, DBUS, 'GetId')
end

local function check_invalid(t, ...)
   local cb = function() end
   local calls = {
      function() return b:call_timeout(t, DBUS, DBUS_PATH, DBUS, 'GetId') end,
      function() return b:callr_timeout(t, DBUS, DBUS_PATH, DBUS, 'GetId') end,
      function() return b:call_async_timeout(t, cb, DBUS, DBUS_PATH, DBUS, 'GetId') end,
   }
   for _,f in ipairs(calls) do
      local ok, err = pcall(f)
      lu.assert_false(ok, tostring(t))
      local match = false
      for _,m in ipairs{ ... } do
	 if string.find(err, m, 1, true) then match = true end
      end
      lu.assert_true(match, fmt("%s: %s", tostring(t), err))
   end
end

function TestCallTimeout:TestInvalidTimeout()
   local range, neg, int = "out of range", "must not be negative", "integer expected"
   check_invalid(0, range)
   check_invalid("0", range)
   check_invalid("-1", range)
   check_invalid(-1, neg)
   check_invalid(-math.huge, neg)
   check_invalid(1.5, int)
   check_invalid(0/0, int)
   check_invalid(nil, int)
   check_invalid("x", int)
   check_invalid({}, int)
   check_invalid(2^64, int)
   -- 2^63 is beyond INT64_MAX, either as integer or as number
   check_invalid(2^63, int, range)

   -- the bus still works
   lu.assert_true(b:call_timeout(5e6, DBUS, DBUS_PATH, DBUS, 'GetId'))
end

function TestCallTimeout:TestValidTimeout()
   for _,t in ipairs{ 1e6, "5000000", math.maxinteger or 2^53 } do
      lu.assert_true(b:call_timeout(t, DBUS, DBUS_PATH, DBUS, 'GetId'), tostring(t))
   end
end

-- a negative string used to wrap to a huge timeout
function TestCallTimeout:TestSetBusTimeoutInvalid()
   local t = b:get_method_call_timeout()
   local bad = { "-5", -5, "x" }
   if jit then bad[4] = assert(loadstring("return -1LL"))() end
   for _,v in ipairs(bad) do
      lu.assert_error(b.set_method_call_timeout, b, v)
   end
   lu.assert_error_msg_contains("out of range", b.set_method_call_timeout, b, "-5")
   lu.assert_equals(b:get_method_call_timeout(), t)
end

-- regression: infinity was rejected as out of range
function TestCallTimeout:TestSetBusTimeoutInfinity()
   local t = b:get_method_call_timeout()
   local infs = { math.huge }
   if jit then infs[2] = assert(loadstring("return 0xffffffffffffffffULL"))() end

   for _,inf in ipairs(infs) do
      b:set_method_call_timeout(inf)
      local ok, ret = pcall(b.call, b, DBUS, DBUS_PATH, DBUS, 'GetId')
      b:set_method_call_timeout(t)
      lu.assert_true(ok and ret)
   end
end

function TestCallTimeout:TestLuaJITCdata()
   if not jit then lu.skip("LuaJIT only") end
   local C = assert(loadstring([[
      return { 100000000ULL, 100000000LL, -1LL, 0xffffffffffffffffULL, 0ULL }
   ]]))()
   lu.assert_true(b:call_timeout(C[1], DBUS, DBUS_PATH, DBUS, 'GetId'))
   lu.assert_true(b:call_timeout(C[2], DBUS, DBUS_PATH, DBUS, 'GetId'))
   check_invalid(C[3], "out of range")
   check_invalid(C[4], "out of range")
   check_invalid(C[5], "timeout out of range")
end

return TestCallTimeout
