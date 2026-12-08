local lu = require("luaunit")
local busctl = require("busctl")
local fmt = string.format

local testconfig = debug.getregistry()['lsdbus.testconfig']

--- callbacks that used to crash: each test runs a callback-peer.lua
--- scenario in a process of its own and checks what it reports.

local TestCallbacks = {}

-- the peer opens two connections, which must not be the same default bus
local own_bus = { default='new', default_system='system', default_user='user' }
local bus = own_bus[testconfig.bus] or testconfig.bus

local dir = debug.getinfo(1, 'S').source:match("^@(.*/)") or "./"
local peer_script = dir .. "callback-peer.lua"

-- the interpreter running the tests, for the peer
local lua_bin = "lua"
if arg then
   local i = 0
   while arg[i-1] do i = i - 1 end
   if i < 0 then lua_bin = arg[i] end
end

local function sh_quote(s)
   return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- a hung peer kills itself: SIGALRM after 30 s. the peer runs with
-- the same interpreter: FFI on LuaJIT, else luaposix, if present
local alarm = jit
   and 'local ok,f=pcall(require,"ffi") if ok then f.cdef"unsigned alarm(unsigned)" f.C.alarm(30) end'
   or 'local ok,u=pcall(require,"posix.unistd") if ok then u.alarm(30) end'

-- run a scenario, return its results and its whole output. the exit
-- status is the result "exit".
local function run_peer(scenario)
   local setpath = fmt("package.path=%q package.cpath=%q %s",
		       package.path, package.cpath, alarm)
   local cmd = fmt("%s -e %s %s %s %s 2>&1; echo exit $?",
		   lua_bin, sh_quote(setpath), sh_quote(peer_script), scenario, bus)
   local f = io.popen(cmd)
   local res, log = {}, {}
   for l in f:lines() do
      log[#log+1] = l
      local k, v = l:match("^(%S+) ?(.*)$")
      if k then res[k] = v end
   end
   f:close()
   return res, table.concat(log, "\n")
end

-- run a scenario that needs busctl, skip if it is not usable
local function run_busctl_peer(scenario)
   if not busctl.available then lu.skip("busctl not available") end
   local res, output = run_peer(scenario)
   if res.skip then lu.skip(res.skip) end
   return res, output
end

local function check_done(res, output)
   lu.assert_equals(res.done, "true", output)
   lu.assert_equals(res.exit, "0", output)
end

function TestCallbacks:TestUnrefInHandler()
   local res, output = run_peer("unref_in_handler")
   check_done(res, output)
   lu.assert_equals(res.reply, "removed", output)
   lu.assert_equals(res.again, "__error__", output)
end

function TestCallbacks:TestEmitAfterUnref()
   local res, output = run_peer("emit_after_unref")
   check_done(res, output)
   -- the object is gone: no getter call, emit fails
   lu.assert_nil(res.get, output)
   lu.assert_equals(res.emit, "false", output)
   lu.assert_equals(res.reply, "0", output)
end

function TestCallbacks:TestRegisterInCoroutine()
   local res, output = run_peer("register_in_coroutine")
   check_done(res, output)
   lu.assert_equals(res.suspended, "0", output)
   lu.assert_equals(res.collected, "0", output)
   lu.assert_equals(res.bad, "", output)
end

function TestCallbacks:TestLoopInCoroutine()
   local res, output = run_peer("loop_in_coroutine")
   check_done(res, output)
   lu.assert_equals(res.bad, "", output)
end

function TestCallbacks:TestNaNKeySignal()
   local res, output = run_busctl_peer("nan_signal")
   check_done(res, output)
   -- the signal is dropped, the loop keeps running
   lu.assert_equals(res.nan, "true", output)
   lu.assert_equals(res.signals, "2", output)
end

function TestCallbacks:TestNaNKeyMethod()
   local res, output = run_busctl_peer("nan_method")
   check_done(res, output)
   lu.assert_str_contains(res.nan, "invalid arg", output)
   lu.assert_equals(res.calls, "2", output)
end

function TestCallbacks:TestRaiseInResult()
   local res, output = run_peer("raise_in_result")
   check_done(res, output)
   lu.assert_equals(res.len, "org.freedesktop.DBus.Error.InvalidArgs", output)
   lu.assert_equals(res.tostring, "org.freedesktop.DBus.Error.Failed", output)
   lu.assert_equals(res.get, "org.freedesktop.DBus.Error.Failed", output)
   lu.assert_equals(res.ping, "pong", output)
end

function TestCallbacks:TestRaiseInArg()
   local res, output = run_peer("raise_in_arg")
   check_done(res, output)
   lu.assert_equals(res.owned, "true", output)
   for _,f in ipairs{"call", "call_async", "call_timeout", "callr_timeout",
		     "call_async_timeout", "emit_signal", "testmsg"} do
      lu.assert_equals(res[f], "false", output)
   end
   -- no message is left to keep the bus alive
   lu.assert_equals(res.released, "true", output)
end

return TestCallbacks
