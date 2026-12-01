local lu = require("luaunit")
local lsdb = require("lsdbus")
local busctl = require("busctl")
local fmt = string.format

local have_unistd, unistd = pcall(require, "posix.unistd")
local have_dirent, dirent = pcall(require, "posix.dirent")

local testconf = debug.getregistry()['lsdbus.testconfig']

--- file descriptors (type h): those in the results of bus:call are
--- owned by the caller, in callbacks they are owned by the message

local TestFd = {}

-- a server and a client connection in this process, which must not
-- be the same default bus
local own_bus = { default='new', default_system='system', default_user='user' }
local bus = own_bus[testconf.bus] or testconf.bus

local S = { path = "/", intf = "lsdbus.test.fd0" }

local srv, cli, obj, rd, wr

local function execute(cmd)
   local r = os.execute(cmd)
   return r == true or r == 0
end

-- read a byte from fd in a callback, to tell later that it was open
local function read_fd(fd)
   return { fd = fd, data = unistd.read(fd, 1) }
end

local interface = {
   name = S.intf,
   methods = {
      Put = {
	 { direction='in', name='fd', type='h' },
	 handler = function(vt, fd) vt.got = read_fd(fd) end
      },
      Get = {
	 { direction='out', name='fd', type='h' },
	 handler = function() return rd end
      },
   },
   signals = {
      Sig = { { name='fd', type='h' } },
   },
}

function TestFd:setup()
   if not have_unistd then lu.skip("no luaposix") end
   srv, cli = lsdb.open(bus), lsdb.open(bus)
   S.name = fmt("lsdbus.test.fd%d", unistd.getpid())
   srv:request_name(S.name)
   obj = lsdb.server.new(srv, S.path, interface)
   rd, wr = unistd.pipe()
end

function TestFd:teardown()
   if not have_unistd then return end
   unistd.close(rd)
   unistd.close(wr)
   obj:unref()
   srv, cli, obj = nil, nil, nil
   collectgarbage()
end

-- run both loops until cond() is true
local function run_until(cond)
   for _=1,1000 do
      if cond() then return true end
      srv:run(1000)
      cli:run(1000)
   end
   return false
end

-- got is the result of read_fd in a callback, with a byte in the
-- pipe: the fd was an open duplicate of its read end, and has been
-- closed with the message when the callback returned
local function check_callback_fd(got)
   lu.assert_is_table(got)
   lu.assert_not_equals(got.fd, rd)
   lu.assert_equals(got.data, "x")
   lu.assert_nil(unistd.close(got.fd))
end

function TestFd:TestCallResult()
   local b = lsdb.open(testconf.bus)
   local ok, fd = b:call('lsdbus.test', '/1', 'lsdbus.test.testintf0', 'GetFd')
   lu.assert_true(ok)
   lu.assert_is_number(fd)
   -- ours: still open, which close tells
   lu.assert_equals(unistd.close(fd), 0)
end

function TestFd:TestAsyncReply()
   local got
   lu.assert_equals(unistd.write(wr, "x"), 1)
   local slot = cli:call_async(function(_, fd) got = read_fd(fd) end,
			       S.name, S.path, S.intf, 'Get')
   lu.assert_true(run_until(function() return got end), "no reply")
   slot:unref()
   check_callback_fd(got)
end

function TestFd:TestHandlerArg()
   local done
   lu.assert_equals(unistd.write(wr, "x"), 1)
   local slot = cli:call_async(function() done = true end,
			       S.name, S.path, S.intf, 'Put', 'h', rd)
   lu.assert_true(run_until(function() return done end), "no reply")
   slot:unref()
   check_callback_fd(obj.got)
end

function TestFd:TestSignalArg()
   local got
   lu.assert_equals(unistd.write(wr, "x"), 1)
   local slot = cli:match_signal(nil, S.path, S.intf, 'Sig',
				 function(_, _, _, _, _, fd) got = read_fd(fd) end)
   obj:emit('Sig', rd)
   lu.assert_true(run_until(function() return got end), "no signal")
   slot:unref()
   check_callback_fd(got)
end

-- a peer can add fds to any signal: they must not pile up in a
-- receiver that does not expect them
function TestFd:TestUnexpectedFds()
   if not have_dirent then lu.skip("no luaposix") end

   local cmd = busctl.find(S.name)
   if not cmd then lu.skip("busctl does not reach the test bus") end

   -- busctl takes fds the way a socket activated service gets them
   cmd = fmt("sh -c 'LISTEN_PID=$$ LISTEN_FDS=1 exec %s emit %s %s Ping shhhh hi 3 3 3 3'"..
	     " 3</dev/null 2>/dev/null", (cmd:gsub("'", "'\\''")), S.path, S.intf)

   local n = 0
   local slot = cli:match_signal(nil, S.path, S.intf, 'Ping',
				 function(_, _, _, _, _, s) if s == "hi" then n = n + 1 end end)

   local function nfds() return #dirent.dir("/proc/self/fd") end

   local function emit(num)
      for _=1,num do
	 if not execute(cmd) then
	    slot:unref()
	    lu.skip("busctl can not pass fds")
	 end
      end
      n = 0
      lu.assert_true(run_until(function() return n == num end), "no signals")
   end

   -- once before counting: the event loops open fds when first run
   emit(1)
   local before = nfds()
   emit(3)
   slot:unref()
   lu.assert_equals(nfds(), before)
end

return TestFd
