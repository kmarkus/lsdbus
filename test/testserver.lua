local lu=require("luaunit")
local lsdb = require("lsdbus")
local fmt = string.format
local proxy = lsdb.proxy

local testconf = debug.getregistry()['lsdbus.testconfig']

-- Lua 5.1 (non-LuaJIT) has LUAI_MAXCSTACK=8000; large tables exhaust the stack
local large_size = (_VERSION == "Lua 5.1" and not jit) and 1000 or 10000

TestServer = {}

local b, p1, p2, p3

-- peer
local P = {
   srv='lsdbus.test',
   path='/',
   intf='lsdbus.test.testintf0'
}

function TestServer:setup()
   b = lsdb.open(testconf.bus)
   p1 = proxy.new(b, 'lsdbus.test', '/1', 'lsdbus.test.testintf0')
   p2 = proxy.new(b, 'lsdbus.test', '/2', 'lsdbus.test.testintf0')
   p3 = proxy.new(b, 'lsdbus.test', '/3', 'lsdbus.test.testintf0')
end

function TestServer:TestPing()
   local ret, err

   ret, err = p1:Ping()
   if not ret then lu.assertIsTrue(ret, err[1]..": "..err[2]) end

   ret, err = p2:Ping()
   if not ret then lu.assertIsTrue(ret, err[1]..": "..err[2]) end

   ret, err = p3:Ping()
   if not ret then lu.assertIsTrue(ret, err[1]..": "..err[2]) end
end

function TestServer:TestSimpleCalls()
   lu.assert_nil(p1('thunk'))
   lu.assert_nil(p1('Raise'))
   lu.assert_nil(p2('thunk'))
   lu.assert_nil(p2('Raise'))
   lu.assert_nil(p3('thunk'))
   lu.assert_nil(p3('Raise'))

   p1('twoin', 333, { a="yes", b="maybe" })
   p2('twoin', 444, { x="no", y="perhaps" })
   p3('twoin', 555, { x="yay", y="kinda yes no" })
end

function TestServer:TestCallWithRet()
   lu.assert_equals(p1('pow', 2), 4)
   lu.assert_equals(p2('pow', 3), 9)
   lu.assert_equals(p3('pow', 10), 100)
   lu.assert_equals(p3('pow', -333), 110889)
end

-- a pending call keeps its slot until the reply, unref cancels it
function TestServer:TestCallAsyncSlot()
   local reg = debug.getregistry()

   local function pending()
      local n = 0
      for _ in pairs(reg['lsdbus.async_table'] or {}) do n = n + 1 end
      return n
   end

   local before = pending()
   local res

   p1:call_async('pow', function(_, x) res = x end, 3)
   collectgarbage(); collectgarbage()
   lu.assert_equals(pending(), before + 1)

   for _=1,20 do
      if res then break end
      b:run(100*1000)
   end

   lu.assert_equals(res, 9)
   lu.assert_equals(pending(), before)

   res = nil
   local slot = p1:call_async('pow', function(_, x) res = x end, 3)
   slot:unref()
   lu.assert_equals(pending(), before)
   for _=1,5 do b:run(50*1000) end
   lu.assert_nil(res)

   -- a bus that is collected takes its pending calls with it
   local own_bus = { default='new', default_system='system', default_user='user' }
   local b2 = lsdb.open(own_bus[testconf.bus] or testconf.bus)
   b2:call_async(function() end, P.srv, '/1', P.intf, 'pow', 'i', 3)
   lu.assert_equals(pending(), before + 1)
   b2 = nil
   collectgarbage(); collectgarbage()
   lu.assert_equals(pending(), before)
end

function TestServer:TestGetAll()
   local p = proxy.new(b, 'lsdbus.test', '/props', 'lsdbus.test.props0')

   -- a write-only property is not part of it
   lu.assert_equals(p:GetAll(), { Ro="ro", Rw=1 })
   lu.assert_equals(p:GetAll('read'), { Ro="ro" })
   lu.assert_equals(p:GetAllr(), { Ro={"s", "ro"}, Rw={"i", 1} })

   -- but can be written, and not read
   p.Wo = "write-only-string"
   lu.assert_error_msg_matches(".*NotSupported.*write%-only property.*", function() return p.Wo end)
end

