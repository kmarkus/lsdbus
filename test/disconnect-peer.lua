--
-- disconnect-peer: run a scenario on the user bus, which the test
-- (testdisconnect.lua) kills after the "ready" line. Results are
-- printed as "key value" lines, "done true" last.
--
--   lua disconnect-peer.lua <scenario> <bus name>
--

local lsdb = require("lsdbus")

io.stdout:setvbuf("line")

local scenario, name = arg[1], arg[2]

local function out(k, v) print(k .. " " .. tostring(v)) end

local DBUS, DBUS_PATH = 'org.freedesktop.DBus', '/org/freedesktop/DBus'

local function sleep(s) os.execute("sleep " .. s) end

-- run the loop until it raises, report the error
local function loop_raises(b, prefix)
   prefix = prefix or ""
   local ok, err = pcall(b.loop, b)
   out(prefix .. "raised", not ok)
   out(prefix .. "err_name", lsdb.parse_err(tostring(err)))
end

local b = lsdb.open('user')

if scenario == 'loop' then
   -- the setup of the report: SIGTERM handler, a name and a timer
   local sig = b:add_signal(lsdb.SIGTERM, function() b:exit_loop() end)
   local per = b:add_periodic(10*1000, 1, function() end)
   b:request_name(name)
   out("ready", true)
   loop_raises(b)
   out("open", b:state())
   -- the lost bus and its sources can be collected
   b, sig, per = nil, nil, nil
   collectgarbage()
   collectgarbage()
   out("gc", true)

elseif scenario == 'run' then
   b:request_name(name)
   local fd = b:get_fd()
   local ticks = 0
   local per = b:add_periodic(10*1000, 1, function() ticks = ticks + 1 end)
   -- tick before the disconnect: the loop worked until then
   while ticks == 0 do b:run(100*1000) end
   out("ready", true)
   local ok, err
   repeat
      ok, err = pcall(b.run, b, 100*1000)
   until not ok
   out("err_name", lsdb.parse_err(tostring(err)))
   -- further calls report the same, not a stale loop
   ok, err = pcall(b.run, b, 0)
   out("again_raised", not ok)
   out("again_err_name", lsdb.parse_err(tostring(err)))
   loop_raises(b, "loop_")
   -- no new, empty loop was created for the closed bus
   out("same_loop", b:get_fd() == fd)

elseif scenario == 'early' then
   -- the disconnect is noticed by a call, before a loop exists
   b:request_name(name)
   out("ready", true)
   while true do
      local ok, res = pcall(b.call, b, DBUS, DBUS_PATH, DBUS, 'GetId')
      if not ok or not res then break end
      sleep(0.05)
   end
   out("call_failed", true)
   loop_raises(b)

elseif scenario == 'local' then
   -- sd-bus dispatches a local Disconnected signal before ending
   -- the loop: exit_loop must still find the loop there
   local seen, exit_ok, exit_err
   local s = b:match_signal(nil, '/org/freedesktop/DBus/Local',
			    'org.freedesktop.DBus.Local', 'Disconnected',
			    function(bus)
			       seen = true
			       exit_ok, exit_err = pcall(bus.exit_loop, bus)
			    end)
   b:request_name(name)
   out("ready", true)
   loop_raises(b)
   out("seen", seen)
   out("exit_ok", exit_ok)
   out("exit_err", exit_err)

elseif scenario == 'shared' then
   -- the default bus is shared by all objects opened from it
   local b1 = lsdb.open('default_user')
   local b2 = lsdb.open('default_user')
   local b3 = lsdb.open('default_user')
   out("ready", true)
   out("same_fd", b1:get_fd() == b2:get_fd()) -- b1 creates the loop
   local ticks = 0
   local per = b2:add_periodic(10*1000, 1, function() ticks = ticks + 1 end)
   for _=1,10 do b1:run(20*1000) end
   out("shared_ticked", ticks > 0)
   -- the loop outlives the object that created it
   b1 = nil
   collectgarbage()
   collectgarbage()
   ticks = 0
   for _=1,10 do b2:run(20*1000) end
   out("after_gc_ticked", ticks > 0)
   -- b3 never used the loop itself, but can still exit it
   per:unref()
   per = b2:add_periodic(10*1000, 1, function() b3:exit_loop() end)
   out("loop_ok", pcall(b2.loop, b2))

elseif scenario == 'stop' then
   -- a match callback returning non-zero stops the dispatch of a
   -- message to further matches: the loop must end nonetheless
   local s = b:match_signal(nil, nil, nil, nil, function() return 1 end)
   b:request_name(name)
   out("ready", true)
   loop_raises(b)

elseif scenario == 'closed' then
   -- b0 keeps the closed default bus alive, so opening it again
   -- would return it: that must raise, as must using b0 (and not run
   -- a loop that never ends)
   local b0 = lsdb.open('default_user')
   local b1 = lsdb.open('default_user')
   b1:request_name(name)
   out("ready", true)
   loop_raises(b1)
   local ok, err = pcall(lsdb.open, 'default_user')
   out("open_raised", not ok)
   out("open_err_name", lsdb.parse_err(tostring(err)))
   ok, err = pcall(b0.add_periodic, b0, 10*1000, 1, function() end)
   out("evsrc_raised", not ok)
   out("evsrc_err_name", lsdb.parse_err(tostring(err)))
   loop_raises(b0, "loop_")

else
   error("unknown scenario " .. tostring(scenario))
end

out("done", true)
