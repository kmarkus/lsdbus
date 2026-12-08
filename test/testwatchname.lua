local lu=require("luaunit")
local lsdb = require("lsdbus")
local fmt = string.format

local testconfig = debug.getregistry()['lsdbus.testconfig']

-- the peers must be separate connections to the same bus
local peer_bus = { default='new', default_system='system', default_user='user' }

local DBUS = 'org.freedesktop.DBus'
local DBUS_PATH = '/org/freedesktop/DBus'
local NAME_FLAG_ALLOW_REPLACEMENT = 1
local NAME_FLAG_REPLACE_EXISTING = 2

local TestWatchName = {}

local b, peer, slots, name, calls
local cnt = 0

local function open_peer()
   return lsdb.open(peer_bus[testconfig.bus] or testconfig.bus)
end

-- dispatch until cond() holds or the deadline (~2s) has passed
local function run_until(cond)
   for _=1,20 do
      if cond() then return true end
      b:run(100*1000)
   end
   return cond()
end

-- the sender of a signal is the unique name of the connection that
-- emitted it: a reference that does not rely on GetNameOwner
local function unique_name(bus)
   local res
   local s = b:match_signal(nil, '/testwatchname', 'lsdbus.test.watchname', 'Probe',
			    function(_, sender) res = sender end)
   bus:emit_signal('/testwatchname', 'lsdbus.test.watchname', 'Probe')
   -- a new connection only sends the signal once it is running, which
   -- a synchronous call ensures
   bus:call(DBUS, DBUS_PATH, DBUS, 'GetId')
   lu.assert_true(run_until(function() return res end))
   s:unref()
   return res
end

local function request_name(bus, n, flags)
   local ok, ret = bus:call(DBUS, DBUS_PATH, DBUS, 'RequestName', 'su', n, flags)
   lu.assert_true(ok)
   lu.assert_equals(ret, 1) -- DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER
end

