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

if not scenarios[scenario] then
   error(fmt("unknown scenario %s", tostring(scenario)))
end

scenarios[scenario]()
out("done", true)
