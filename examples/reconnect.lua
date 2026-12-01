--
-- reconnect: keep a service running across bus daemon restarts
--
-- Demonstrates: handling a lost bus connection. b:loop() raises an
-- org.freedesktop.DBus.Error.Disconnected error when the connection
-- is lost (e.g. the bus daemon restarted). A lost connection can not
-- be reopened, so open a new one and set everything up again.
--
-- The simpler alternative is to let the error end the process and
-- have the supervisor restart it (systemd: Restart=on-failure).
--
--   lua reconnect.lua [user|system] [name]
--   kill -SIGTERM <pid>   # exit

local lsdb = require("lsdbus")

io.stdout:setvbuf("line") -- log right away also when piped (journal)

local bus_type, name = arg[1] or 'user', arg[2] or 'lsdbus.reconnect'
local max_attempts = 10 -- give up when the bus does not come back
local retry_delay = 0.5 -- seconds

-- open a bus connection, retrying while the bus daemon is down
local function connect()
   local err
   for _=1,max_attempts do
      local ok, b = pcall(lsdb.open, bus_type)
      if ok then return b end
      err = b
      os.execute("sleep " .. retry_delay)
   end
   error("giving up: " .. err, 0)
end

-- set up everything that belongs to one connection and run the loop.
-- returns when stopped by a signal, raises when the bus is lost.
local function serve(b)
   b:request_name(name)
   local function stop() b:exit_loop() end
   local sigterm = b:add_signal(lsdb.SIGTERM, stop)
   local sigint = b:add_signal(lsdb.SIGINT, stop)
   print("serving " .. name)
   b:loop()
end

while true do
   local b = connect()
   local ok, err = pcall(serve, b)
   if ok then break end
   -- anything else than a lost connection is a real error
   if b:state() then error(err, 0) end
   print("bus connection lost, reconnecting")
   b = nil
   -- free the old connection and its event sources: the sources'
   -- callbacks hold the bus until their finalizers ran, so twice
   collectgarbage()
   collectgarbage()
end
print("stopped")
