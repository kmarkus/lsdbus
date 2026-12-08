--
-- callback-peer: scenarios that crash or corrupt memory if their fix
-- is missing, hence run by testcallbacks.lua in a process of their own
--
-- usage: callback-peer.lua SCENARIO BUS
--
-- prints "key value" lines, the last one is "done true"

local lsdb = require("lsdbus")
local busctl_find = require("busctl").find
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

-- as call, for a method of another interface of the server object
local function call_intf(intf, member, ...)
   local sintf = S.intf
   S.intf = intf
   local res = call(member, ...)
   S.intf = sintf
   return res
end

-- the result of a call as string: the first result or the error name
local function res2str(res)
   if res[1] == '__error__' then return res[2][1] end
   return tostring(res[1])
end

-- run busctl with args on our bus while serving it, return its output
-- followed by "exit STATUS". nil if busctl does not reach our bus.
local busctl_cmd

local function busctl(args)
   busctl_cmd = busctl_cmd or busctl_find(S.name)
   if not busctl_cmd then return nil end

   local tmp = os.tmpname()
   os.execute(fmt("(%s --timeout=5 %s; echo exit $?) >%s 2>&1 &", busctl_cmd, args, tmp))
   local output
   for _=1,1000 do
      srv:run(10*1000)
      local f = io.open(tmp)
      output = f:read("*a")
      f:close()
      if output:match("exit %d+\n$") then break end
   end
   os.remove(tmp)
   return output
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

-- a signal with a NaN as dict key, which is no valid Lua table key
function scenarios.nan_signal()
   local n = 0
   local slot = srv:match_signal(nil, S.path, S.intf, "Sig", function() n = n + 1 end)

   local function emit(key)
      local res = busctl(fmt("emit %s %s Sig 'a{ds}' 1 %s x", S.path, S.intf, key))
      for _=1,20 do srv:run(1000) end
      return res
   end

   if not emit("1.5") then
      out("skip", "busctl does not reach the test bus")
      return
   end

   assert(n == 1, "signal of busctl not received")
   out("nan", (pcall(emit, "nan")))
   emit("2.5")
   out("signals", n)
   slot:unref()
end

-- the same as argument of a method call
function scenarios.nan_method()
   local n = 0
   local obj = lsdb.server.new(srv, S.path, {
      name = S.intf,
      methods = {
	 Take = {
	    { direction='in', name='dict', type='a{ds}' },
	    { direction='out', name='res', type='s' },
	    handler = function() n = n + 1 return "taken" end
	 },
      },
   })

   local function take(key)
      return busctl(fmt("call %s %s %s Take 'a{ds}' 1 %s x", S.name, S.path, S.intf, key))
   end

   local res = take("1.5")

   if not res then
      out("skip", "busctl does not reach the test bus")
      return
   end

   assert(res:match('"taken"'), res)

   local ok, res = pcall(take, "nan")
   out("nan", ok and res:match("[^\n]*") or res)
   take("2.5")
   out("calls", n)
   obj:unref()
end

-- handler results and errors whose conversion raises an error
function scenarios.raise_in_result()
   local function raise() error("boom") end
   local raise_len = setmetatable({}, { __len=raise })

   local obj = lsdb.server.new(srv, S.path, {
      name = S.intf,
      methods = {
	 Len = {
	    { direction='out', name='res', type='ai' },
	    handler = function() return raise_len end
	 },
	 Tostring = {
	    handler = function() error(setmetatable({}, { __tostring=raise })) end
	 },
	 Ping = {
	    { direction='out', name='res', type='s' },
	    handler = function() return "pong" end
	 },
      },
      properties = {
	 Len = { access='read', type='ai', get=function() return raise_len end },
      },
   })

   out("len", res2str(call('Len')))
   out("tostring", res2str(call('Tostring')))
   out("get", res2str(call_intf(lsdb.PropIntf, 'Get', 'ss', S.intf, 'Len')))
   out("ping", res2str(call('Ping')))
   obj:unref()
end

-- an argument whose conversion raises must not leak the message: it
-- holds a reference to the bus, and a default bus is closed (and its
-- name released) only when the last reference to it is gone
function scenarios.raise_in_arg()
   local default = { new='default', user='default_user', system='default_system' }
   local name = S.name .. ".arg"
   local raise_len = setmetatable({}, { __len=function() error("boom") end })

   local function owned()
      return (cli:call('org.freedesktop.DBus', '/', 'org.freedesktop.DBus',
		       'GetNameOwner', 's', name))
   end

   do
      local b = lsdb.open(default[bus] or bus)
      b:request_name(name)
      out("owned", owned())
      out("call", (pcall(b.call, b, name, S.path, S.intf, 'M', 'ai', raise_len)))
      out("call_async", (pcall(b.call_async, b, function() end,
			       name, S.path, S.intf, 'M', 'ai', raise_len)))
      out("call_timeout", (pcall(b.call_timeout, b, 1e6, name, S.path, S.intf,
				 'M', 'ai', raise_len)))
      out("callr_timeout", (pcall(b.callr_timeout, b, 1e6, name, S.path, S.intf,
				  'M', 'ai', raise_len)))
      out("call_async_timeout", (pcall(b.call_async_timeout, b, 1e6, function() end,
				       name, S.path, S.intf, 'M', 'ai', raise_len)))
      out("emit_signal", (pcall(b.emit_signal, b, S.path, S.intf, 'Sig', 'ai', raise_len)))
      out("testmsg", (pcall(b.testmsg, b, 'ai', raise_len)))
   end

   collectgarbage(); collectgarbage()

   -- the bus daemon may see our call before the disconnect
   local released
   for _=1,100 do
      released = not owned()
      if released then break end
      cli:run(10*1000)
   end
   out("released", released)
end

if not scenarios[scenario] then
   error(fmt("unknown scenario %s", tostring(scenario)))
end

scenarios[scenario]()
out("done", true)
