--
-- busctl on the bus of a test connection
--
-- The tests use 'new' (sd_bus_open), which is the user or the system
-- bus depending on the environment. busctl can not be told to do the
-- same: it gets the address of the bus on which a name of the test
-- is owned.

local fmt = string.format

local M = {}

local function execute(cmd)
   local r = os.execute(cmd)
   return r == true or r == 0
end

local function sh_quote(s)
   return "'" .. s:gsub("'", "'\\''") .. "'"
end

M.available = execute("command -v busctl >/dev/null")

-- the addresses sd-bus may have chosen, see sd_bus_default(3)
local function addresses()
   local res = {}
   local function add(a)
      if a and a ~= "" then res[#res+1] = a end
   end
   add(os.getenv("DBUS_STARTER_ADDRESS"))
   add(os.getenv("DBUS_SESSION_BUS_ADDRESS"))
   local rt = os.getenv("XDG_RUNTIME_DIR")
   add(rt and rt ~= "" and fmt("unix:path=%s/bus", rt))
   add(os.getenv("DBUS_SYSTEM_BUS_ADDRESS"))
   add("unix:path=/run/dbus/system_bus_socket")
   return res
end

--- Find the bus on which name is owned
-- @param name bus name owned by a connection of the test
-- @return busctl command for that bus, nil if busctl does not reach it
function M.find(name)
   if not M.available then return nil end

   for _,a in ipairs(addresses()) do
      local cmd = fmt("busctl --address=%s", sh_quote(a))
      if execute(fmt("%s --timeout=2 call org.freedesktop.DBus / org.freedesktop.DBus "..
		     "GetNameOwner s %s >/dev/null 2>&1", cmd, name)) then
	 return cmd
      end
   end
end

return M
