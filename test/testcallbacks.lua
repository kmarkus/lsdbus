local lu = require("luaunit")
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

local function execute(cmd)
   local r = os.execute(cmd)
   return r == true or r == 0
end

local have_timeout = execute("command -v timeout >/dev/null")

-- run a scenario, return its results and its whole output. the exit
-- status is the result "exit". timeout kills a peer that hangs.
local function run_peer(scenario)
   if not have_timeout then lu.skip("timeout (coreutils) not available") end
   local setpath = fmt("package.path=%q package.cpath=%q", package.path, package.cpath)
   local cmd = fmt("timeout -s KILL 30 %s -e %s %s %s %s 2>&1; echo exit $?",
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

return TestCallbacks
