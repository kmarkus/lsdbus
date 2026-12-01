#!/usr/bin/env lua
--
-- bench: micro benchmarks of the lsdbus hot paths
--
-- usage: lua test/bench.lua [PATTERN]
--
-- Runs the cases whose name matches the Lua pattern PATTERN (all
-- without), and prints one line per case: name, iterations, ops/s and
-- us/op. Run it in a private bus session, so that other traffic does
-- not disturb it:
--
--   dbus-run-session -- lua5.4 test/bench.lua
--
-- The cases that need a peer start one: this script in a process of
-- its own (bench.lua --peer NAME, for internal use).
--
-- Environment:
--   LSDBUS_BENCH_BUS     bus to use, default 'user'
--   LSDBUS_BENCH_SCALE   factor for the iterations of each case, default 1
--
-- Requires luaposix (posix.time, posix.unistd) for the clock.
--
-- To compare two builds A and B, build both with the same flags (e.g.
-- cmake -DCMAKE_BUILD_TYPE=None -DCMAKE_C_FLAGS="-O2 -g"), install them
-- to two prefixes and run the benchmark alternately (A B B A ...),
-- several rounds, each run in its own dbus-run-session, with LUA_PATH
-- and LUA_CPATH pointing to the install under test:
--
--   LUA_PATH="$A/share/lua/5.4/?.lua;$A/share/lua/5.4/?/init.lua;;" \
--   LUA_CPATH="$A/lib/lua/5.4/?.so;;" dbus-run-session -- lua5.4 test/bench.lua
--
-- Compare the median ops/s per case. Pin the runs to one kind of core
-- (taskset) on hybrid CPUs: the calls through the bus vary by +-30%
-- from run to run, the local cases (testmsg_*, vtab_churn) by +-2%.

local lsdb = require("lsdbus")
local ptime = require("posix.time")

local fmt = string.format

local bus = os.getenv("LSDBUS_BENCH_BUS") or "user"
local scale = tonumber(os.getenv("LSDBUS_BENCH_SCALE") or "1")

local P = { path = "/bench", intf = "lsdbus.bench0" }

local function now()
   local t = ptime.clock_gettime(ptime.CLOCK_MONOTONIC)
   return t.tv_sec + t.tv_nsec * 1e-9
end

local function seq(n)
   local t = {}
   for i=1,n do t[i] = i end
   return t
end

--- peer
local function peer(name)
   local b = lsdb.open(bus)
   local big = seq(5000)

   local srv = lsdb.server.new(b, P.path, {
      name = P.intf,
      methods = {
	 Echo = {
	    { direction='in', name='s', type='s' },
	    { direction='out', name='r', type='s' },
	    handler = function(_, s) return s end
	 },
	 EchoAi = {
	    { direction='in', name='a', type='ai' },
	    { direction='out', name='r', type='ai' },
	    handler = function(_, a) return a end
	 },
	 Emit = {
	    { direction='in', name='n', type='u' },
	    handler = function(vt, n)
	       for i=1,n do vt:emit('Tick', i) end
	    end
	 },
	 Quit = { handler = function(vt) vt._bus:exit_loop() end },
      },
      properties = {
	 S = { access='read', type='s', get=function() return "a string" end },
	 I = { access='read', type='i', get=function() return 42 end },
	 D = { access='read', type='a{sv}',
	       get=function() return { a={'i', 1}, b={'s', "two"}, c={'d', 3.0} } end },
	 A = { access='read', type='ai', get=function() return big end },
      },
      signals = {
	 Tick = { { name='i', type='u' } },
      },
   })

   b:request_name(name)
   b:loop()
   srv:unref()
end

--- the interpreter running this script, for the peer
local function lua_bin()
   local i = 0
   while arg[i-1] do i = i - 1 end
   return i < 0 and arg[i] or "lua"
end

local function sh_quote(s)
   return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function start_peer(b, name)
   local setpath = fmt("package.path=%q package.cpath=%q", package.path, package.cpath)
   os.execute(fmt("%s -e %s %s --peer %s &", lua_bin(), sh_quote(setpath),
		  sh_quote(arg[0]), name))

   for _=1,500 do
      if b:call('org.freedesktop.DBus', '/', 'org.freedesktop.DBus',
		'GetNameOwner', 's', name) then
	 return
      end
      ptime.nanosleep({ tv_sec=0, tv_nsec=10*1000*1000 })
   end
   error("peer did not start")
end

--- cases: each is { name, iterations, function(n) } and runs n operations
local b, peername

