-- math.type, also when required without lsdbus
if _VERSION < "Lua 5.3" then
   require("compat53")
end

local M = {}

local lsdb = require("lsdbus.core")
local concat = table.concat
local fmt = string.format

--- recursively enumerate all object paths and their interfaces
-- the result is of the following form
-- { { path=PATH, node=NODE }, ... }
-- @bus
-- @service service name
-- @return table of interfaces
function M.introspect(bus, service)
   local res = {}

   local function _introspect(path)
      local ret, xml = bus:call(service, path or '/',
				'org.freedesktop.DBus.Introspectable', 'Introspect')
      if not ret then
	 error(fmt("introspecting %s failed: %s", service, xml[2]))
      end

      local node = lsdb.xml_fromstr(xml)

      if #node.interfaces > 0 then
	 res[#res+1] = { path=(path or '/'), node=node }
      end

      for _,subnode in ipairs(node.nodes) do
	 local nextpath = (path or '') ..'/'..subnode
	 _introspect(nextpath)
      end
   end
   _introspect()
   return res
end

--- Generate a human readable method signature
-- @name name of the method
-- @mtab method introspection table
-- @return string method signature
function M.met_tostr(name, mtab)
   local iargs, oargs = {}, {}

   for _,arg in ipairs(mtab) do
      if arg.direction == 'in' then
	 iargs[#iargs+1] = fmt("%s[%s]", arg.name, arg.type)
      end

      if arg.direction =='out' then
	 oargs[#oargs+1] = fmt("%s[%s]", arg.name, arg.type)
      end
   end
   if #oargs == 0 then
      return fmt("%s(%s)", name, concat(iargs, ", "))
   else
      return fmt("%s(%s) -> %s", name, concat(iargs, ", "), concat(oargs, ', '))
   end
end

function M.prop_tostr(name, ptab)
   return fmt("%s[%s] %s", name, ptab.type, ptab.access)
end

function M.sig_tostr(name, stab)
   local args = {}
   for _,arg in ipairs(stab) do
      args[#args+1] = fmt("%s[%s]", arg.name, arg.type)
   end
   if #args == 0 then
      return name
   else
      return fmt("%s(%s)", name, concat(args, ", "))
   end
end

function M.met2its(mtab)
   local i = {}
   for _,a in ipairs(mtab or {}) do
      if a.direction=='in' then i[#i+1] = a.type end
   end
   return concat(i)
end

function M.met2ots(mtab)
   local o = {}
   for _,a in ipairs(mtab or {}) do
      if a.direction=='out' then o[#o+1] = a.type end
   end
   return concat(o)
end

function M.met2names(mtab)
   local function concat2(tab, sep, lastsep)
      if #tab == 0 then return "" end
      return concat(tab, sep) .. lastsep
   end
   local nin, nout = {}, {}
   for _,m in ipairs(mtab or {}) do
      if not m.name then error("missing argument name") end
      if m.direction=='in' then
	 nin[#nin+1] = m.name
      elseif m.direction=='out' then
	 nout[#nout+1] = m.name
      end
   end
   return concat2(nin, '\0', '\0') .. concat2(nout, '\0', '\0\0')
end

function M.signal2ts(stab)
   local s = {}
   for _,arg in ipairs(stab or {}) do s[#s+1] = arg.type end
   return concat(s)
end

function M.signal2names(stab)
   local names = {}
   for _,arg in ipairs(stab or {}) do
      if not arg.name then error("missing argument name") end
      names[#names+1] = arg.name
   end
   return concat(names, '\0') .. '\0\0'
end

--- check the direction of method arg i
-- @return error message, or nil if valid
function M.check_dir(name, i, dir)
   if type(dir) ~= 'string' then
      return fmt("method %s, arg %i: invalid direction: expected string, got %s", name, i, type(dir))
   end
   if dir ~= 'in' and dir ~= 'out' then
      return fmt("method %s, arg %i: invalid direction %s", name, i, dir)
   end
end

function M.check_intf(intf)
   local function err(format, ...) error(fmt(format, ...)) end

   local function check_name(what, name)
      if type(name) ~= 'string' then
	 err("%s name: expected string, got %s", what, type(name))
      end
   end

   local function check_mtab(name, mtab)
      check_name("method", name)
      if type(mtab) ~= 'table' then
	 err("method %s: expected table, got %s", name, type(mtab))
      end
      if type(mtab.handler) ~= 'function' then
	 err("method %s: invalid handler: expected function, got %s", name, type(mtab.handler))
      end

      for i,arg in ipairs(mtab) do
	 local e = M.check_dir(name, i, arg.direction)
	 if e then error(e) end
	 if type(arg.name) ~= 'string' then
	    err("method %s, arg %i: invalid name: expected string, got %s", name, i, type(arg.name))
	 end
	 if type(arg.type) ~= 'string' then
	    err("method %s: arg %i: invalid type: expected string, got %s", name, i, type(arg.type))
	 end
      end
   end

   local function check_ptab(name, ptab)
      check_name("property", name)
      if type(ptab) ~= 'table' then
	 err("property %s: expected table, got %s", name, type(ptab))
      end

      if type(ptab.access) ~= 'string' then
	 err("property %s: invalid access: expected string got %s", name, type(ptab.access))
      end

      if type(ptab.type) ~= 'string' then
	 err("property %s: invalid type: expected string got %s", name, type(ptab.type))
      end

      if ptab.access ~= 'read' and ptab.access ~= 'write' and ptab.access ~= 'readwrite' then
	 err("property %s: invalid access %s", name, ptab.access)
      end

      if ptab.access == 'read' or ptab.access == 'readwrite' then
	 if type(ptab.get) ~= 'function' then
	    err("property %s: invalid get: expected function got %s", name, type(ptab.get))
	 end
      end
      if ptab.access == 'write' or ptab.access == 'readwrite' then
	 if type(ptab.set) ~= 'function' then
	    err("property %s: invalid set: expected function got %s", name, type(ptab.set))
	 end
      end
   end

   local function check_stab(name, stab)
      check_name("signal", name)
      if type(stab) ~= 'table' then
	 err("signal %s: expected table, got %s", name, type(stab))
      end

      for i,arg in ipairs(stab) do
	 if type(arg.name) ~= 'string' then
	    err("signal %s, arg %i: invalid name: expected string, got %s", name, i, type(arg.name))
	 end
	 if type(arg.type) ~= 'string' then
	   err("signal %s, arg %i: invalid type: expected string, got %s", name, i, type(arg.type))
	 end
      end
   end

   assert(type(intf) == 'table', "invalid interface, expected table")

   if type(intf.name) ~= 'string' then
      err("invalid name: expected string, got %s", type(intf.name))
   end

   -- methods
   if intf.methods ~= nil and type(intf.methods) ~= 'table' then
      err("invalid methods: expected table, got %s", type(intf.methods))
   else
      for n,mtab in pairs(intf.methods or {}) do check_mtab(n, mtab) end
   end

   -- properties
   if intf.properties ~= nil and type(intf.properties) ~= 'table' then
      err("invalid properties: expected table, got %s", type(intf.properties))
   else
      for n,ptab in pairs(intf.properties or {}) do check_ptab(n, ptab) end
   end

   -- signals
   if intf.signals ~= nil and type(intf.signals) ~= 'table' then
      err("invalid signals: expected table, got %s", type(intf.signals))
   else
      for n,stab in pairs(intf.signals or {}) do check_stab(n, stab) end
   end

   return true
end

--- encode an arbitrary Lua datastructure into a lsdb variant table
-- the value returned from this function can be directly passed as a
-- second argument after a 'v' parameter.
-- example
--   utils.pp(tovariant{a=1,b={foo='hi'}}) -> {"a{sv}",{a={"x",1},b={"a{sv}",{foo={"s","hi"}}}}}
-- roundtrip:
--   utils.pp(b:testmsg('v', tovariant{a=1,b={foo='hi'}})) -> {a=1,b={foo="hi"}}
--
-- @param val value to encode
-- @return lsdbus variant table
function M.tovariant(val)
   local function is_array(t)
      -- an empty table is encoded as an (empty) dict a{sv}, which is
      -- what the vast majority of D-Bus APIs expect
      if next(t) == nil then return false end
      for k in pairs(t) do
	 if math.type(k) ~= 'integer' then return false end
      end
      return true
   end

   local typ = type(val)

   if typ == 'number' then
      if math.type(val) == 'integer' then
	 return { 'x', val }
      else
	 return { 'd', val }
      end
   elseif typ == 'string' then
      return { 's', val }
   elseif typ == 'boolean' then
      return { 'b', val }
   elseif typ == 'table' then
      if is_array(val) then
	 local res = {}
	 for i,v in pairs(val) do res[i] = M.tovariant(v) end
	 return { 'a{iv}', res }
      else
	 local res = {}
	 for k,v in pairs(val) do res[k] = M.tovariant(v) end
	 return { 'a{sv}', res }
      end
   elseif typ == 'cdata' then
      -- LuaJIT: tostring renders 64bit integers as <digits>ULL / <digits>LL
      local s = tostring(val)
      if s:sub(-3) == 'ULL' then return { 't', val }
      elseif s:sub(-2) == 'LL' then return { 'x', val }
      else error(fmt("unsupported cdata type %s", s)) end
   else
      error(string.format("unsupported type %s", typ))
   end
end

--- encode an arbitrary Lua datastructure into a lsdb variant table
--- but only return the actual variant table, not the typestr.
-- This is useful to return variants from property get/set or methods
-- where the variant typestr is already added by the server method.
function M.tovariant2(val)
   local r = M.tovariant(val)
   return r[2]
end

--- encode a Lua value for the D-Bus type t if t is a variant type
-- supported are v, av, a{sv} and a{iv}; other types are returned
-- unchanged.
-- @param t D-Bus type string of a single complete type
-- @param v value to encode
-- @return encoded value
function M.encode_variant(t, v)
   if t == "a{sv}" or t == "a{iv}" or t == "av" then
      return M.tovariant2(v)
   elseif t == "v" then
      return M.tovariant(v)
   end
   return v
end

--- split a D-Bus signature into its complete types
-- example: split_sig("sa{sv}(ii)") -> { "s", "a{sv}", "(ii)" }
-- @param sig signature string
-- @return table of complete type strings
function M.split_sig(sig)
   local res, pos = {}, 1

   local function complete()
      local c = sig:sub(pos, pos)
      pos = pos + 1
      if c == 'a' then
	 complete()
      elseif c == '(' or c == '{' then
	 local close = (c == '(') and ')' or '}'
	 while sig:sub(pos, pos) ~= close do
	    if pos > #sig then error(fmt("invalid signature %s", sig), 0) end
	    complete()
	 end
	 pos = pos + 1
      elseif c == '' then
	 error(fmt("invalid signature %s", sig), 0)
      end
   end

   while pos <= #sig do
      local start = pos
      complete()
      res[#res+1] = sig:sub(start, pos-1)
   end
   return res
end

return M
