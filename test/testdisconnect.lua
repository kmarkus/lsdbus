local lu=require("luaunit")
local lsdb = require("lsdbus")
local fmt = string.format

local testconfig = debug.getregistry()['lsdbus.testconfig']

-- exiting the loop closes the bus: not the shared default bus, which
-- later tests use
local own_bus = { default='new', default_system='system', default_user='user' }
local function open_own()
   return lsdb.open(own_bus[testconfig.bus] or testconfig.bus)
end

--- lost bus connections: each test starts a private dbus-daemon,
--- runs a peer process on it (disconnect-peer.lua or an example),
--- kills the daemon and checks what the peer reports.

local TestDisconnect = {}

local dir = debug.getinfo(1, 'S').source:match("^@(.*/)") or "./"
local peer_script = dir .. "disconnect-peer.lua"
-- installed tests have the example next to them
local example_script = dir .. "examples/reconnect.lua"
local f = io.open(example_script)
if f then f:close() else example_script = dir .. "../examples/reconnect.lua" end

-- the interpreter running the tests, for the peers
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

local have_daemon = execute("command -v dbus-daemon >/dev/null")

local sock, daemon_pid, peer = nil, nil, nil

local function kill(pid, sig)
   execute(fmt("kill -s %s %d 2>/dev/null", sig or "TERM", pid))
end

-- start a dbus-daemon listening on sock, return its address
local function start_daemon()
   if not have_daemon then lu.skip("dbus-daemon not available") end
   os.remove(sock)
   local f = io.popen(fmt("dbus-daemon --session --fork --print-pid=1 --address=unix:path=%s", sock))
   local pid = tonumber(f:read("*l"))
   f:close()
   lu.assert_not_nil(pid, "failed to start dbus-daemon")
   daemon_pid = pid
   -- not the printed address: its guid would not match a restarted
   -- daemon, and sd-bus refuses that connection (EPERM)
   return "unix:path=" .. sock
end

local function stop_daemon(sig)
   kill(daemon_pid, sig)
   daemon_pid = nil
end

-- run script with args on the bus at addr. a watchdog kills the peer
-- after 10s, so a peer that hangs fails the test instead of blocking
-- it. SIGKILL, as signals blocked by earlier tests (add_signal) are
-- inherited. the shell execs the peer, so $$ is the peer's pid.
local function spawn(addr, script, ...)
   local setpath = fmt("package.path=%q package.cpath=%q", package.path, package.cpath)
   local args = {}
   for i,a in ipairs({...}) do args[i] = sh_quote(a) end
   local cmd = fmt("export DBUS_SESSION_BUS_ADDRESS=%s; "..
		   "(sleep 10; kill -s KILL $$) >/dev/null 2>&1 & echo $$ $!; "..
		   "exec %s -e %s %s %s 2>&1",
		   sh_quote(addr), lua_bin, sh_quote(setpath), sh_quote(script),
		   table.concat(args, " "))
   local f = io.popen(cmd)
   local pid, wpid = f:read("*l"):match("^(%d+) (%d+)$")
   local p = { f = f, pid = tonumber(pid), wpid = tonumber(wpid), log = {}, res = {} }

   -- read lines until one starts with key, false on EOF
   function p:wait(key)
      for l in self.f:lines() do
	 self.log[#self.log+1] = l
	 local k, v = l:match("^(%S+) ?(.*)$")
	 if k then self.res[k] = v end
	 if k == key then return true end
      end
      return false
   end

   function p:output() return table.concat(self.log, "\n") end

   -- read until EOF, return the results
   function p:finish()
      self:wait(nil)
      self.f:close()
      self.f = nil
      kill(self.wpid, "KILL")
      return self.res
   end

   peer = p
   return p
end

-- run a disconnect-peer.lua scenario, killing the daemon with sig
-- (not if sig is false)
local function scenario(name, sig)
   local p = spawn(start_daemon(), peer_script, name, "lsdbus.test.disconnect")
   lu.assert_true(p:wait("ready"), p:output())
   if sig ~= false then stop_daemon(sig) end
   local res = p:finish()
   lu.assert_equals(res.done, "true", p:output())
   return res, p:output()
end

-- the socket path of the daemon, unique per test. in a private dir:
-- a removed os.tmpname() path could be taken by another user
local sockdir
function TestDisconnect:setup()
   local f = io.popen("mktemp -d")
   sockdir = f:read("*l")
   f:close()
   lu.assert_not_nil(sockdir, "mktemp -d failed")
   sock = sockdir .. "/bus"
end

function TestDisconnect:teardown()
   if peer and peer.f then
      kill(peer.pid, "KILL")
      peer:finish()
   end
   peer = nil
   if daemon_pid then stop_daemon("KILL") end
   if sock then os.remove(sock) end
   if sockdir then os.remove(sockdir) end
   sock, sockdir = nil, nil
end

function TestDisconnect:TestLoopRaises()
   local res, out = scenario('loop')
   lu.assert_equals(res.raised, "true", out)
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.open, "false", out)
   lu.assert_equals(res.gc, "true", out)
