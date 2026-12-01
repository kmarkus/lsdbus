--
-- callback-peer: scenarios that crash or corrupt memory if their fix
-- is missing, hence run by testcallbacks.lua in a process of their own
--
-- usage: callback-peer.lua SCENARIO BUS
--
-- prints "key value" lines, the last one is "done true"

local lsdb = require("lsdbus")
local fmt = string.format

local scenario, bus = arg[1], arg[2]

local function out(k, v) print(k .. " " .. tostring(v)) end

local function getpid()
   local f = assert(io.open("/proc/self/stat"))
   local pid = f:read("*n")
   f:close()
   return pid
end

-- a server and a client connection
local srv, cli = lsdb.open(bus), lsdb.open(bus)

local S = {
   name = fmt("lsdbus.test.cb%d", getpid()),
   path = "/",
   intf = "lsdbus.test.cb0",
}

srv:request_name(S.name)

-- call a method of the server from the client and run both loops
-- until the reply is there. returns the reply as a table.
local function call(member, ...)
   local res
   local slot = cli:call_async(function(_, ...) res = {...} end,
			       S.name, S.path, S.intf, member, ...)
   for _=1,1000 do
      if res then break end
      srv:run(1000)
      cli:run(1000)
   end
   slot:unref()
   return res or { "no reply" }
end

local scenarios = {}

-- a method handler removes its own object
function scenarios.unref_in_handler()
   local obj
   obj = lsdb.server.new(srv, S.path, {
      name = S.intf,
      methods = {
	 Remove = {
	    { direction='out', name='res', type='s' },
	    handler = function()
	       obj:unref()
	       collectgarbage(); collectgarbage()
	       return "removed"
	    end
	 },
      },
   })

   out("reply", call('Remove')[1])
   out("again", call('Remove')[1])
end

-- as above, and the handler then triggers the getter of the object
function scenarios.emit_after_unref()
   local obj
   obj = lsdb.server.new(srv, S.path, {
      name = S.intf,
      methods = {
	 Remove = {
	    handler = function()
	       obj:unref()
	       out("emit", (pcall(srv.emit_properties_changed, srv, S.path, S.intf, "P")))
	    end
	 },
      },
      properties = {
	 P = { access='read', type='s', get=function() out("get", "called") return "p" end },
      },
   })

   out("reply", #call('Remove'))
end

-- the coroutine running, "main" for the main thread
local function running()
   local co, main = coroutine.running()
   if co == nil or main then return "main" end
   return co
end

-- callbacks must run on the state that runs the loop, with its bus
local bad = {}
local function check(what, b, co)
   if b ~= nil and not rawequal(b, srv) then
      bad[#bad+1] = fmt("%s: bus is %s", what, tostring(b))
   end
   if running() ~= co then
      bad[#bad+1] = fmt("%s: runs on %s", what, tostring(running()))
   end
end

-- callbacks registered in a coroutine, loop run by the main thread
-- while the coroutine is suspended and after it has been collected
function scenarios.register_in_coroutine()
   local per, slot, obj
   local n = { timer=0, signal=0, method=0, get=0 }

   local function cb(what, b)
      n[what] = n[what] + 1
      check(what, b, "main")
   end

   local co = coroutine.create(function()
      per = srv:add_periodic(1000, 0, function(b) cb("timer", b) end)
      slot = srv:match_signal(nil, S.path, S.intf, "Sig", function(b) cb("signal", b) end)
      obj = lsdb.server.new(srv, S.path, {
	 name = S.intf,
	 methods = { M = { handler=function() cb("method") end } },
	 properties = {
	    P = { access='read', type='s', get=function() cb("get") return "p" end },
	 },
      })
      coroutine.yield()
   end)

   local function run()
      cli:emit_signal(S.path, S.intf, "Sig")
      call('M')
      for _=1,20 do srv:run(1000) end
      srv:emit_properties_changed(S.path, S.intf, "P")
   end

   assert(coroutine.resume(co))
   run()
   out("suspended", fmt("%d", #bad))

   assert(coroutine.resume(co))
   co = nil
   collectgarbage(); collectgarbage()
   run()
   out("collected", fmt("%d", #bad))

   for _,what in ipairs{"timer", "signal", "method", "get"} do
      if n[what] < 2 then bad[#bad+1] = fmt("%s: %d calls", what, n[what]) end
   end
   out("bad", table.concat(bad, "; "))
   per:unref(); slot:unref(); obj:unref()
end

-- callbacks registered in the main thread, loop run in a coroutine
function scenarios.loop_in_coroutine()
   local n = { timer=0, get=0 }
   local co

   local per = srv:add_periodic(1000, 0, function(b)
      n.timer = n.timer + 1
      check("timer", b, co)
   end)

   local obj = lsdb.server.new(srv, S.path, {
      name = S.intf,
      properties = {
	 P = { access='read', type='s', get=function()
		  n.get = n.get + 1
		  check("get", nil, co)
		  return "p"
	       end },
      },
   })

   co = coroutine.create(function(...)
      for _=1,20 do srv:run(1000) end
      srv:emit_properties_changed(S.path, S.intf, "P")
   end)

   -- an argument, which must not end up as the bus of the callbacks
   assert(coroutine.resume(co, "not-a-bus"))

   for _,what in ipairs{"timer", "get"} do
      if n[what] < 1 then bad[#bad+1] = fmt("%s: %d calls", what, n[what]) end
   end
   out("bad", table.concat(bad, "; "))
   per:unref(); obj:unref()
end

if not scenarios[scenario] then
   error(fmt("unknown scenario %s", tostring(scenario)))
end

scenarios[scenario]()
out("done", true)