function TestServer:TestCallAsync()
   local function assert_call_async(proxy, func, argtab, restab)
      local have_res = false

      local function cb (_, ...)
	 lu.assert_equals({...}, restab)
	 have_res = true
      end

      proxy:call_async(func, cb, table.unpack(argtab))

      for _=1,20 do
	 if have_res then break end
	 b:run(100*1000)
      end

      lu.assert_true(have_res, fmt("no async callback for %s", func))
   end

   assert_call_async(p1, 'pow', {4}, {16})
   assert_call_async(p1, 'pow', {9}, {81})
   assert_call_async(p1, 'concat', {"monkey", "puzzle"}, {"monkeypuzzle"})
   assert_call_async(p1, 'thunk', {}, {})
   assert_call_async(p1, 'getarray', {10}, {{"1", "2", "3", "4", "5", "6", "7", "8", "9", "10"}})
   assert_call_async(p1, 'getdict', {5}, {{key1="value1", key2="value2", key3="value3", key4="value4", key5="value5"}})

   assert_call_async(p1, 'FailWithDBusError', {},
		     {"__error__", {"lsdbus.test.BananaPeelSlip", "argh!"}})

   -- the error message has the position of the error in the peer
   local dir = debug.getinfo(1, 'S').source:match("^@(.*/)") or "./"
   local line = 0
   for l in io.lines(dir .. "peer-testserver.lua") do
      line = line + 1
      if l:find('error("Fail method called', 1, true) then break end
   end

   assert_call_async(p1, 'Fail', {},
		     { "__error__", { "org.freedesktop.DBus.Error.Failed",
				      fmt("test/peer-testserver.lua:%d: Fail method called, throwing error", line)}})
end

function TestServer:TestCallVariant()
   local i1,i2,a1,a2,e1,e2

   i1 = { 'x', 22 }
   i2 = { foo = { 's', "howdee" }, bar = { 'i', 34 } }
   e1 = 22
   e2 = { foo = "howdee", bar = 34 }

   a1, a2 = p1('varroundtrip', i1, i2)

   lu.assert_equals(a1, e1)
   lu.assert_equals(a2, e2)
end

function TestServer:TestCallWithInOut()
   local rep = string.rep
   local s1, s2

   lu.assert_equals(p1('concat', "foo", "bar"), "foobar")

   s1, s2 = rep("foo", 1000), rep("bar", 1000)
   lu.assert_equals(p2('concat', s1, s2), s1 .. s2)

   s1, s2 = rep("☠αφ", 10000), rep("🦉🐒🦄", 10000)
   lu.assert_equals(p3('concat', s1, s2), s1 .. s2)
end

function TestServer:TestCallt()
   lu.assert_equals(p1:calltt('pow', {x=3}), {result=9})
   lu.assert_equals(p1:calltt('twoin', {x=987, y={a="bar",b="irk"}}), nil)
   lu.assert_equals(p1:calltt('twoout', nil), {x=333, y={a='one',b='two',c='three'}})
   lu.assert_equals(p1:calltt('concat', {a='foo', b='bar'}), {result='foobar'})
   lu.assert_equals(p1:calltt('getarray', {size=3}), {result={"1","2","3"}})
end

-- a Lua interface table must give each method arg's direction
function TestServer:TestHas()
   lu.assert_true(p1:HasMethod('pow'))
   lu.assert_true(p1:HasProperty('Bar'))
   lu.assert_true(p1:HasProperty('Wronly'))
   lu.assert_true(p1:HasSignal('JobDone'))
   -- per kind, not any member
   lu.assert_false(p1:HasMethod('Bar'))
   lu.assert_false(p1:HasProperty('pow'))
   lu.assert_false(p1:HasSignal('pow'))
   lu.assert_false(p1:HasMethod('GuineaPig'))
end

function TestServer:TestProxyNoDirection()
   local function mkproxy(dir)
      return proxy.new(b, 'lsdbus.test', '/1', {
	 name = 'lsdbus.test.testintf0',
	 methods = {
	    pow = { { name='x', type='i', direction=dir },
		    { name='result', type='i', direction='out' } },
	 },
      })
   end
   lu.assertErrorMsgContains("method pow, arg 1: invalid direction: expected string, got nil",
			     mkproxy, nil)
   lu.assertErrorMsgContains("method pow, arg 1: invalid direction inout",
			     mkproxy, 'inout')
   lu.assert_equals(mkproxy('in')('pow', 3), 9)
end

