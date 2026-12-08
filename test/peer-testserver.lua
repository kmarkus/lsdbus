--
-- server example showing all lsdbus bells and whistles
--
-- examples/query-server.lua will query this server
--

local lsdb = require("lsdbus")

local DEBUG=false

local function dbg(format, ...)
   if DEBUG then print(string.format(format, ...)) end
end

local S = {
   srv='lsdbus.test',
   path='/',
   intf='lsdbus.test.testintf0'
}

local interface = {
   name="lsdbus.test.testintf0",
   methods={
      Raise={
	 handler=function(vt)
	    dbg("emiting testsignal")
	    vt:emit('HighWater', 567, "HighWaterState")
	 end
      },
      thunk={
	 handler=function(vt)
	    local ctx = vt._bus:context()
	    dbg("%s, %s, %s, %s, %s", ctx.sender, ctx.path, ctx.interface, ctx.member, ctx.destination)
	 end
      },
      pow={
	 {direction="in", name="x", type="i"},
	 {direction="out", name="result", type="i"},
	 handler=function(_,x) dbg("returning pow of %i", x); return x^2 end
      },
      twoin={
	 {direction="in", name="x", type="i"},
	 {direction="in", name="y", type="a{ss}"},
	 handler=function(_,x,y) end
      },

      twoout={
	 {direction="out", name="x", type="i"},
	 {direction="out", name="y", type="a{ss}"},
	 handler=function(_) return 333, { a="one", b="two", c="three" } end
      },

      concat={
	 {direction="in", name="a", type="s"},
	 {direction="in", name="b", type="s"},
	 {direction="out", name="result", type="s"},
	 handler=function(_,a,b) return a..b end
      },
      getarray={
	 {direction="in", name="size", type="i"},
	 {direction="out", name="result", type="a{is}"},
	 handler=function(_,size)
	    local x = {}
	    dbg("building array of size %i", size)
	    for i=1,size do x[#x+1]=i end
	    dbg("building array done")
	    return x
	 end
      },
      getdict={
	 {direction="in", name="size", type="i"},
	 {direction="out", name="result", type="a{ss}"},
	 handler=function(_,size)
	    local x = {}
	    for i=1,size do
	       x['key'..tostring(i)]='value'..tostring(i)
	    end
	    return x end
      },

      varroundtrip={
	 {direction="in", name="v1", type="v"},
	 {direction="in", name="v2", type="a{sv}"},
	 {direction="out", name="v1", type="v"},
	 {direction="out", name="v2", type="a{sv}"},
	 handler=function(_,v1,v2)
	    return lsdb.tovariant(v1), lsdb.tovariant2(v2)
	 end
      },

      StartJob={
	 {direction="in", name="steps", type="i"},
	 handler=function(vt, steps)
	    dbg("starting job with %i steps", steps)
	    lsdb.job.start(vt._bus, function()
	       for i=1,steps do
		  vt:emit('JobProgress', i)
		  coroutine.yield()
	       end
	       vt:emit('JobDone')
	    end)
	 end
      },

      Shutdown = {
	 handler=function(vt) dbg("shutting down"); vt._bus:exit_loop() end
      },

      Fail={
	 handler=function() error("Fail method called, throwing error") end
      },

      FailWithDBusError={
	 handler=function() error("lsdbus.test.BananaPeelSlip|argh!") end
      },

      FailWithCustomDBusError={
	 {direction="in", name="error", type="s"},
	 handler=function(vt, err) error(err) end
      },

      -- an fd of this process: the one of its event loop
      GetFd = {
	 { direction="out", name="fd", type="h" },
	 handler=function(vt) return vt._bus:get_fd() end
      },

      GetCredentials = {
          { direction = "out", name = "euid", type = "i" },
          { direction = "out", name = "pid", type = "i" },
          handler = function(vt)
              creds = vt._bus:credentials()
              if not creds.euid or not creds.pid then
                  error("missing credentials")
              end
              return creds.euid, creds.pid
          end,
      }
   },
   properties={
      Bar={
	 access="readwrite",
	 type="i",
	 get=function(vt) return vt.bar or 255 end,
	 set=function(vt, val)
	    local ctx = vt._bus:context()
	    dbg("setting %s Bar to %i", ctx.path, val)
	    vt.bar = val
	    vt:emitPropertiesChanged("Bar")
	 end
      },

      -- the following variants are the ones supported by proxy:SetAutoVar
      Var={
	 access="readwrite",
	 type="v",
	 get=function(vt) return lsdb.tovariant(vt.Var or {}) end,
	 set=function(vt, val)
	    vt.Var = val
	    vt:emitPropertiesChanged("Var")
	 end
      },
      DictOfStrVar={
	 access="readwrite",
	 type="a{sv}",
	 get=function(vt) return lsdb.tovariant2(vt.DictOfStrVar or {}) end,
	 set=function(vt, val)
	    vt.DictOfStrVar = val
	    vt:emitPropertiesChanged("DictOfStrVar")
	 end
      },
      ArrOfVar = {
	 access="readwrite",
	 type="av",
	 get=function(vt) return lsdb.tovariant2(vt.ArrOfVar or {}) end,
	 set=function(vt, val)
	    vt.ArrOfVar = val
	    vt:emitPropertiesChanged("ArrOfVar")
	 end
      },
      DictOfIntVar = {
	 access="readwrite",
	 type="a{iv}",
	 get=function(vt) return lsdb.tovariant2(vt.DictOfIntVar or {}) end,
	 set=function(vt, val)
	    vt.DictOfIntVar = val
	    vt:emitPropertiesChanged("DictOfIntVar")
	 end
      },
      Time={
	 access="read",
	 type="x",
	 get=function() return os.time() end,
      },
      Wronly={
	 access="write",
	 type="s",
	 set=function(vt, x) dbg("Wronly: setting to %s", x) end,
      },
      Fail={
	 access="readwrite",
	 type="b",
	 get=function() error("lsdbus.test.testintf0.BOOM|it exploded") end,
	 set=function(_,_) error("lsdbus.test.testintf0.CRASH|it crashed")end
      },
      Fail2={
	 access="readwrite",
	 type="b",
	 get=function() error("oh no it crashed") end,
	 set=function(_,_) error("oh no it crashed") end
      },
      Fail3={
	 access="readwrite",
	 type="b",
	 get=function() error("lsdbus.test.testintf0.BOOM|") end,
	 set=function(_,_) error("|just a message")end
      },
   },

   signals = {
      HighWater={
	 { name="level", type="u" },
	 { name="state", type="s" }
      },
      JobProgress={
	 { name="step", type="i" }
      },
      JobDone={},
      Dunk={},
   }
}

-- GetAll needs an interface whose getters all work
local props_interface = {
   name="lsdbus.test.props0",
   properties={
      Ro={
	 access="read",
	 type="s",
	 get=function() return "ro" end,
      },
      Rw={
	 access="readwrite",
	 type="i",
	 get=function(vt) return vt.rw or 1 end,
	 set=function(vt, val) vt.rw = val end,
      },
      Wo={
	 access="write",
	 type="s",
	 set=function(vt, val) vt.wo = val end,
      },
   },
}

-- results that can not be converted to D-Bus
local unpack = table.unpack or unpack

local badres_interface = {
   name="lsdbus.test.badres0",
   methods={
      Ret={
	 {direction="out", name="result", type="s"},
	 handler=function() return "a\0b" end
      },
      Ret2={
	 {direction="out", name="a", type="s"},
	 {direction="out", name="b", type="s"},
	 handler=function() return "ok", "a\0b" end
      },
      RetDict={
	 {direction="out", name="result", type="a{sa{ss}}"},
	 handler=function() return { outer={ ok="x", Tag="a\0b" } } end
      },
      -- emit PropertiesChanged of props, return the error message or ""
      Emit={
	 {direction="in", name="props", type="as"},
	 {direction="out", name="err", type="s"},
	 handler=function(vt, props)
	    local ok, err = pcall(vt.emitPropertiesChanged, vt, unpack(props))
	    return ok and "" or tostring(err)
	 end
      },
   },
   properties={
      Ok={
	 access="read",
	 type="s",
	 get=function() return "ok" end,
      },
      Str={
	 access="read",
	 type="s",
	 get=function() return "a\0b" end,
      },
      Dict={
	 access="read",
	 type="a{sv}",
	 get=function() return lsdb.tovariant2({ Good="x", Tag="a\0b" }) end,
      },
      -- in the error message: a '|', a non-ASCII and a control character
      Typestr={
	 access="read",
	 type="v",
	 get=function() return { "|\195\164\1", 1 } end,
      },
      Raise={
	 access="read",
	 type="s",
	 get=function() error("lsdbus.test.Boom|kaputt") end,
      },
      -- its getter emits a property that fails
      Nested={
	 access="read",
	 type="s",
	 get=function(vt)
	    local ok, err = pcall(vt.emitPropertiesChanged, vt, "Str")
	    return ok and "inner emit did not fail" or err
	 end,
      },
   },
}

-- GetAll with one getter that fails
local badall_interface = {
   name="lsdbus.test.badres1",
   properties={
      Ok=badres_interface.properties.Ok,
      Dict=badres_interface.properties.Dict,
   },
}

-- for find_proxy: an interface and a path that are a prefix of others
local fp_interface = {
   name="lsdbus.test.fp",
   methods={ Ping={ handler=function() end } },
}

local fp_test_interface = {
   name="lsdbus.test.fp.test",
   methods=fp_interface.methods,
}

local function emit_time(b)
   b:emit_signal(S.path, S.intf, "Time", "x", os.time())

end

local b
local vt1, vt2, vt3, vtp, vtb, vta
local vtfp = {}
local evsrcs = {}

local function reload()
   local function filter_props(p, _)
      if p:match("Fail.*") then return false end
      return true
   end
   if vt1 then vt1:unref() end
   if vt2 then vt2:unref() end
   if vt3 then vt3:unref() end
   if vtp then vtp:unref() end
   if vtb then vtb:unref() end
   if vta then vta:unref() end
   for _, vt in ipairs(vtfp) do vt:unref() end

   vt1 = lsdb.server.new(b, "/1", interface)
   vt2 = lsdb.server.new(b, "/2", interface)
   vt3 = lsdb.server.new(b, "/3", interface)
   vtp = lsdb.server.new(b, "/props", props_interface)
   vtb = lsdb.server.new(b, "/badres", badres_interface)
   vta = lsdb.server.new(b, "/badres", badall_interface)
   vtfp = {
      lsdb.server.new(b, "/fp", fp_interface),
      lsdb.server.new(b, "/fp", fp_test_interface),
      lsdb.server.new(b, "/fpx", fp_interface),
   }

   vt1:emitAllPropertiesChanged(filter_props)
   vt2:emitAllPropertiesChanged(filter_props)
   vt3:emitAllPropertiesChanged(filter_props)
end

b = lsdb.open(os.getenv('LSDBUS_BUS') or 'default')
b:request_name(S.srv)
-- a longer service name containing S.srv, for find_proxy
b:request_name(S.srv .. ".fp")
reload()

evsrcs[#evsrcs+1] = b:add_signal(lsdb.SIGINT, function () b:exit_loop() end)
evsrcs[#evsrcs+1] = b:add_signal(lsdb.SIGUSR1, function () vt1.var=0 end)
evsrcs[#evsrcs+1] = b:add_signal(lsdb.SIGUSR2, function () error("[expected] SIGUSR2") end)
evsrcs[#evsrcs+1] = b:add_signal(lsdb.SIGHUP, reload)

evsrcs[#evsrcs+1] = b:add_periodic(1*1000^2, 0, emit_time)
evsrcs[#evsrcs+1] = b:add_periodic(10*1000^2, 0, function () error("[expected] periodic") end)

b:loop()
