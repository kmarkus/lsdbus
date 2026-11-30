--
-- watch-name: follow a service as it appears, restarts and vanishes
--
-- Demonstrates: lsdbus.watch_name. A client attaches to the current
-- owner of a bus name (here: a proxy plus a Ping) and drops it when the
-- owner goes away. The proxy is bound to the owner's unique name, so
-- it never talks to a restarted instance by accident.
--
--   lua watch-name.lua                 -- watches lsdbus.mini on the user bus
--
-- then start, stop (Ctrl+C) and restart mini-server.lua in another
-- terminal. For "replaced", queue a standby for the name while
-- mini-server.lua runs, then stop mini-server.lua: the bus hands the
-- name to the standby without a gap.
--
--   lua -e 'local lsdb = require("lsdbus"); local b = lsdb.open("user")
--     b:call("org.freedesktop.DBus", "/org/freedesktop/DBus",
--            "org.freedesktop.DBus", "RequestName", "su", "lsdbus.mini", 0)
--     local sig = b:add_signal(lsdb.SIGINT, function() b:exit_loop() end)
--     b:loop()'
--
-- The same for a system service, e.g. the Bluetooth daemon:
--
--   lua watch-name.lua system org.bluez
--   sudo systemctl restart bluetooth

local lsdb = require("lsdbus")

local bus_name, name = arg[1] or 'user', arg[2] or 'lsdbus.mini'

-- org.freedesktop.DBus.Peer is answered by every D-Bus connection, so
-- the proxy needs no introspection and works for any service
local peer_if = {
   name = "org.freedesktop.DBus.Peer",
   methods = { Ping = {} },
}

local b = lsdb.open(bus_name)
local current -- unique name of the current owner, nil while there is none
local peer    -- proxy to the current owner
local initial = true -- the first call reports the owner at the start

-- attach to a new owner, return a description of it
local function attach(bus, owner)
   local ok, pid = bus:call('org.freedesktop.DBus', '/org/freedesktop/DBus',
			    'org.freedesktop.DBus', 'GetConnectionUnixProcessID',
			    's', owner)
   peer = lsdb.proxy.new(bus, owner, "/", peer_if)
   -- the owner may already be gone again: the watch then reports it next
   local ping_ok = pcall(peer, 'Ping')
   return string.format("%s (pid %s), ping %s", owner, ok and pid or "?",
			ping_ok and "ok" or "failed")
end

local function on_owner(bus, n, owner)
   if initial then
      initial = false
      print(n .. ": " .. (owner and "running, " .. attach(bus, owner) or "not running"))
   elseif owner and current then
      -- taken over without a gap, e.g. RequestName with REPLACE_EXISTING
      print(string.format("%s: replaced, %s -> %s", n, current, attach(bus, owner)))
   elseif owner then
      print(string.format("%s: appeared, %s", n, attach(bus, owner)))
   elseif current then
      print(string.format("%s: vanished, %s is gone", n, current))
      peer = nil
   end
   current = owner
end

print("watching " .. name .. " on the " .. bus_name .. " bus (Ctrl+C to exit)")
-- keep the slot: the watch ends when it is collected
local watch = lsdb.watch_name(b, name, on_owner)
local sig = b:add_signal(lsdb.SIGINT, function() b:exit_loop() end)
b:loop()
