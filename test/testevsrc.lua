
local lu=require("luaunit")
local lsdb = require("lsdbus")
local have_socket, socket = pcall(require, "posix.sys.socket")
local have_unistd, unistd = pcall(require, "posix.unistd")
local have_ptime, ptime = pcall(require, "posix.time")

local MEM_USAGE_MARGIN_KB = 64

local testconf = debug.getregistry()['lsdbus.testconfig']

local b = lsdb.open(testconf.bus)

local TestEvSrc = {}

local function need_posix()
   if not have_socket or not have_unistd then
      lu.skip("no luaposix")
   end
end

function TestEvSrc:TestNoLeak()
   need_posix()

   collectgarbage()
   local mem1 = collectgarbage('count')

   for i=1,1000 do
      local x,y = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM, 0)
      assert(x, string.format("%d: %s", i, y))
      local evsrc = b:add_io(x, lsdb.EPOLLIN, function() print("readable", x) end)
      evsrc:unref()
      unistd.close(x)
      unistd.close(y)
   end

   collectgarbage()
   collectgarbage()

   local mem2 = collectgarbage('count') - MEM_USAGE_MARGIN_KB

   lu.assert_false(mem2>mem1, string.format("mem2 > mem1 (%s>%s)", mem2, mem1))
end

function TestEvSrc:TestGC()
   need_posix()

   local function add_ios()
      for i=1,1000 do
         local x,y = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM, 0)
         assert(x, string.format("%d: %s", i, y))
         b:add_io(x, lsdb.EPOLLIN, function() end)
         unistd.close(x)
         unistd.close(y)
      end
   end

   -- warm up: the first round grows internal tables once, by an
   -- amount that depends on the heap state left by earlier tests
   add_ios()
   collectgarbage()
   collectgarbage()
   local mem1 = collectgarbage('count')

   add_ios()

   collectgarbage()
   collectgarbage()

   local mem2 = collectgarbage('count') - MEM_USAGE_MARGIN_KB

   lu.assert_false(mem2>mem1, string.format("mem2 > mem1 (%s>%s)", mem2, mem1))
end

function TestEvSrc:TestClose()
   need_posix()
   local code = [[
      local b, x, lsdb = ...
      local evsrc <close> = b:add_io(x, lsdb.EPOLLIN, function() end)
   ]]
   local f, err = load(code)
   if not f then lu.skip("requires Lua 5.4+: " .. tostring(err)); return end

   local x,y = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM, 0)
   assert(x)
   f(b, x, lsdb)
   unistd.close(x)
   unistd.close(y)
end

--- regression: a periodic callback unref'ing its own event source
--- used to crash (sd-event aborts when rearming the now-detached
--- source). it must instead stop cleanly.
function TestEvSrc:TestUnrefInPeriodicCallback()
   local count = 0
   local evsrc
   evsrc = b:add_periodic(1000, 0, function()
      count = count + 1
      evsrc:unref()
   end)

   for _=1,100 do
      if count >= 1 then break end
      b:run(10*1000)
   end

   lu.assert_equals(count, 1)

   -- the source must be detached: further loop iterations must not
   -- fire the callback again
   for _=1,10 do b:run(10*1000) end
   lu.assert_equals(count, 1)
end

--- regression: an infinite run was rejected as out of range
function TestEvSrc:TestRunInfinity()
   local infs = { math.huge }
   if jit then infs[2] = assert(loadstring("return 0xffffffffffffffffULL"))() end

   for _,inf in ipairs(infs) do
      local fired = false
      local evsrc = b:add_periodic(1000, 0, function() fired = true end)
      -- other sources may wake it up first
      for _=1,100 do
         b:run(inf)
         if fired then break end
      end
      evsrc:unref()
      lu.assert_true(fired)
   end

   -- -1LL has the same bits
   local bad = { -1, "-1" }
   if jit then bad[3] = assert(loadstring("return -1LL"))() end
   for _,v in ipairs(bad) do lu.assert_error(b.run, b, v) end
end

--- regression: a period of 0 used to hang the process in the timer
--- rearm loop
function TestEvSrc:TestPeriodicZeroPeriod()
   lu.assertErrorMsgContains("period must be > 0",
      function() b:add_periodic(0, 0, function() end) end)
end

--- regression: an explicit nil enabled arg used to disable the
--- source, unlike omitting the argument
function TestEvSrc:TestPeriodicNilEnabled()
   local evsrc = b:add_periodic(1000, 0, function() end, nil)
   lu.assert_equals(evsrc:get_enabled(), lsdb.SD_EVENT_ON)
   evsrc:unref()