function TestServer:TestGetArray()
   local function test_getarray(p)
      local a, size
      size=0
      a = p('getarray', size)
      lu.assert_equals(#a, size)

      size=10
      a = p('getarray', size)
      lu.assert_equals(#a, size)
      lu.assert_equals(a[1], "1")
      lu.assert_equals(a[size], tostring(size))

      size=100
      a = p('getarray', size)
      lu.assert_equals(#a, size)
      lu.assert_equals(a[1], "1")
      lu.assert_equals(a[10], "10")
      lu.assert_equals(a[size], tostring(size))

      size=large_size
      a = p('getarray', size)
      lu.assert_equals(#a, size)
      lu.assert_equals(a[1], "1")
      lu.assert_equals(a[size], tostring(size))
   end

   test_getarray(p1)
   test_getarray(p2)
   test_getarray(p3)
end

function TestServer:TestGetDict()
   local function test_getdict(p)
      local d, size
      size=0
      d = p('getdict', size)
      lu.assert_equals(d, {})

      size=100
      d = p('getdict', size)
      for i=1,size do
	 lu.assert_equals(d['key'..tostring(i)], 'value'..tostring(i))
      end

      size=large_size
      d = p('getdict', size)
      lu.assert_equals(d['key1'], 'value1')
      lu.assert_equals(d['key10'], 'value10')
      lu.assert_equals(d['key'..tostring(size)], 'value'..tostring(size))
   end

   test_getdict(p1)
   test_getdict(p2)
   test_getdict(p3)
end

function TestServer:TestProps()
   p1.Bar=1
   p2.Bar=2
   p3.Bar=3

   lu.assert_equals(p1.Bar, 1)
   lu.assert_equals(p2.Bar, 2)
   lu.assert_equals(p3.Bar, 3)

   p1.Bar=47
   p2.Bar=1000
   p3.Bar=9999999

   lu.assert_equals(p1.Bar, 47)
   lu.assert_equals(p2.Bar, 1000)
   lu.assert_equals(p3.Bar, 9999999)

   lu.assert_almost_equals(p1.Time, os.time(), 1)
   lu.assert_almost_equals(p2.Time, os.time(), 1)
   lu.assert_almost_equals(p3.Time, os.time(), 1)

   p1.Wronly = "write-only-string-1"
   p2.Wronly = "write-only-string-2"
   p3.Wronly = "write-only-string-3"

   -- reading a write-only property returns NotSupported
   local pwr = ".*NotSupported.*write%-only property.*"
   lu.assert_error_msg_matches(pwr, function() return p1.Wronly end)
   lu.assert_error_msg_matches(pwr, function() return p2.Wronly end)
   lu.assert_error_msg_matches(pwr, function() return p3.Wronly end)

   local patt
   patt = ".*lsdbus%.test%.testintf0%.BOOM.*it exploded %(lsdbus%.test, /1, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() return p1.Fail end)
   patt = ".*lsdbus%.test%.testintf0%.CRASH.*it crashed %(lsdbus%.test, /1, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p1.Fail = true end)

   patt = ".*lsdbus%.test%.testintf0%.BOOM.*it exploded %(lsdbus%.test, /2, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() return p2.Fail end)
   patt = ".*lsdbus%.test%.testintf0%.CRASH.*it crashed %(lsdbus%.test, /2, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p2.Fail = true end)

   patt = ".*lsdbus%.test%.testintf0%.BOOM.*it exploded %(lsdbus%.test, /3, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() return p3.Fail end)
   patt = ".*lsdbus%.test%.testintf0%.CRASH.*it crashed %(lsdbus%.test, /3, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p3.Fail = true end)

   -- accidental failure (no | syntax)
   patt = ".*oh no it crashed %(lsdbus%.test, /1, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p1.Fail2 = true end)
   patt = ".*oh no it crashed %(lsdbus%.test, /2, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p2.Fail2 = true end)
   patt = ".*oh no it crashed %(lsdbus%.test, /3, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p3.Fail2 = true end)

   -- Fail3 dbus error but no name or message
   patt = ".*lsdbus%.test%.testintf0%.BOOM:%s*calling Get%(ss%) failed:%s*%(lsdbus%.test, /1, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() return p1.Fail3 end)

   patt = ".*org%.freedesktop%.DBus%.Error%.Failed: calling Set%(ssv%) failed: test/peer%-testserver%.lua:%d+: |just a message %(lsdbus%.test, /1, lsdbus%.test%.testintf0%)"
   lu.assert_error_msg_matches(patt, function() p1.Fail3 = true end)

end

-- TestServer:TestSignals
function TestServer:TestPropChanged()
   local sig = false

   local function assert_sig_recv(s,p,i,m,args)
      for _=1,20 do
	 if sig then
	    if s then lu.assert_equals(sig.s, s) end
	    if p then lu.assert_equals(sig.p, p) end
	    if i then lu.assert_equals(sig.i, i) end
	    if m then lu.assert_equals(sig.m, m) end

	    for _i=1,#args do
	       lu.assert_equals(sig.args[_i], args[_i])
	    end

	    sig = false
	    return true
	 end
	 b:run(100*1000)
      end
      lu.fail(fmt("failed to receive event %s,%s,%s,%s,args=%s", s,p,i,m,lu.prettystr(args)))
   end

   local function cb(b,s,p,i,m,...) sig = { s=s, p=p,i=i,m=m,args={...}} end

   local slot = b:match_signal(P.srv, nil, 'org.freedesktop.DBus.Properties', 'PropertiesChanged', cb)

   p1.Bar = 9999
   assert_sig_recv(nil, "/1", 'org.freedesktop.DBus.Properties', 'PropertiesChanged',
		   { "lsdbus.test.testintf0", {Bar=9999}, {} })
   p2.Bar = 13579
   assert_sig_recv(nil, "/2", 'org.freedesktop.DBus.Properties', 'PropertiesChanged',
		   { "lsdbus.test.testintf0", {Bar=13579}, {} })
   p3.Bar = 11111
   assert_sig_recv(nil, "/3", 'org.freedesktop.DBus.Properties', 'PropertiesChanged',
		   { "lsdbus.test.testintf0", {Bar=11111}, {} })


   slot:unref()

   slot = b:match_signal(P.srv, nil, 'lsdbus.test.testintf0', 'HighWater', cb)

   p1('Raise')
   assert_sig_recv(nil, "/1", "lsdbus.test.testintf0", 'HighWater', { 567, "HighWaterState"})

   p2('Raise')
   assert_sig_recv(nil, "/2", "lsdbus.test.testintf0", 'HighWater', { 567, "HighWaterState"})

   p3('Raise')
   assert_sig_recv(nil, "/3", "lsdbus.test.testintf0", 'HighWater', { 567, "HighWaterState"})

   slot:unref()
end

function TestServer:TestReload()
   -- os.execute("pkill -HUP -f peer-testserver.lua")
   -- expect Propertieschanged with all readable Props
end

function TestServer:TestReload()
   -- let it fail in USR2 handler and check it stays alive
   os.execute("pkill -USR2 -f peer-testserver.lua")
   local ret, err = p1:Ping()
   if not ret then lu.assertIsTrue(ret, err[1]..": "..err[2]) end
end


--- regression: an error with an overlong D-Bus error name used to
--- smash a fixed-size stack buffer in the server's error handling.
--- it must be degraded to a generic Failed error and the server must
--- survive.
function TestServer:TestRemoteFailOverlongErrorName()
   local longname = string.rep("a.b", 200) -- far beyond DBUS_NAME_MAXLEN
   local function f() p1('FailWithCustomDBusError', longname.."|boom") end
   lu.assert_error_msg_contains("org.freedesktop.DBus.Error.Failed", f)

   local ret, err = p1:Ping()
   if not ret then lu.assertIsTrue(ret, err[1]..": "..err[2]) end
end

function TestServer:TestRemoteFail()
   local function f() p1('Fail') end
   local msg = "Fail method called, throwing error (lsdbus.test, /1, lsdbus.test.testintf0)"
   lu.assert_error_msg_contains(msg, f)

   local function f() p2('Fail') end
   local msg = "Fail method called, throwing error (lsdbus.test, /2, lsdbus.test.testintf0)"
   lu.assert_error_msg_contains(msg, f)

   local function f() p3('Fail') end
   local msg = "Fail method called, throwing error (lsdbus.test, /3, lsdbus.test.testintf0)"
   lu.assert_error_msg_contains(msg, f)
end

function TestServer:TestFailWithDBusError()
   local function f() p1('FailWithDBusError') end
   local msg = "lsdbus.test.BananaPeelSlip: calling FailWithDBusError() failed: argh! (lsdbus.test, /1, lsdbus.test.testintf0"
   lu.assert_error_msg_contains(msg, f)

   local function f() p2('FailWithDBusError') end
   local msg = "lsdbus.test.BananaPeelSlip: calling FailWithDBusError() failed: argh! (lsdbus.test, /2, lsdbus.test.testintf0"
   lu.assert_error_msg_contains(msg, f)

   local function f() p3('FailWithDBusError') end
   local msg = "lsdbus.test.BananaPeelSlip: calling FailWithDBusError() failed: argh! (lsdbus.test, /3, lsdbus.test.testintf0"
   lu.assert_error_msg_contains(msg, f)
end

function TestServer:TestFailWithCustomDBusError()
   local function f() p3('FailWithCustomDBusError', "e|e") end
   local msg = "org.freedesktop.DBus.Error.Failed:"
   lu.assert_error_msg_contains(msg, f)

   local function f() p3('FailWithCustomDBusError', "|asd") end
   local msg = "org.freedesktop.DBus.Error.Failed:"
   lu.assert_error_msg_contains(msg, f)

   local function f() p3('FailWithCustomDBusError', "foo.bar|a") end
   local msg = "foo.bar"
   lu.assert_error_msg_contains(msg, f)

   local function f() p3('FailWithCustomDBusError', "") end
   local msg = "org.freedesktop.DBus.Error.Failed:"
   lu.assert_error_msg_contains(msg, f)
end

-- helper: call f and return the raw error object
local function catch_err(f)
   local ok, e = pcall(f)
   lu.assert_false(ok)
   lu.assert_is_table(e)
   return e
end

function TestServer:TestErrorObject_RemoteFail()
   local e = catch_err(function() p1('Fail') end)

   lu.assert_equals(e.name, "org.freedesktop.DBus.Error.Failed")
   lu.assert_str_contains(e.msg, "calling Fail() failed:")
   lu.assert_str_contains(e.msg, "Fail method called, throwing error")
   lu.assert_equals(e.srv, "lsdbus.test")
   lu.assert_equals(e.obj, "/1")
   lu.assert_equals(e.intf, "lsdbus.test.testintf0")

   -- tostring must match the former string format
   local s = tostring(e)
   lu.assert_str_contains(s, "org.freedesktop.DBus.Error.Failed:")
   lu.assert_str_contains(s, "Fail method called, throwing error")
   lu.assert_str_contains(s, "(lsdbus.test, /1, lsdbus.test.testintf0)")
end

function TestServer:TestErrorObject_DBusError()
   local e = catch_err(function() p2('FailWithDBusError') end)

   lu.assert_equals(e.name, "lsdbus.test.BananaPeelSlip")
   lu.assert_str_contains(e.msg, "calling FailWithDBusError() failed: argh!")
   lu.assert_equals(e.srv, "lsdbus.test")
   lu.assert_equals(e.obj, "/2")
   lu.assert_equals(e.intf, "lsdbus.test.testintf0")
end

function TestServer:TestErrorObject_UnknownMethod()
   local e = catch_err(function() p1('NoSuchMethod') end)

   lu.assert_equals(e.name, "org.freedesktop.DBus.Error.UnknownMethod")
   lu.assert_equals(e.msg, "call: no method NoSuchMethod")
   lu.assert_equals(e.srv, "lsdbus.test")
   lu.assert_equals(e.obj, "/1")
   lu.assert_equals(e.intf, "lsdbus.test.testintf0")
end

function TestServer:TestErrorObject_UnknownProperty()
   -- Get
   local e = catch_err(function() return p1.NoSuchProp end)

   lu.assert_equals(e.name, "org.freedesktop.DBus.Error.UnknownProperty")
   lu.assert_equals(e.msg, "Get: unknown property NoSuchProp")
   lu.assert_equals(e.srv, "lsdbus.test")
   lu.assert_equals(e.obj, "/1")

   -- Set
   e = catch_err(function() p2.NoSuchProp = 42 end)

   lu.assert_equals(e.name, "org.freedesktop.DBus.Error.UnknownProperty")
   lu.assert_equals(e.msg, "Set: unknown property NoSuchProp")
   lu.assert_equals(e.obj, "/2")
end

function TestServer:TestErrorObject_CallrFail()
   local e = catch_err(function() p3:callr('Fail') end)

   lu.assert_equals(e.name, "org.freedesktop.DBus.Error.Failed")
   lu.assert_str_contains(e.msg, "callr Fail() failed:")
   lu.assert_equals(e.srv, "lsdbus.test")
   lu.assert_equals(e.obj, "/3")
end

function TestServer:TestErrorObject_CalltMissingArg()
   local e = catch_err(function() p1:callt('pow', {}) end)

   lu.assert_equals(e.name, "org.freedesktop.DBus.Error.InvalidArgs")
   lu.assert_equals(e.msg, "callt: argument x missing")
   lu.assert_equals(e.srv, "lsdbus.test")
   lu.assert_equals(e.obj, "/1")
end

function TestServer:TestSetAV()
   local t_asv1 = {a=1,b=2,foo='bar'}
   local t_asv2 = {a=1,b={c={d={1,2,3,4},x='ha',frib="9",flop="8"}}}
   local t_asv3 = {}

   -- a{sv}
   p1:SetAV("DictOfStrVar", t_asv1); lu.assert_equals(p1.DictOfStrVar, t_asv1)
   p1:SetAV("DictOfStrVar", t_asv2); lu.assert_equals(p1.DictOfStrVar, t_asv2)
   p1:SetAV("DictOfStrVar", t_asv3); lu.assert_equals(p1.DictOfStrVar, t_asv3)

   -- v
   local t_v1 = { x=2, a={["1"]="foo",["2"]="bar", a1={y={1,2,3}}}}
   local t_v2 = 1
   local t_v3 = {}
   p1:SetAV("Var", t_v1); lu.assert_equals(p1.Var, t_v1)
   p1:SetAV("Var", t_v2); lu.assert_equals(p1.Var, t_v2)
   p1:SetAV("Var", t_v3); lu.assert_equals(p1.Var, t_v3)

   -- av
   local t_av1 = { {a=1}, {b=2}, {c={d={e=1}}}}
   local t_av2 = { {}, {}, {}, }
   local t_av3 = {}
   p1:SetAV("ArrOfVar", t_av1); lu.assert_equals(p1.ArrOfVar, t_av1)
   p1:SetAV("ArrOfVar", t_av2); lu.assert_equals(p1.ArrOfVar, t_av2)
   p1:SetAV("ArrOfVar", t_av3); lu.assert_equals(p1.ArrOfVar, t_av3)

   -- a{iv}
   local t_aiv1 = { {a=1}, {b=2}, {c={d={e=1}}}}
   local t_aiv2 = { 1, 2, 3 }
   local t_aiv3 = { 1, 2, 3, {x='foo'}}
   local t_aiv4 = {}
   p1:SetAV("DictOfIntVar", t_aiv1); lu.assert_equals(p1.DictOfIntVar, t_aiv1)
   p1:SetAV("DictOfIntVar", t_aiv2); lu.assert_equals(p1.DictOfIntVar, t_aiv2)
   p1:SetAV("DictOfIntVar", t_aiv3); lu.assert_equals(p1.DictOfIntVar, t_aiv3)
   p1:SetAV("DictOfIntVar", t_aiv4); lu.assert_equals(p1.DictOfIntVar, t_aiv4)

end

function TestServer:TestCallAV()
   local t

   t = {
      v1 = {1,2,3,4},
      v2 = {foo=1,bar='hi'}
   }

   lu.assert_equals(p1:callttAV('varroundtrip', t), t)

   t = {
      v1 = {a=2,b={x={}, kar='xyz'}},
      v2 = {foo={1,2,3,4},bar='hi', baz={a=1,b=2,c=3}, koo=true}
   }

   lu.assert_equals(p1:callttAV('varroundtrip', t), t)

   t = {
      v1 = 999,
      v2 = {}
   }

   lu.assert_equals(p1:callttAV('varroundtrip', t), t)

end

function TestServer:TestCallRawAV()
   local v1, v2 = p1:callrt('varroundtrip', { v1=7, v2={foo='hi'} }, true)
   lu.assert_equals(v1, { 'x', 7 })
   lu.assert_equals(v2, { foo={ 's', 'hi' } })

   -- without av, variants are passed raw (the server re-encodes)
   v1, v2 = p1:callrt('varroundtrip', { v1={'s', 'hi'}, v2={foo={'b', true}} })
   lu.assert_equals(v1, { 's', 'hi' })
   lu.assert_equals(v2, { foo={ 'b', true } })
end

function TestServer:TestGetRaw()
   p1:SetAV("Var", 42)
   p1:SetAV("DictOfStrVar", {a='x'})
   lu.assert_equals(p1:Getr("Var"), { 'v', { 'x', 42 } })
   lu.assert_equals(p1:Getr("DictOfStrVar"), { 'a{sv}', { a={ 's', 'x' } } })
end

-- a result that can not be converted: the error names the handler
-- and the reason
local BADRES = { 'lsdbus.test', '/badres', 'lsdbus.test.badres0' }
local NUL_ERR = "%(string has data after a NUL byte%)"

local function badres_get(prop)
   local ok, e = b:call(BADRES[1], BADRES[2], lsdb.PropIntf, 'Get', 'ss', BADRES[3], prop)
   lu.assert_false(ok)
   return e[1], e[2]
end

function TestServer:TestBadResultGet()
   local name, msg = badres_get("Str")
   lu.assert_equals(name, "org.freedesktop.DBus.Error.Failed")
   lu.assert_str_matches(msg, "invalid return value of property Str: message argument #1 " .. NUL_ERR)

   -- with the key of the dict entry
   name, msg = badres_get("Dict")
   lu.assert_equals(name, "org.freedesktop.DBus.Error.Failed")
   lu.assert_str_matches(msg, "invalid return value of property Dict: message argument #1 "
			 .. NUL_ERR .. " %(dict key 'Tag'%)")

   -- parts of a value in the reason: ASCII without '|'
   name, msg = badres_get("Typestr")
   lu.assert_equals(name, "org.freedesktop.DBus.Error.Failed")
   lu.assert_str_contains(msg, "invalid return value of property Typestr: ")
   lu.assert_str_contains(msg, "typestr '????'")
   lu.assert_nil(msg:find("[^\32-\126]"))
   lu.assert_nil(msg:find("|", 1, true))

   -- the others are not affected
   lu.assert_equals(select(2, b:call(BADRES[1], BADRES[2], lsdb.PropIntf, 'Get', 'ss', BADRES[3], "Ok")), "ok")
end

-- GetAll fails as a whole: the error says with which property
function TestServer:TestBadResultGetAll()
   local ok, e = b:call(BADRES[1], BADRES[2], lsdb.PropIntf, 'GetAll', 's', 'lsdbus.test.badres1')
   lu.assert_false(ok)
   lu.assert_equals(e[1], "org.freedesktop.DBus.Error.Failed")
   lu.assert_str_matches(e[2], "invalid return value of property Dict: message argument #1 "
			 .. NUL_ERR .. " %(dict key 'Tag'%)")
end

function TestServer:TestBadResultMethod()
   local ok, e = b:call(BADRES[1], BADRES[2], BADRES[3], 'Ret')
   lu.assert_false(ok)
   lu.assert_equals(e[1], "org.freedesktop.DBus.Error.InvalidArgs")
   lu.assert_str_matches(e[2], "invalid return value of method Ret: message argument #1 " .. NUL_ERR)

   ok, e = b:call(BADRES[1], BADRES[2], BADRES[3], 'RetDict')
   lu.assert_false(ok)
   lu.assert_str_matches(e[2], "invalid return value of method RetDict: message argument #1 "
			 .. NUL_ERR .. " %(dict key 'outer'/'Tag'%)")
end

-- the error names the message argument, the same for every caller
function TestServer:TestMsgArgNumbering()
   local exp = "message argument #2 (string expected, got table)"
   local function check(f, ...)
      local ok, e = pcall(f, ...)
      lu.assert_false(ok)
      lu.assert_equals(e, exp)
   end
   check(b.call, b, P.srv, '/1', P.intf, 'concat', 'ss', "a", {})
   check(b.callr, b, P.srv, '/1', P.intf, 'concat', 'ss', "a", {})
   check(b.call_async, b, function() end, P.srv, '/1', P.intf, 'concat', 'ss', "a", {})
   check(p1.call, p1, 'concat', "a", {})
   check(b.emit_signal, b, '/1', P.intf, 'HighWater', 'us', 1, {})
   local vt = lsdb.server.new(b, "/msgarg", { name="lsdbus.test.msgarg",
      signals={ Sig={ { name="a", type="u" }, { name="b", type="s" } } } })
   check(vt.emit, vt, 'Sig', 1, {})
   vt:unref()

   -- a server result
   local ok, e = b:call(BADRES[1], BADRES[2], BADRES[3], 'Ret2')
   lu.assert_false(ok)
   lu.assert_equals(e[2], "invalid return value of method Ret2: message argument #2 "
		       .. "(string has data after a NUL byte)")
   local _, msg = badres_get("Str")
   lu.assert_equals(msg, "invalid return value of property Str: message argument #1 "
		       .. "(string has data after a NUL byte)")
end

-- emit_properties_changed raises with the reason a getter failed:
-- sd-bus returns an errno only (Failed is EACCES: "Permission denied")
function TestServer:TestBadResultEmit()
   local function emit(...)
      local ok, err = b:call(BADRES[1], BADRES[2], BADRES[3], 'Emit', 'as', {...})
      lu.assert_true(ok, lu.prettystr(err))
      return err
   end

   lu.assert_equals(emit("Ok"), "")

   local err = emit("Ok", "Str")
   lu.assert_str_matches(err, ".*emit_properties_changed failed: invalid return value of property Str: "
			 .. "message argument #1 " .. NUL_ERR)
   lu.assert_nil(err:find("Permission denied", 1, true))

   lu.assert_str_matches(emit("Dict"), ".*emit_properties_changed failed: invalid return value of "
			 .. "property Dict: .*" .. NUL_ERR .. " %(dict key 'Tag'%)")

   -- a getter that raises. no '|': the error is no D-Bus error
   err = emit("Raise")
   lu.assert_str_matches(err, ".*emit_properties_changed failed: getter of property Raise failed: "
			 .. "lsdbus%.test%.Boom: kaputt")
   lu.assert_nil(err:find("|", 1, true))

   -- without a getter that failed: the errno
   local errno = emit("NoSuchProperty"):match("emit_properties_changed failed: (.*)")
   lu.assert_str_matches(errno, "[%a ]+")

   -- the failure of an emit in a getter is not the one of the outer
   -- emit, which finds no such property after that getter
   lu.assert_equals(emit("Nested"), "")
   lu.assert_str_matches(emit("Nested", "NoSuchProperty"), ".*emit_properties_changed failed: " .. errno)
   lu.assert_str_contains(emit("Nested", "Raise"), "getter of property Raise failed: ")

   -- the inner emit has failed with its reason
   local ok, inner = b:call(BADRES[1], BADRES[2], lsdb.PropIntf, 'Get', 'ss', BADRES[3], "Nested")
   lu.assert_true(ok)
   lu.assert_str_contains(inner, "emit_properties_changed failed: invalid return value of property Str: ")
end

function TestServer:TestFindProxyUnique()
   local ok, prx = lsdb.find_proxy(b, 'lsdbus.test', '/1', 'lsdbus.test.testintf0')
   lu.assert_true(ok)
   lu.assert_equals(prx._obj, '/1')
   lu.assert_equals(prx._intf.name, 'lsdbus.test.testintf0')
end

function TestServer:TestFindProxyAmbiguous()
   local ok, cands = lsdb.find_proxy(b, 'lsdbus.test', '', 'lsdbus.test.testintf0')
   lu.assert_false(ok)
   lu.assert_equals(#cands, 3)
end

-- an exact name wins over longer ones containing it
function TestServer:TestFindProxyExact()
   local function check(s, p, i, path, intf)
      local ok, prx = lsdb.find_proxy(b, s, p, i)
      lu.assert_true(ok, prx)
      lu.assert_equals(prx._obj, path)
      lu.assert_equals(prx._intf.name, intf)
   end
   -- interface: not lsdbus.test.fp.test
   check('lsdbus.test', '/fp', 'lsdbus.test.fp', '/fp', 'lsdbus.test.fp')
   -- path: not /fpx, and the other way round
   check('lsdbus.test', '/fpx', 'lsdbus.test.fp', '/fpx', 'lsdbus.test.fp')
   -- service: not lsdbus.test.fp
   check('lsdbus.test', '/1', 'testintf0', '/1', 'lsdbus.test.testintf0')
   -- the interface also wins over a path substring
   check('lsdbus.test', 'fp', 'lsdbus.test.fp.test', '/fp', 'lsdbus.test.fp.test')
end

function TestServer:TestFindProxySubstring()
   -- unique substrings still resolve
   local ok, prx = lsdb.find_proxy(b, 'test.fp', 'fpx', 'test.f')
   lu.assert_true(ok, prx)
   lu.assert_equals(prx._srv, 'lsdbus.test.fp')
   lu.assert_equals(prx._obj, '/fpx')
   lu.assert_equals(prx._intf.name, 'lsdbus.test.fp')

   -- ambiguous substrings report the candidates
   local cands
   ok, cands = lsdb.find_proxy(b, 'lsdbus.test', '/fp', 'fp')
   lu.assert_false(ok)
   lu.assert_items_equals(cands, {
      { 'lsdbus.test', '/fp', 'lsdbus.test.fp' },
      { 'lsdbus.test', '/fp', 'lsdbus.test.fp.test' },
   })

   ok, cands = lsdb.find_proxy(b, 'bus.tes', '', '')
   lu.assert_false(ok)
   local names = {}
   for _, c in ipairs(cands) do names[c[1]] = true end
   lu.assert_true(names['lsdbus.test'])
   lu.assert_true(names['lsdbus.test.fp'])
end

function TestServer:TestFindProxyNoMatch()
   local ok, cands = lsdb.find_proxy(b, 'no.such.service.zzz', '', '')
   lu.assert_false(ok)
   lu.assert_equals(cands, {})

   ok, cands = lsdb.find_proxy(b, '', '', '')
   lu.assert_false(ok)
   lu.assert_equals(cands, {})
end

return TestServer
