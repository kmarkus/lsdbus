
if _VERSION < "Lua 5.3" then
   require("compat53")
end

local lsdbus = require "lsdbus.core"
local common = require("lsdbus.common")

lsdbus.proxy = require("lsdbus.proxy")
lsdbus.server = require("lsdbus.server")
lsdbus.error = require("lsdbus.error")
lsdbus.job = require("lsdbus.job")

-- luaexpat fallback: load lsdbus.expat when mxml is not compiled in
if lsdbus.xml_fromstr then
   lsdbus.xml_backend = "mxml"
else
   local ok, expat = pcall(require, "lsdbus.expat")
   if ok then
      lsdbus.xml_fromfile = expat.xml_fromfile
      lsdbus.xml_fromstr  = expat.xml_fromstr
      lsdbus.xml_backend  = "expat"
   end
end

lsdbus.PropIntf = 'org.freedesktop.DBus.Properties'

local fmt = string.format

--- Miscellaneous helpers

--- Find the given interface in a node table
-- return the interface if found
function lsdbus.find_intf(node, interface)
   for _,intf in ipairs(node.interfaces) do
      if intf.name == interface then
	 return intf
      end
   end
end

function lsdbus.throw(name, format, ...)
   error(name .."|"..fmt(format, ...), 2)
end

--- Parse an lsdbus string error back into name, msg
-- if unable to parse, returns nil
-- @param err string error
-- @return dbus error name
-- @return error message
function lsdbus.parse_err(err)
   return string.match(err, "([a-zA-Z_][a-zA-Z0-9_]*%.[a-zA-Z0-9_.]+)%s*|%s*(.*)")
end

--- Standard D-Bus interfaces, ignored during auto-resolution
--- unless explicitly specified.
local stdif = {
   ['org.freedesktop.DBus.Properties'] = true,
   ['org.freedesktop.DBus.Introspectable'] = true,
   ['org.freedesktop.DBus.Peer'] = true,
}

lsdbus.stdif = stdif

