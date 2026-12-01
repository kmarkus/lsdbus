local lu = require("luaunit")
local lsdb = require("lsdbus")
local fmt = string.format

local testconf = debug.getregistry()['lsdbus.testconfig']

--- the lsdb-* command line tools, run from the source tree

local TestTools = {}

-- the tools open a connection of their own
local own_bus = { default='new', default_system='system', default_user='user' }
local bus = own_bus[testconf.bus] or testconf.bus
local bus_flag = { new="", user="-u", system="-s" }

local dir = debug.getinfo(1, 'S').source:match("^@(.*/)") or "./"

-- the interpreter running the tests, for the tools
local lua_bin = "lua"
if arg then
   local i = 0
   while arg[i-1] do i = i - 1 end
   if i < 0 then lua_bin = arg[i] end
end

local function sh_quote(s)
   return "'" .. s:gsub("'", "'\\''") .. "'"
end

-- run a tool with args, return true if it exits with 0
local function run_tool(tool, ...)
   local path = dir .. "../tools/" .. tool
   local f = io.open(path)
   if not f then lu.skip(fmt("no %s", path)) end
   f:close()

   -- the tools need uutils
   for _, m in ipairs{ "utils", "ansicolors", "prettytable" } do
      if not pcall(require, m) then lu.skip(fmt("no %s module", m)) end
   end

   local setpath = fmt("package.path=%q package.cpath=%q", package.path, package.cpath)
   local args = {}
   for i, a in ipairs({...}) do args[i] = sh_quote(a) end
   local r = os.execute(fmt("%s -e %s %s %s %s -C >/dev/null", lua_bin, sh_quote(setpath),
			    sh_quote(path), table.concat(args, " "), bus_flag[bus]))
   return r == true or r == 0
end

-- only tables, booleans and numbers are evaluated as Lua
function TestTools:TestEmitArgs()
   local b = lsdb.open(bus)
   local got
   local slot = b:match_signal(nil, "/tools", "lsdbus.test.tools0", "Sig",
			       function(_, _, _, _, _, ...) got = {...} end)

   local function emit(...)
      got = nil
      lu.assert_true(run_tool("lsdb-emit", "/tools,lsdbus.test.tools0,Sig", ...))
      for _=1,100 do
	 if got then break end
	 b:run(10*1000)
      end
      return got
   end

   lu.assert_equals(emit("sss", "room2", "untrue", "1e"), { "room2", "untrue", "1e" })
   lu.assert_equals(emit("idb", " -12 ", "1.5", "true"), { -12, 1.5, true })
   lu.assert_equals(emit("a{si}", "{a=1}"), { { a=1 } })
   slot:unref()
end

function TestTools:TestInfoList()
   lu.assert_true(run_tool("lsdb-info", "list"))
end

return TestTools
