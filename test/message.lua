local lu=require("luaunit")
local lsdb = require("lsdbus")

local testconf = debug.getregistry()['lsdbus.testconfig']

local unpack = table.unpack or unpack

local b = lsdb.open(testconf.bus)

local srv, obj, intf, met =  'org.lsdb', '/obj', 'org.lsdb', 'met'

TestMsg = {}

function TestMsg:TestBasic()
   local teststr = "a simple string"
   local ret = b:testmsg('s', teststr)
   lu.assert_equals(ret, teststr)
end

function TestMsg:TestMultiBasic()
   local args = { 33, "banana", 3.14, true }
   local ret = { b:testmsg("usdb", unpack(args)) }
   lu.assert_equals(ret, args)
end

function TestMsg:TestInts()
   local args = { 1, 2, 3, 4, 5, 6, 7, 8.001 }
   local ret = { b:testmsg("ynqiuxtd", unpack(args)) }
   lu.assert_equals(ret, args)
end

function TestMsg:TestNegInts()
   local args = { -1, -22, -33, -44.444 }
   local ret = { b:testmsg("nixd", unpack(args)) }
   lu.assert_equals(ret, args)
end

-- Values beyond 32 bit but within 2^53 must survive as plain numbers.
-- Where lua_Integer is 32 bit wide (Lua 5.1 and LuaJIT on 32 bit
-- targets) these used to be rejected on input and truncated on output.
function TestMsg:TestWideInts()
   local ret = { b:testmsg("uuxxxttt", 2147483648, 4294967295, -2147483649,
                           5000000000, -5000000000, 9007199254740992,
                           4294967296, 5000000000) }
   lu.assert_equals(ret, { 2147483648, 4294967295, -2147483649, 5000000000,
                           -5000000000, 9007199254740992, 4294967296, 5000000000 })
end

-- NaN is no integer, in any integer slot
function TestMsg:TestNaNInt()
   for _,t in ipairs{ 'y', 'n', 'q', 'i', 'u', 'x', 't' } do
      lu.assert_error_msg_contains("integer expected", b.testmsg, b, t, 0/0)
   end
end

function TestMsg:TestHugeIntString()
   for _,v in ipairs{ "9223372036854775808", "1e300", "nan" } do
      for _,t in ipairs{ 'x', 't' } do
         lu.assert_error_msg_contains("integer expected", b.testmsg, b, t, v)
      end
   end
end

function TestMsg:TestArray()
   local args = { -2, -1, 1, 2, 3, 4, 5, 6, 7, 9 }
   local ret = b:testmsg("ai", args)
   lu.assert_equals(ret, args)
end