--- Find a unique proxy for a possibly incomplete (s, p, i) spec.
-- Empty strings are treated as wildcards resolved via introspection.
-- An exact service, path or interface name wins over longer names
-- containing it, a substring only matches if there is no exact name.
-- @param bus bus connection
-- @param s service name or substring
-- @param p object path, substring of one if not starting with '/', or ""
-- @param i interface name or substring or ""
-- @return true, proxy if a unique match is found
-- @return false, {{s,p,i},...} candidates otherwise
function lsdbus.find_proxy(bus, s, p, i)
   if s == "" then return false, {} end

   -- resolve service: try exact name, then substring match
   local srv
   local ret = bus:call('org.freedesktop.DBus', '/',
      'org.freedesktop.DBus', 'GetNameOwner', 's', s)
   if ret then
      srv = s
   else
      local _, names = bus:call('org.freedesktop.DBus', '/',
         'org.freedesktop.DBus', 'ListNames')
      local matches = {}
      for _, n in ipairs(names) do
         if n:sub(1, 1) ~= ':' and n:find(s, 1, true) then
            matches[#matches + 1] = n
         end
      end
      if #matches == 1 then
         srv = matches[1]
      else
         local cands = {}
         for _, n in ipairs(matches) do
            cands[#cands + 1] = { n, "", "" }
         end
         return false, cands
      end
   end

   -- introspect and collect matching (path, interface) pairs. an
   -- absolute path matches only exactly, a non-absolute one never
   local objects = common.introspect(bus, srv)
   local cands, exact = {}, {}

   for _, o in ipairs(objects) do
      local pmatch = false
      if p == "" then
         pmatch = true
      elseif o.path == p then
         pmatch = true
      elseif p:sub(1,1) ~= '/' and o.path:find(p, 1, true) then
         -- substring match only for non-absolute patterns (e.g. "Calendar" not "/org/gnome/Calendar")
         pmatch = true
      end

      if pmatch then
         for _, intf in ipairs(o.node.interfaces) do
            local imatch = false
            if i == "" then
               imatch = not stdif[intf.name]
            elseif intf.name == i then
               imatch = true
            elseif intf.name:find(i, 1, true) then
               imatch = true
            end
            if imatch then
               cands[#cands + 1] = { srv, o.path, intf.name }
               if intf.name == i then exact[#exact + 1] = cands[#cands] end
            end
         end
      end
   end

   -- an exact interface wins over longer names containing it
   if #exact > 0 then cands = exact end

   if #cands == 1 then
      return true, lsdbus.proxy.new(
         bus, cands[1][1], cands[1][2], cands[1][3])
   end

   return false, cands
end

-- Handles the GetNameOwner reply of watch_name. The pending call keeps
-- this handler alive until its reply, so the handler reaches the watch
-- (slot and w) only through the weak table ref, or it would keep both
-- alive. It lives outside watch_name so that it can not capture w.
local function watch_name_reply(ref, bus, name, callback, res, err)
   local slot, w = ref.slot, ref.w
   -- the watch has ended: collected (slot is nil), or unref'ed, which
   -- removes the slot's metatable
   if not getmetatable(slot) then return end
   w.query = nil
   if res ~= '__error__' then
      w.owner = res
   elseif err[1] ~= lsdbus.error.NAME_HAS_NO_OWNER then
      -- the owner is unknown, but with w.query cleared the match
      -- reports the next change
      lsdbus.throw(err[1], "GetNameOwner %s: %s", name, err[2])
   end
   callback(bus, name, w.owner)
end

local weak = { __mode = 'v' }

--- Watch the owner of a bus name.
-- Calls callback(bus, name, owner) with the current owner and then on
-- every change of it. owner is the unique name of the owner, or nil if
-- the name has none. All calls, the first one included, come from the
-- event loop, so it must run for the watch to report anything. If the
-- owner can not be queried (other than NameHasNoOwner), the error is
-- raised in the event loop, and callback is first called on the next
-- change of the owner.
-- @param bus bus connection
-- @param name bus name to watch
-- @param callback function(bus, name, owner)
-- @return match slot, the watch ends when it is unref'ed or collected
function lsdbus.watch_name(bus, name, callback)
   assert(type(name)=='string', "missing or invalid name arg")
   assert(type(callback)=='function', "missing or invalid callback arg")
   -- also keeps quotes out of the match rule below
   if not lsdbus.service_name_is_valid(name) then
      error(fmt("invalid bus name %s", name), 2)
   end

   -- the watch's state: the current owner and, until its reply has
   -- been handled, the GetNameOwner call (query). Only the match
   -- callback holds it. A call pending when the watch ends stays so
   -- until its reply, which is then ignored.
   local w = {}

   -- arg0 and sender spare wake-ups for other names and senders
   local match = fmt("type='signal',sender='org.freedesktop.DBus',"..
		     "path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',"..
		     "member='NameOwnerChanged',arg0='%s'", name)

   local slot = bus:match(match, function(_, sender, _, _, _, _, _, new_owner)
      -- the match's sender= is no protection: the bus applies it only
      -- to broadcasts, and sd-bus does not check a well-known sender
      -- itself. A NameOwnerChanged sent to this connection directly,
      -- or delivered for another match, would reach here from any
      -- peer. The bus sets sender, so this check can not be faked.
      if sender ~= 'org.freedesktop.DBus' then return end
      -- the bus delivers in order, so the query reply reflects every
      -- change signalled before it
      if w.query then return end
      w.owner = new_owner ~= "" and new_owner or nil
      callback(bus, name, w.owner)
   end)

   local ref = setmetatable({ slot = slot, w = w }, weak)
   local function on_reply(_, res, err)
      watch_name_reply(ref, bus, name, callback, res, err)
   end

   -- query only after subscribing, so no change in between is lost.
   -- No timeout: sd-bus fails an expired call even if its reply is
   -- queued, e.g. after the loop was blocked longer than the timeout
   local ok, query = pcall(bus.call_async_timeout, bus, math.huge, on_reply,
			   'org.freedesktop.DBus', '/org/freedesktop/DBus',
			   'org.freedesktop.DBus', 'GetNameOwner', 's', name)
   if not ok then
      slot:unref()
      error(query, 0)
   end
   w.query = query

   return slot
end

-- backwards compat
lsdbus.tovariant = common.tovariant
lsdbus.tovariant2 = common.tovariant2

return lsdbus