end

--- regression: where lua_Integer is 32 bit (Lua 5.1, LuaJIT on 32 bit
--- targets) periods beyond ~36 minutes (2^31 usec) were truncated
function TestEvSrc:TestPeriodicLongPeriod()
   local hour = 3600 * 1000 * 1000
   local evsrc = b:add_periodic(hour, hour / 2, function() end)
   lu.assert_equals(evsrc:get_enabled(), lsdb.SD_EVENT_ON)
   evsrc:unref()
   lu.assertErrorMsgContains("must not be negative",
      function() b:add_periodic(-1000, 0, function() end) end)
   lu.assertErrorMsgContains("out of range",
      function() b:add_periodic("-1000", 0, function() end) end)
end

--- regression: the usec argument of the periodic callback is the
--- absolute CLOCK_MONOTONIC expiry time, which exceeds 2^31 after ~36
--- minutes of uptime and used to be truncated where lua_Integer is 32 bit
function TestEvSrc:TestPeriodicCallbackUsec()
   if not have_ptime then lu.skip("no luaposix") end
   local ts = ptime.clock_gettime(ptime.CLOCK_MONOTONIC)
   local now_us = ts.tv_sec * 1e6 + ts.tv_nsec / 1e3

   local got
   local evsrc = b:add_periodic(1000, 0, function(_, usec) got = usec end)
   for _=1,100 do
      if got then break end
      b:run(10*1000)
   end
   evsrc:unref()

   lu.assert_not_nil(got)
   lu.assert_true(got > 0, "usec " .. tostring(got))
   lu.assert_true(math.abs(got - now_us) < 10 * 1e6,
                  string.format("usec %s, now %.0f us", tostring(got), now_us))
end

function TestEvSrc:TestAddSignal()
   local evsrc = b:add_signal(lsdb.SIGUSR2, function() end)
   lu.assert_str_contains(tostring(evsrc), "unix_signal")
   lu.assert_equals(evsrc:get_enabled(), lsdb.SD_EVENT_ON)
   evsrc:unref()
end

-- is sig blocked in this thread? from the SigBlk mask in /proc
local function is_blocked(sig)
   for line in io.lines("/proc/self/status") do
      local mask = line:match("^SigBlk:%s+(%x+)")
      if mask then
	 local pos = #mask - math.floor((sig-1) / 4)
	 local digit = tonumber(mask:sub(pos, pos), 16)
	 return math.floor(digit / 2^((sig-1) % 4)) % 2 == 1
      end
   end
end

-- a signal stays blocked as long as one of its sources exists, and
-- is as it was before once the last one is gone
function TestEvSrc:TestSignalMask()
   local own_bus = { default='new', default_system='system', default_user='user' }
   local b2 = lsdb.open(own_bus[testconf.bus] or testconf.bus)
   local sig = lsdb.SIGUSR2
   local before = is_blocked(sig)

   local evsrc = b:add_signal(sig, function() end)
   local evsrc2 = b2:add_signal(sig, function() end)
   lu.assert_true(is_blocked(sig))
   evsrc:unref()
   lu.assert_true(is_blocked(sig))
   evsrc2:unref()
   lu.assert_equals(is_blocked(sig), before)

   -- a child source blocks SIGCHLD (17), here for the test itself
   local f = assert(io.open("/proc/self/stat"))
   local pid = f:read("*n")
   f:close()
   before = is_blocked(17)
   evsrc = b:add_child(pid, lsdb.WEXITED, function() end)
   lu.assert_true(is_blocked(17))
   evsrc:unref()
   lu.assert_equals(is_blocked(17), before)
end

function TestEvSrc:TestAddChild()
   if not have_unistd then lu.skip("no luaposix") end

   local pid = unistd.fork()
   lu.assert_not_nil(pid)

   if pid == 0 then
      -- child: sleep briefly so the parent can register the source,
      -- then exit with a known status
      if have_ptime then
	 ptime.nanosleep({tv_sec=0, tv_nsec=100*1000*1000})
      else
	 unistd.sleep(1)
      end
      unistd._exit(7)
   end

   local si
   local evsrc = b:add_child(pid, lsdb.WEXITED, function(_, s) si = s end)

   for _=1,300 do
      if si then break end
      b:run(10*1000)
   end

   lu.assert_not_nil(si)
   lu.assert_equals(si.pid, pid)
   lu.assert_equals(si.status, 7)
   lu.assert_equals(si.code, lsdb.CLD_EXITED)
   evsrc:unref()
end

return TestEvSrc