function TestMsg:TestArrayHuge()
   local args = {}
   for i=1,1000 do args[#args+1] = i*2 end
   local ret = b:testmsg("ai", args)
   lu.assert_equals(ret, args)
end

function TestMsg:TestArrayOfArray()
   local args = { {1,2,3}, {4,5,6}, {6,7,8} }
   local ret = b:testmsg("aai", args)
   lu.assert_equals(ret, args)
end

function TestMsg:TestsComplexMsg()
   local ret = { b:testmsg("sais", "banana", {1,2,3,4}, "kiwi") }
   lu.assert_equals(ret, { "banana", {1,2,3,4}, "kiwi" })
end

function TestMsg:TestStruct()
   local s = {1, true, "one"}
   local ret = b:testmsg("(ibs)", s)
   lu.assert_equals(ret, s)
end

function TestMsg:TestArrayOfStructs()
   local aos = {{1, true, "one"}, { 2, false, "two"}, { 3, true, "three"}}
   local ret = b:testmsg("a(ibs)", aos)
   lu.assert_equals(ret, aos)
end

function TestMsg:TestDictInt()
   local dict =	{'one', 'two', 'three'}
   local ret = b:testmsg("a{is}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictIntZeroBased()
   local dict =	{[0]='zero', 'one', 'two', 'three'}
   local ret = b:testmsg("a{is}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictStr()
   local dict =	{one='this is one', two='this is two', three='this is three'}
   local ret = b:testmsg("a{ss}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictHuge()
   local dict =	{}
   for i=1,1000 do dict['key'..tostring(i)] = 'value'..tostring(i) end
   local ret = b:testmsg("a{ss}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictWithStruct()
   local dict =	{ {99, 'ninenine'} }
   local ret = b:testmsg("a{i(is)}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictWithStruct2()
   local dict =	{ one = {11, 'this is one'},
		  two = {22, 'this is two'},
		  three = {33,'this is three'} }
   local ret = b:testmsg("a{s(is)}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictWithStruct3()
   local dict =	{ }
   local ret = b:testmsg("a{i(is)}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestDictWithArray()
   local dict =	{ { "krick", "krack" }, { "grit", "grat", "gronk", } }
   local ret = b:testmsg("a{uas}", dict)
   lu.assert_equals(ret, dict)
end

function TestMsg:TestsVeryComplexMsg()
   local msg = {
      "banana",
      {1,2,3,4},
      "kiwi",
      {
	 { "fimp", "fomp", "fump" },
	 { "bimp", "bomp", "bunk" },
	 { "king", "kong", "kang" }
      }
   }
   local ret = { b:testmsg("saisaas", unpack(msg)) }
   lu.assert_equals(ret, msg)
end

function TestMsg:TestVariant()
   local s = "sumpi"
   local vin =  { "s", s }
   local ret = b:testmsg("v", vin)
   lu.assert_equals(ret, s)
   lu.assert_equals(b:testmsgr("v", vin), vin)
end

function TestMsg:TestVariantArrayOfInts()
   local arg = { 11, 22, 33, 44, 55, 66 }
   local vin = { "ai", arg }
   local ret = b:testmsg("v", vin)
   lu.assert_equals(ret, arg)
   lu.assert_equals(b:testmsgr("v", vin), vin)
end

function TestMsg:TestArrayWithVariant1()
   local vin = { { 'd', 22.2 }, { 's', "foo"}, { 'b', true} }
   local ret = b:testmsg("a{iv}", vin)
   lu.assert_equals(ret, { 22.2, "foo", true})
   lu.assert_equals(b:testmsgr("a{iv}", vin), vin)
end

function TestMsg:TestArrayWithVariant2()
   local vin = { foo={'s', "nirk"}, bar={'d', 2.718}, dunk={'b', false}}
   local ret = b:testmsg("a{sv}", vin)
   lu.assert_equals(ret, {foo="nirk", bar=2.718, dunk=false})
   lu.assert_equals(b:testmsgr("a{sv}", vin), vin)
end

function TestMsg:TestArrayWithVariant3()
   local vin = { foo={'s', "nirk"}, bar={'a{si}', { irg=1, barg=2}}}
   local vout = { foo="nirk", bar={ irg=1, barg=2}}
   local ret = b:testmsg("a{sv}", vin)
   lu.assert_equals(ret, vout)
   lu.assert_equals(b:testmsgr("a{sv}", vin), vin)
end

function TestMsg:TestArrayWithVariant4()
   local vin = { foo={'s', "nirk"}, bar={'a{sv}', { irg={'i', 1}, barg={'s', 'harry'}}}}
   local vout = { foo="nirk", bar={ irg=1, barg='harry'}}
   local ret = b:testmsg("a{sv}", vin)
   lu.assert_equals(ret, vout)
   lu.assert_equals(b:testmsgr("a{sv}", vin), vin)
end

function TestMsg:TestArrayOfVariants()
   local vin = { {'i', 1}, {'s', "forb" } }
   local vout = { 1, "forb"}

   local ret, ret2 = b:testmsg("av", vin)
   lu.assert_equals(ret, vout)
   lu.assert_equals(b:testmsgr("av", vin), vin)
end

function TestMsg:TestArrayWithVariantNested1()
   local vin = {
      a={'s', "nirk"},
      b={'av', { {'i', 1}, {'s', "forb" } }}
   }

   local vout = { a='nirk', b = {1, "forb"} }
   local ret = b:testmsg("a{sv}", vin)
   lu.assert_equals(ret, vout)
   lu.assert_equals(b:testmsgr("a{sv}", vin), vin)
end

function TestMsg:TestArrayWithVariantNested2()
   local vin = {
      a={'s', "nirk"},
      b={'a{sv}',
	 {
	    cc={'i', 1},
	    dd={'s', 'harry'},
	    ee={'a{sv}',
		{
		   ff={'i', 22},
		   gg={'s', 'sally'}
		}
	    },
	    ii={ 'av',
		 {
		    { 'u', 234 },
		    { 'a{sv}', { jjj={'i', 33}, gg={'s', "asd" } } }
		 }
	    }
	 }
      }
   }

   local vout = {
      a = "nirk",
      b = { cc=1, dd='harry',
	    ee={ ff=22, gg='sally' },
	    ii={ 234, { jjj=33, gg="asd" } }
      }
   }

   local ret = b:testmsg("a{sv}", vin)
   lu.assert_equals(ret, vout)
   lu.assert_equals(b:testmsgr("a{sv}", vin), vin)
end

-- TODO:
--   - test huge data sets
--

--
-- Test errnoneous input
--

function TestMsg:TestInvalidArg()
   local function invalid_msg()
      return b:testmsg("s", false)
   end
   local exp_err = "message argument #1 (string expected, got boolean)"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

-- a signature is limited to 255 types
function TestMsg:TestSignatureTooLong()
   local args = {}
   for i=1,300 do args[i] = i end
   lu.assert_error_msg_contains("failed to seal message", b.testmsg, b,
				string.rep("i", 300), unpack(args))
end

-- a D-Bus string ends at its first NUL byte: NUL padding is dropped,
-- data after a NUL byte is an error
function TestMsg:TestStringWithNUL()
   local exp_err = "message argument #1 (string has data after a NUL byte)"
   lu.assert_error_msg_contains(exp_err, b.testmsg, b, "s", "ab\0cd")
   lu.assert_error_msg_contains(exp_err, b.testmsg, b, "s", "a\0b")
   lu.assert_error_msg_contains(exp_err, b.testmsg, b, "s", "a\0\0b")
   lu.assert_error_msg_contains(exp_err, b.testmsg, b, "s", "\0a")
   lu.assert_error_msg_contains(exp_err, b.testmsg, b, "o", "/a\0/b")
   lu.assert_error_msg_contains("string has data after a NUL byte", b.testmsg, b, "a{ss}", { ["k\0x"]="v" })
   lu.assert_error_msg_contains("string has data after a NUL byte", b.testmsg, b, "a{ss}", { k="v\0x" })

   lu.assert_equals(b:testmsg("s", ""), "")
   lu.assert_equals(b:testmsg("s", "abc\0"), "abc")
   lu.assert_equals(b:testmsg("s", "abc\0\0\0"), "abc")
   lu.assert_equals(b:testmsg("s", "\0"), "")
   lu.assert_equals(b:testmsg("s", "\0\0\0\0"), "")
   lu.assert_equals(b:testmsg("o", "/a/b\0\0"), "/a/b")
   lu.assert_equals(b:testmsg("g", "a{sv}\0"), "a{sv}")
   lu.assert_equals(b:testmsg("a{ss}", { ["k\0"]="v\0\0" }), { k="v" })
   lu.assert_equals(b:testmsg("a{sv}", { Tag={ "s", "***\0\0\0" } }), { Tag="***" })
end

-- values sd-bus refuses to append
function TestMsg:TestInvalidValue()
   local function check(exp_err, ...)
      lu.assert_error_msg_contains(exp_err, b.testmsg, b, ...)
   end
   check("message argument #1 (failed to append as 'o': Invalid argument)", "o", "not/a/path")
   check("message argument #1 (failed to append as 'g': Invalid argument)", "g", "zzz")
   check("message argument #2 (failed to append as 's': Invalid argument)", "is", 1, "\255\254")
   check("message argument #1 (failed to append as 'h'", "h", 9999)
   check("message argument #1 element 2 (failed to append as 'o'", "ao", { "/ok", "bad" })
   -- Lua 5.1 has no __len for tables
   local neglen = setmetatable({}, { __len=function() return -3 end })
   if #neglen == -3 then check("message argument #1 (invalid table length)", "ai", neglen) end
end

-- the value in a container: its message argument and its position
function TestMsg:TestInvalidNested()
   local function check(exp_err, ...)
      local ok, e = pcall(b.testmsg, b, ...)
      lu.assert_false(ok)
      lu.assert_equals(e, exp_err)
   end
   check("message argument #2 element 3 (integer expected, got string)",
	 "sai", "x", { 1, 2, "x" })
   check("message argument #2 field 2 (integer expected, got string)",
	 "s(si)", "x", { "a", "b" })
   check("message argument #1 element 2 field 2 (integer expected, got string)",
	 "a(si)", { { "a", 1 }, { "b", "x" } })
   check("message argument #1 element 2 element 1 (integer expected, got boolean)",
	 "aai", { { 1 }, { true } })
   check("message argument #1 element 2 (table expected, got number)",
	 "a(si)", { { "a", 1 }, 5 })
   check("message argument #1 element 2 (integer expected, got string)",
	 "av", { { "i", 1 }, { "i", "x" } })
   check("message argument #1 element 2 (variant typestring expected, got number)",
	 "av", { { "i", 1 }, { 1, 2 } })
   check("message argument #1 element 2 (variant table with 1 elements, expected 2)",
	 "av", { { "i", 1 }, { "i" } })
   check("message argument #2 (integer expected, got string) (dict key 'k')",
	 "ia{si}", 1, { k="x" })
   check("message argument #1 field 2 (integer expected, got string) (dict key 'k')",
	 "(sa{sv})", { "x", { k={ "i", "y" } } })
   check("message argument #3 (variant table expected, got string)",
	 "iiv", 1, 2, "x")
end

-- the message argument and the reason survive a full stack. Lua
-- 5.1 limits a C function to 8000 slots, the others to far more
function TestMsg:TestInvalidArgFullStack()
   if _VERSION ~= "Lua 5.1" or jit then lu.skip("Lua 5.1 only") end
   for n = 7990, 7997 do
      local args = {}
      for i = 1, n do args[i] = 1 end
      args[n] = "x"
      lu.assert_error_msg_contains(
	 ("message argument #%d (integer expected, got string)"):format(n),
	 b.testmsg, b, ("i"):rep(n), unpack(args))
   end
end

function TestMsg:TestInvalidArg2()
   local function invalid_msg()
      return b:testmsg(")))", 1, 2, 3)
   end
   local exp_err = "invalid or unexpected typestring ')'"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

function TestMsg:TestInvalidArg3()
   local function invalid_msg()
      return b:testmsg("i%^&*", 1, 2, 3)
   end
   local exp_err = "invalid or unexpected typestring '%'"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

function TestMsg:TestInvalidTooFewArgs()
   local function invalid_msg()
      return b:testmsg("siq", "grunk", -4711)
   end
   local exp_err = "(integer expected, got no value)"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

function TestMsg:TestInvalidNoArgs()
   local function invalid_msg()
      return b:testmsg("(siq)")
   end
   local exp_err = "message argument #1 (table expected, got no value)"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

function TestMsg:TestInvalidMissingStructClose()
   local function invalid_msg()
      return b:testmsg("(siq", "str", 23, 2)
   end
   local exp_err = "invalid struct type string (siq"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

function TestMsg:TestInvalidMissingDictClose()
   local function invalid_msg()
      return b:testmsg("{uqi", "str")
   end
   local exp_err = "invalid dict type string {uqi"
   lu.assert_error_msg_contains(exp_err, invalid_msg)
end

function TestMsg:TestCompositeMT()
   local function typ (x)
      local t = (getmetatable(x) or {}).__name
      return t or false
   end

   lu.assert_equals(typ(b:testmsgr('(ii)', {3, 3})), "lsdbus.struct")
   lu.assert_equals(typ(b:testmsgr('ai', {1,2,3})), "lsdbus.array")
   lu.assert_equals(typ(b:testmsgr('v', {'i', 33})), "lsdbus.variant")

   local vin = {
      a={'s', "nirk"},
      b={'a{sv}',
	 {
	    cc={'i', 1},
	    ee={'a{sv}',
		{
		   ff={'i', 22},
		   gg={'s', 'sally'}
		}
	    },
	 }
      }
   }
   local ret = b:testmsgr("a{sv}", vin)

   lu.assert_equals(typ(ret.a), "lsdbus.variant")
   lu.assert_equals(typ(ret.b), "lsdbus.variant")
   lu.assert_equals(typ(ret.b[2]), "lsdbus.array")
   lu.assert_equals(typ(ret.b[2].cc), "lsdbus.variant")
   lu.assert_equals(typ(ret.b[2].ee), "lsdbus.variant")
   lu.assert_equals(typ(ret.b[2].ee[2]), "lsdbus.array")
   lu.assert_equals(typ(ret.b[2].ee[2].ff), "lsdbus.variant")
   lu.assert_equals(typ(ret.b[2].ee[2].gg), "lsdbus.variant")

end

--- regression: call_async used to report 'Operation not permitted'
--- instead of the actual argument conversion error
function TestMsg:TestCallAsyncConversionError()
   local function t()
      b:call_async(function() end, "org.foo.bar", "/", "org.foo.bar", "Baz", "i", {})
   end
   lu.assertErrorMsgContains("integer expected, got table", t)
end

--- regression: emit_signal used to report 'Operation not permitted'
--- instead of the actual argument conversion error
function TestMsg:TestEmitSignalConversionError()
   local function t()
      b:emit_signal("/", "org.foo.bar", "Baz", "i", "notanumber")
   end
   lu.assertErrorMsgContains("integer expected, got string", t)
end

return TestMsg