local function watch(bus)
   bus = bus or b
   slots[#slots+1] = lsdb.watch_name(bus, name, function(cb_bus, n, owner)
      -- the event loop only prints an error raised here, the test then
      -- misses this call
      lu.assert_equals(cb_bus, bus)
      calls[#calls+1] = { n, owner }
   end)
end

-- wait until the callback has been called n times
local function wait_calls(n)
   lu.assert_true(run_until(function() return #calls >= n end))
end

-- a bus that runs change() between watch_name's subscribing (match)
-- and querying (call_async_timeout): the signals of these changes
-- reach b before the query reply
local function racy_bus(change)
   return {
      match = function(_, ...) return b:match(...) end,
      call_async_timeout = function(_, ...)
	 change()
	 return b:call_async_timeout(...)
      end,
   }
end

-- a bus that collects the errors raised by watch_name's callbacks in
-- errs, which the event loop would only print
local function capturing_bus(errs)
   local function capture(cb)
      return function(...)
	 local ok, err = pcall(cb, ...)
	 if not ok then errs[#errs+1] = err end
      end
   end
   return {
      match = function(_, rule, cb) return b:match(rule, capture(cb)) end,
      call_async_timeout = function(_, usec, cb, ...)
	 return b:call_async_timeout(usec, capture(cb), ...)
      end,
   }
end

-- replies arrive in order: once a watch started now has called back,
-- the replies to all earlier queries, and the signals before them,
-- have been handled
local function sync()
   local done = false
   local s = lsdb.watch_name(b, name, function() done = true end)
   lu.assert_true(run_until(function() return done end))
   s:unref()
end

-- the number of entries in lsdbus' slot table
local function slot_entries()
   local n = 0
   for _ in pairs(debug.getregistry()['lsdbus.slot_table'] or {}) do n = n + 1 end
   return n
end

-- slot_entries() once all garbage has been collected
local function slot_count()
   local n
   repeat
      local prev = n
      collectgarbage()
      n = slot_entries()
   until n == prev
   return n
end

function TestWatchName:setup()
   b = lsdb.open(testconfig.bus)
   peer = open_peer()
   slots = {}
   calls = {}
   -- a fresh name per test, so names left over from a previous run
   -- (luaunit -r) can not interfere
   cnt = cnt + 1
   name = fmt("lsdbus.test.watchname.n%d_%d", os.time(), cnt)
end

function TestWatchName:teardown()
   for _,s in ipairs(slots) do
      s:unref()
   end
   peer = nil
   b = nil
   -- close the peer connections, or they pile up over repeated runs
   collectgarbage("restart")
   collectgarbage()
end

function TestWatchName:TestNoOwner()
   watch()
   -- the first call comes from the event loop too
   lu.assert_equals(calls, {})
   wait_calls(1)
   lu.assert_equals(calls, { { name, nil } })
end

function TestWatchName:TestInitialOwner()
   local peer_uname = unique_name(peer)
   peer:request_name(name)
   watch()
   wait_calls(1)
   lu.assert_equals(calls, { { name, peer_uname } })
end

function TestWatchName:TestAcquireRelease()
   local peer_uname = unique_name(peer)
   watch()
   -- change the owner only after the first call: before it, the bus
   -- may change it before or after answering the query
   wait_calls(1)

   peer:request_name(name)
   wait_calls(2)
   lu.assert_equals(calls[2], { name, peer_uname })

   peer:release_name(name)
   wait_calls(3)
   lu.assert_equals(calls, { { name, nil }, { name, peer_uname }, { name, nil } })
end

function TestWatchName:TestReplace()
   local peer2 = open_peer()
   local peer_uname, peer2_uname = unique_name(peer), unique_name(peer2)
   watch()
   wait_calls(1)

   request_name(peer, name, NAME_FLAG_ALLOW_REPLACEMENT)
   wait_calls(2)
   request_name(peer2, name, NAME_FLAG_REPLACE_EXISTING)
   wait_calls(3)

   lu.assert_equals(calls, { { name, nil }, { name, peer_uname }, { name, peer2_uname } })
end

function TestWatchName:TestOtherName()
   local peer2 = open_peer()
   local peer_uname = unique_name(peer)
   watch()
   wait_calls(1)

   -- signals arrive in order: by the time the watched name's change is
   -- reported, the other one's (by another owner) would have been too
   peer2:request_name(name .. "_other")
   peer:request_name(name)
   wait_calls(2)
   lu.assert_equals(calls, { { name, nil }, { name, peer_uname } })
end

-- as for a match callback, an error does not end the watch
function TestWatchName:TestCallbackRaises()
   local peer_uname = unique_name(peer)
   local errs, raised = {}, false
   slots[#slots+1] = lsdb.watch_name(capturing_bus(errs), name, function(_, n, owner)
      if not raised then
	 raised = true
	 error("cb failed", 0)
      end
      calls[#calls+1] = { n, owner }
   end)
   lu.assert_true(run_until(function() return raised end))
   lu.assert_equals(errs, { "cb failed" })

   peer:request_name(name)
   wait_calls(1)
   lu.assert_equals(calls, { { name, peer_uname } })
end

function TestWatchName:TestSignalCallbackRaises()
   local peer_uname = unique_name(peer)
   local errs = {}
   slots[#slots+1] = lsdb.watch_name(capturing_bus(errs), name, function(_, n, owner)
      calls[#calls+1] = { n, owner }
      if #calls == 2 then error("cb failed", 0) end
   end)
   wait_calls(1)

   peer:request_name(name)
   wait_calls(2)
   lu.assert_equals(errs, { "cb failed" })
   peer:release_name(name)
   wait_calls(3)
   lu.assert_equals(calls, { { name, nil }, { name, peer_uname }, { name, nil } })
end

-- only the bus itself reports owner changes
function TestWatchName:TestForgedSignal()
   local peer_uname = unique_name(peer)
   -- a rule without sender lets the forged signal reach this connection
   slots[#slots+1] = b:match("type='signal',member='NameOwnerChanged'", function() end)
   watch()
   wait_calls(1)

   peer:emit_signal(DBUS_PATH, DBUS, 'NameOwnerChanged', 'sss', name, '', ':1.9999')
   -- the bus forwards peer's messages in order: the real change comes
   -- after the forged one
   peer:request_name(name)
   wait_calls(2)
   lu.assert_equals(calls, { { name, nil }, { name, peer_uname } })
end

-- the query reply already reflects the changes before it, so their
-- signals are not reported
function TestWatchName:TestChangesBeforeReply()
   local peer2 = open_peer()
   local peer2_uname = unique_name(peer2)

   watch(racy_bus(function()
      peer:request_name(name)
      peer:release_name(name)
      peer2:request_name(name)
   end))
   wait_calls(1)
   lu.assert_equals(calls, { { name, peer2_uname } })

   -- a live change behind the signals of the earlier ones
   peer2:release_name(name)
   wait_calls(2)
   lu.assert_equals(calls, { { name, peer2_uname }, { name, nil } })
end

function TestWatchName:TestCycleBeforeReply()
   local peer_uname = unique_name(peer)

   watch(racy_bus(function()
      peer:request_name(name)
      peer:release_name(name)
   end))
   wait_calls(1)
   lu.assert_equals(calls, { { name, nil } })

   peer:request_name(name)
   wait_calls(2)
   lu.assert_equals(calls, { { name, nil }, { name, peer_uname } })
end

function TestWatchName:TestOwnerCycleBeforeReply()
   local peer2 = open_peer()
   local peer_uname = unique_name(peer)
   request_name(peer, name, NAME_FLAG_ALLOW_REPLACEMENT)

   -- peer2 takes the name over, peer waits in the queue and gets it back
   watch(racy_bus(function()
      request_name(peer2, name, NAME_FLAG_REPLACE_EXISTING)
      peer2:release_name(name)
   end))
   wait_calls(1)
   lu.assert_equals(calls, { { name, peer_uname } })

   peer:release_name(name)
   wait_calls(2)
   lu.assert_equals(calls, { { name, peer_uname }, { name, nil } })
end

-- assert that an ended watch, called back count() times, stays silent
-- through its reply and an owner change
local function assert_silent(count)
   sync()
   peer:request_name(name)
   sync()
   lu.assert_equals(count(), 0)
end

function TestWatchName:TestUnrefBeforeReply()
   local n = 0
   lsdb.watch_name(b, name, function() n = n + 1 end):unref()
   assert_silent(function() return n end)
end

function TestWatchName:TestCollectedBeforeReply()
   local n = 0
   -- in a function of its own, so no stack slot keeps the watch
   local function start()
      lsdb.watch_name(b, name, function() n = n + 1 end)
   end
   start()
   collectgarbage()
   assert_silent(function() return n end)
end

-- the query has no timeout, so a loop blocked longer than the bus'
-- call timeout does not fail it. sd-bus would, even with the reply
-- already queued, as it handles timeouts before queued messages.
function TestWatchName:TestQuerySurvivesBlockedLoop()
   local peer_uname = unique_name(peer)
   local t = b:get_method_call_timeout()
   b:set_method_call_timeout(100*1000)
   local sent = {}
   local bus = {
      match = function(_, ...) return b:match(...) end,
      call_async_timeout = function(_, usec, ...)
	 sent[#sent+1] = usec
	 return b:call_async_timeout(usec, ...)
      end,
   }
   watch(bus)
   -- peer does not dispatch: the call blocks b until its timeout
   local ok, err = b:call(peer_uname, '/', 'lsdbus.test', 'Hang')
   b:set_method_call_timeout(t)
   lu.assert_false(ok)
   lu.assert_equals(err[1], lsdb.error.TIMEOUT)
   wait_calls(1)
   lu.assert_equals(calls, { { name, nil } })

   peer:request_name(name)
   wait_calls(2)
   lu.assert_equals(calls, { { name, nil }, { name, peer_uname } })
   lu.assert_equals(sent, { math.huge })
end

-- a failed query raises, the watch reports the changes after it
function TestWatchName:TestQueryFails()
   local peer_uname = unique_name(peer)
   local errs = {}
   local bus = capturing_bus(errs)
   local call_async_timeout = bus.call_async_timeout
   bus.call_async_timeout = function(self, usec, cb, dest, path, intf, _, ...)
      return call_async_timeout(self, usec, cb, dest, path, intf, 'NoSuchMethod', ...)
   end
   slots[#slots+1] = lsdb.watch_name(bus, name, function(_, n, owner)
      calls[#calls+1] = { n, owner }
   end)
   lu.assert_true(run_until(function() return #errs == 1 end))
   local ename, emsg = lsdb.parse_err(errs[1])
   lu.assert_equals(ename, lsdb.error.UNKNOWN_METHOD)
   lu.assert_str_contains(emsg, fmt("GetNameOwner %s: ", name))
   lu.assert_equals(calls, {})

   peer:request_name(name)
   wait_calls(1)
   lu.assert_equals(calls, { { name, peer_uname } })
end

-- ended watches leave no slot behind, their pending calls included
function TestWatchName:TestEndedLeaveNoSlots()
   local before = slot_count()
   lsdb.watch_name(b, name, function() end):unref()
   local function start()
      lsdb.watch_name(b, name, function() end)
   end
   start()
   collectgarbage()
   sync()
   lu.assert_equals(slot_count(), before)
end

function TestWatchName:TestQueryNotSent()
   local bus = {
      match = function(_, ...) return b:match(...) end,
      call_async_timeout = function() error("call_async failed", 0) end,
   }
   -- the GC would remove the match too: rule it out
   collectgarbage("stop")
   local before = slot_entries()
   lu.assert_error_msg_equals("call_async failed", lsdb.watch_name, bus, name, function() end)
   lu.assert_equals(slot_entries(), before)
end

function TestWatchName:TestInvalidArgs()
   lu.assert_error_msg_contains("invalid name arg", lsdb.watch_name, b, nil, function() end)
   lu.assert_error_msg_contains("invalid callback arg", lsdb.watch_name, b, name)
   -- libsystemd < 246 does not validate names
   if lsdb.service_name_is_valid("") then return end
   for _,n in ipairs{ "", "1bad..name", "a.b',arg1='x" } do
      lu.assert_error_msg_contains("invalid bus name", lsdb.watch_name, b, n, function() end)
   end
end

return TestWatchName