local function call(m, ts, ...)
   local ok, r = b:call(peername, P.path, P.intf, m, ts, ...)
   if not ok then error(fmt("%s failed: %s", m, r[2])) end
   return r
end

local cases = {}

local function case(name, n, fn) cases[#cases+1] = { name=name, n=n, fn=fn } end

case("testmsg_basic", 100000, function(n)
   for _=1,n do
      b:testmsg('ybnqiuxtds', 1, true, -2, 3, -4, 5, -6, 7, 8.5, "nine")
   end
end)

local ai5000 = seq(5000)
case("testmsg_ai5000", 500, function(n)
   for _=1,n do b:testmsg('ai', ai5000) end
end)

local dict = {
   name = {'s', "foo"}, num = {'i', 42}, real = {'d', 3.14}, flag = {'b', true},
   list = {'as', { "a", "b", "c" }},
   sub = {'a{sv}', { x = {'i', 1}, y = {'s', "y"}, z = {'a{sv}', { deep = {'u', 7} }} }},
}
case("testmsg_dict", 10000, function(n)
   for _=1,n do b:testmsg('a{sv}', dict) end
end)

local structs = {}
for i=1,100 do structs[i] = { i, "item" .. i } end
case("testmsg_structarr", 5000, function(n)
   for _=1,n do b:testmsg('a(is)', structs) end
end)

case("call_small", 5000, function(n)
   for _=1,n do call('Echo', 's', "ping") end
end)

case("call_ai5000", 500, function(n)
   for _=1,n do call('EchoAi', 'ai', ai5000) end
end)

case("call_async", 10000, function(n)
   local done, slots = 0, {}
   local function cb() done = done + 1 end
   for i=1,n do
      slots[i] = b:call_async(cb, peername, P.path, P.intf, 'Echo', 's', "ping")
   end
   while done < n do b:run(100000) end
end)

case("signal", 20000, function(n)
   local got = 0
   local slot = b:match_signal(nil, P.path, P.intf, 'Tick', function() got = got + 1 end)
   local s = b:call_async(function() end, peername, P.path, P.intf, 'Emit', 'u', n)
   while got < n do b:run(100000) end
   slot:unref(); s:unref()
end)

case("prop_get", 5000, function(n)
   for _=1,n do
      b:call(peername, P.path, lsdb.PropIntf, 'Get', 'ss', P.intf, 'I')
   end
end)

case("prop_getall", 500, function(n)
   for _=1,n do
      b:call(peername, P.path, lsdb.PropIntf, 'GetAll', 's', P.intf)
   end
end)

case("timer", 50000, function(n)
   local cnt = 0
   -- one dispatch per run(): a loop can not be rerun after exit_loop
   -- accuracy 1 us: 0 means the default of 250 ms
   local ev = b:add_periodic(1, 1, function() cnt = cnt + 1 end)
   while cnt < n do b:run(100000) end
   ev:unref()
end)

local churn_intf = {
   name = "lsdbus.bench.churn0",
   methods = {
      M = { { direction='in', name='a', type='s' }, handler = function() end },
   },
   properties = {
      P = { access='readwrite', type='s', get=function() return "" end, set=function() end },
   },
   signals = { S = { { name='a', type='s' } } },
}
case("vtab_churn", 10000, function(n)
   for _=1,n do
      lsdb.server.new(b, "/churn", churn_intf):unref()
   end
end)

local function run_case(c, pattern)
   if pattern and not c.name:match(pattern) then return end
   local n = math.max(1, math.floor(c.n * scale))
   c.fn(math.max(1, math.floor(n / 10)))	-- warm up
   collectgarbage(); collectgarbage()
   local t0 = now()
   c.fn(n)
   local dt = now() - t0
   print(fmt("%-18s %8d %12.1f %10.3f", c.name, n, n / dt, dt / n * 1e6))
   io.stdout:flush()
end

local function main(pattern)
   b = lsdb.open(bus)
   peername = fmt("lsdbus.bench.peer%d", require("posix.unistd").getpid())
   start_peer(b, peername)

   print(fmt("# lsdbus %s, %s, bus %s", lsdb.version(), jit and jit.version or _VERSION, bus))
   print(fmt("%-18s %8s %12s %10s", "# case", "iter", "ops/s", "us/op"))

   local ok, err = pcall(function()
      for _,c in ipairs(cases) do run_case(c, pattern) end
   end)

   b:call_async(function() end, peername, P.path, P.intf, 'Quit')
   b:run(100000)
   if not ok then error(err, 0) end
end

if arg[1] == "--peer" then
   peer(arg[2])
else
   main(arg[1])
end