end

function TestDisconnect:TestLoopRaisesOnDaemonCrash()
   local res, out = scenario('loop', "KILL")
   lu.assert_equals(res.raised, "true", out)
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
end

function TestDisconnect:TestRunRaises()
   local res, out = scenario('run')
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.again_raised, "true", out)
   lu.assert_equals(res.again_err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.loop_raised, "true", out)
   lu.assert_equals(res.loop_err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.same_loop, "true", out)
end

function TestDisconnect:TestDisconnectBeforeLoop()
   local res, out = scenario('early')
   lu.assert_equals(res.call_failed, "true", out)
   lu.assert_equals(res.raised, "true", out)
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
end

function TestDisconnect:TestExitLoopOnDisconnectedSignal()
   local res, out = scenario('local')
   lu.assert_equals(res.seen, "true", out)
   lu.assert_equals(res.exit_ok, "true", out)
   lu.assert_equals(res.raised, "true", out)
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
end

function TestDisconnect:TestLoopRaisesWhenMatchStops()
   local res, out = scenario('stop')
   lu.assert_equals(res.raised, "true", out)
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
end

-- open completes the connection. left to the first use, the bus
-- daemon drops a connection that is idle for longer than its
-- auth_timeout
function TestDisconnect:TestOpenIsReady()
   local is_open, is_ready = open_own():state()
   lu.assert_true(is_open)
   lu.assert_true(is_ready)
end

function TestDisconnect:TestClosedDefaultBusRaises()
   local res, out = scenario('closed')
   lu.assert_equals(res.raised, "true", out)
   lu.assert_equals(res.err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.open_raised, "true", out)
   lu.assert_equals(res.open_err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.evsrc_raised, "true", out)
   lu.assert_equals(res.evsrc_err_name, lsdb.error.DISCONNECTED, out)
   lu.assert_equals(res.loop_raised, "true", out)
   lu.assert_equals(res.loop_err_name, lsdb.error.DISCONNECTED, out)
end

-- the example reconnects to a restarted daemon and exits on SIGTERM
function TestDisconnect:TestReconnectExample()
   local p = spawn(start_daemon(), example_script, "user", "lsdbus.test.reconnect")
   lu.assert_true(p:wait("serving"), p:output())
   stop_daemon()
   lu.assert_true(p:wait("bus"), p:output()) -- "bus connection lost, ..."
   start_daemon()
   lu.assert_true(p:wait("serving"), p:output())
   kill(p.pid, "TERM")
   lu.assert_true(p:wait("stopped"), p:output())
   p:finish()
end

-- objects of the shared default bus share its loop (in a peer, as
-- exiting the loop closes the bus for the rest of the process)
function TestDisconnect:TestSharedDefaultBus()
   local res, out = scenario('shared', false)
   lu.assert_equals(res.same_fd, "true", out)
   lu.assert_equals(res.shared_ticked, "true", out)
   lu.assert_equals(res.after_gc_ticked, "true", out)
   lu.assert_equals(res.loop_ok, "true", out)
end

-- exiting the loop is not reported as a lost connection, although
-- sd-bus closes the bus then too
function TestDisconnect:TestExitLoopNotDisconnect()
   for _=1,10 do
      local b = open_own()
      local ticks = 0
      local per = b:add_periodic(10*1000, 1, function()
	 ticks = ticks + 1
	 if ticks == 3 then b:exit_loop() end
      end)
      b:loop()
      lu.assert_equals(ticks, 3)
      per:unref()
   end
   collectgarbage()
   collectgarbage()
end

-- a loop that exited can not run again: say so, not a stale errno
function TestDisconnect:TestLoopAfterExitRaises()
   local b = open_own()
   local per = b:add_periodic(10*1000, 1, function() b:exit_loop() end)
   b:loop()
   for _,f in ipairs{ b.loop, b.run } do
      local ok, err = pcall(f, b, 0)
      lu.assert_false(ok)
      lu.assert_str_contains(tostring(err), "event loop has exited")
   end
   per:unref()
end

return TestDisconnect
