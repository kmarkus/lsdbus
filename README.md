<div align="center">

<img src="docs/img/lsdbus-banner.png" alt="lsdbus" width="460">

# Lua D-Bus bindings

[![pipeline status](https://gitlab.com/kmarkus/lsdbus/badges/master/pipeline.svg)](https://gitlab.com/kmarkus/lsdbus/-/pipelines)

**[Install](#installing) · [Quickstart](#quickstart) · [Usage](#usage) · [Client API](#client-api) · [Server API](#server-api) · [Error handling](#error-handling) · [API](#api) · [Tests](#tests) · [FAQ](#faq)**

</div>

`lsdbus` is a simple to use D-Bus binding for Lua 5.x and LuaJIT based
on the
[sd-bus](https://www.freedesktop.org/software/systemd/man/latest/sd-bus.html)
and
[sd-event](https://www.freedesktop.org/software/systemd/man/latest/sd-event.html)
APIs:

- full **client** and **server** support
- **automatic** client proxies from introspection data
- **synchronous** and **asynchronous** method invocation
- seamless **type mapping** between **D-Bus** and **Lua**
- callbacks for **Unix signals**, D-Bus **signal matching**, **IO**
  (fd), **periodic timers**, **child pid**
- robust **error handling** and resource management
- **command-line** tools: `lsdb-mon`, `lsdb-info`, `lsdb-call`,
  `lsdb-prop` and `lsdb-emit`

<!-- markdown-toc start - Don't edit this section. Run M-x markdown-toc-refresh-toc -->
**Table of Contents**

- [Installing](#installing)
    - [Installing with LuaRocks](#installing-with-luarocks)
- [Quickstart](#quickstart)
- [Usage](#usage)
    - [Bus connection](#bus-connection)
    - [Type mapping](#type-mapping)
        - [Testmsg](#testmsg)
    - [Client API](#client-api)
        - [lsdb.proxy](#lsdbproxy)
        - [plumbing API](#plumbing-api)
        - [Emitting signals](#emitting-signals)
    - [Server API](#server-api)
        - [Event loop](#event-loop)
        - [Registering Interfaces: Properties, Methods and Signal](#registering-interfaces-properties-methods-and-signal)
        - [D-Bus signal matching and callbacks](#d-bus-signal-matching-and-callbacks)
        - [Watching a bus name](#watching-a-bus-name)
        - [Periodic callbacks](#periodic-callbacks)
        - [Long running jobs](#long-running-jobs)
        - [Unix Signal callbacks](#unix-signal-callbacks)
        - [I/O event callback](#io-event-callback)
        - [Child pid callback](#child-pid-callback)
        - [Returning D-Bus errors](#returning-d-bus-errors)
- [Error Handling](#error-handling)
    - [Proxy side (client)](#proxy-side-client)
    - [Server side](#server-side)
- [API](#api)
    - [Functions](#functions)
    - [Bus connection object](#bus-connection-object)
    - [lsdbus.proxy](#lsdbusproxy)
    - [lsdbus.server](#lsdbusserver)
    - [lsdbus.job](#lsdbusjob)
    - [slots](#slots)
    - [event sources](#event-sources)
- [Internals](#internals)
    - [Introspection](#introspection)
- [Tests](#tests)
- [License](#license)
- [FAQ](#faq)
    - [match or signal callbacks are never called](#match-or-signal-callbacks-are-never-called)
    - [Error `System.Error.ENOTCONN: Transport endpoint is not connected`](#error-systemerrorenotconn-transport-endpoint-is-not-connected)
    - [`System.Error.ENOTCONN` after exiting loop](#systemerrorenotconn-after-exiting-loop)
- [ChangeLog](#changelog)
    - [1.0.0](#100)
    - [1.0.0-rc4](#100-rc4)
    - [1.0.0-rc3](#100-rc3)
    - [1.0.0-rc2](#100-rc2)
    - [1.0.0-rc1](#100-rc1)
    - [0.9.0 and earlier](#090-and-earlier)
- [References](#references)

<!-- markdown-toc end -->


## Installing

First, ensure that the correct packages are installed. For example:

```sh
$ sudo apt-get install cmake lua5.4 liblua5.4-dev libsystemd-dev libmxml-dev
```

Lua 5.1, 5.2 and LuaJIT require `lua-compat53` and `lua-compat53-dev`.

Build via CMake:

```sh
$ cd lsdbus
$ mkdir build && cd build
$ cmake .. && make
...
$ sudo make install
```

If you have multiple Lua versions installed, you can force the one to
be used by setting `CONFIG_LUA_VER` (or pass `-DCONFIG_LUA_VER=X` to
cmake) to one of `5.5`, `5.4`, `5.3`, `5.2`, `5.1` or `jit`.

To run the tests, install `lua-unit` (debian package, luarocks) or
directly from source
[`luaunit`](https://github.com/bluebird75/luaunit.git)

Not required by the lsdbus core, but by the tools and examples:
[uutils](https://github.com/kmarkus/uutils.git), which provides the
modules `utils`, `prettytable` and `ansicolors`.

**XML backend options**

`lsdbus` can parse D-Bus introspection XML using one of two backends,
selected at build time:

| CMake option     | Default | Requires               | Description                             |
|------------------|---------|------------------------|-----------------------------------------|
| `-DUSE_MXML=ON`  | ON      | `libmxml-dev`          | C library (mxml), linked in; faster     |
| `-DUSE_EXPAT=ON` | OFF     | `lua-expat` at runtime | Pure Lua via `lxp.lom`; no C dependency |

If both are enabled, mxml takes priority. If neither is enabled,
`lsdbus.xml_fromstr` and `lsdbus.xml_fromfile` are not available.
`lsdbus.xml_backend` is `"mxml"`, `"expat"`, or `nil` at runtime.
`USE_EXPAT` installs the module `lsdbus.expat`, which is used if mxml is
not built in and `lua-expat` can be loaded.

```sh
# build with luaexpat instead of mxml:
$ cmake .. -DUSE_MXML=OFF -DUSE_EXPAT=ON && make
```

### Installing with LuaRocks

CMake as described above is the primary build. LuaRocks is supported as
an alternative for LuaRocks users. On Debian or Ubuntu:

```sh
$ sudo apt-get install luarocks build-essential cmake libsystemd-dev \
      libexpat1-dev lua5.4 liblua5.4-dev
$ sudo luarocks --lua-version=5.4 install lsdbus
```

The `luarocks` package of Debian and Ubuntu builds for Lua 5.1 unless
`--lua-version` says otherwise. Lua 5.1, 5.2 and LuaJIT additionally need
`lua-compat53-dev` (the `compat53` rock ships the Lua modules but not
`compat-5.3.h`).

`--dev` installs the current git master instead of the latest release.

Unlike the CMake build, this defaults to the **luaexpat** backend, since
that needs no `libmxml-dev` at build time (the `luaexpat` rock is pulled
in as a dependency). The same `USE_MXML`/`USE_EXPAT` switches select the
backend (`libmxml-dev` required):

```sh
$ sudo luarocks --lua-version=5.4 install lsdbus USE_MXML=ON USE_EXPAT=OFF
```

Leaving them unset makes LuaRocks print `Warning: unmatched variable
USE_MXML`. That is expected and harmless: it is how a rockspec says
"not specified", and the build then picks its default.

**LuaJIT**

LuaRocks does not derive the LuaJIT include directory on its own, so
point it at one (`libluajit-5.1-dev` and `lua-compat53-dev` required):

```sh
$ sudo luarocks --lua-version=5.1 LUA=/usr/bin/luajit \
      LUA_INCDIR=/usr/include/luajit-2.1 install lsdbus
```

Use a separate `--tree` for LuaJIT: it shares the `5.1` rocks directory
with plain Lua 5.1, and the two are not binary compatible.

## Quickstart

**Server** (`demo-server.lua`)

```lua
local lsdb = require("lsdbus")

local demo_if = {
   name = "lsdbus.demo.demoif0",
   methods = {
      Hello = {
         { direction="in",  name="name",  type="s" },
         { direction="out", name="reply", type="s" },
         handler = function(vt, name)
            return (vt.greeting or "Hello") .. ", " .. name .. "!"
         end,
      },
   },
   properties = {
      Greeting = {
         access = "readwrite", type = "s",
         get = function(vt) return vt.greeting or "Hello" end,
         set = function(vt, val)
            vt.greeting = val
            vt:emitPropertiesChanged("Greeting")
         end,
      },
   },
   signals = {
      Greeted = { { name="message", type="s" } },
   },
}

local b = lsdb.open()
b:request_name("lsdbus.demo")
local vt = lsdb.server.new(b, "/", demo_if)  -- must be held; GC'd if discarded
b:loop()
```

Run it in one terminal:

```sh
$ lua demo-server.lua
```

**Client** (open a second terminal)

```
$ lua -l lsdbus
> b = lsdbus.open()
> p = lsdbus.proxy.new(b, "lsdbus.demo", "/", "lsdbus.demo.demoif0")
> p
srv: lsdbus.demo, obj: /, intf: lsdbus.demo.demoif0
Methods:
  Hello (s) -> s
Properties:
  Greeting: s, readwrite
Signals:
  Greeted (s)
> p.Greeting
Hello
> p('Hello', "world")
Hello, world!
> p.Greeting = "Howdy"
> p('Hello', "lsdbus")
Howdy, lsdbus!
```

**Monitoring signals**

If you monitor signals, you will see the `PropertiesChanged` signal
that is emitted when the `Greeting` property is set.

```sh
$ lsdb-mon
:1.270, /, org.freedesktop.DBus.Properties, PropertiesChanged, {"lsdbus.demo.demoif0",{Greeting="Howdy"},{}}
```

**examples**: [micro-server.lua](examples/micro-server.lua) + [micro-client.lua](examples/micro-client.lua), [mini-server.lua](examples/mini-server.lua) + [mini-client.lua](examples/mini-client.lua)

## Usage

### Bus connection

Before doing anything, it is necessary to connect to a bus:

```lua
lsdb = require("lsdbus")
b = lsdb.open()
```

### Type mapping

#### Testmsg

To facilitate testing message conversion, lsdbus provides the `testmsg`
function, that accepts a D-Bus message specifier (see
`sd_bus_message_append(3)` and a value, creates a D-Bus message from
it and converts it back to Lua (the example below uses the small
`uutils` [2] library for printing tables):

```lua
> lsdb = require("lsdbus")
> u = require("utils")
> b = lsdb.open()
> u.pp(b:testmsg('u', 33))
33
> u.pp(b:testmsg('ai', {1,2,3,4}))
{1,2,3,4}
> u.pp(b:testmsg('a{s(is)}', { one = {1, 'this is one'}, two = {2, 'this is two'} }))
{one={1,"this is one"},two={2,"this is two"}}
> u.pp(b:testmsg('a{sv}', { foo={'s', "nirk"}, bar={'d', 2.718}, dunk={'b', false}}))
{foo="nirk",dunk=false,bar=2.718}
```

**Type conversions**

| D-Bus Type      | D-Bus specifier                   | Lua                  | Example Lua to D-Bus msg...  | ...and back to Lua                |
|-----------------|-----------------------------------|----------------------|------------------------------|-----------------------------------|
| boolean         | `b`                               | `boolean`            | `'b', true`                  | `true`                            |
| integers        | `y`, `n`, `q`, `i`, `u`, `x`, `t` | `number` (integer)   | `'i', 42`                    | `42`                              |
| floating-point  | `d`                               | `number` (double)    | `'d', 3.14`                  | `3.14`                            |
| file descriptor | `h`                               | `number`             | `'h', 0`                     | `5` (a duplicate, see below)      |
| string          | `s`                               | `string`             | `'s', "foo"`                 | `"foo"`                           |
| signature       | `g`                               | `string`             | `'g', "a{sv}"`               | `"a{sv}"`                         |
| object path     | `o`                               | `string`             | `'o', "/a/b/c"`              | `"/a/b/c"`                        |
| variant         | `v`                               | `{SPECIFIER, VALUE}` | `'v', {'i',33 }`             | `33` (or `{'i',33}` with `callr`) |
| array           | `a`                               | `table` (array part) | `'ai', {1,2,3,9}`            | `{1,2,3,9}`                       |
| struct          | `(...)`                           | `table` (array part) | `'(ibs)', {3, false, "hey"}` | `{3, false, "hey"}`               |
| dictionary      | `a{...}`                          | `table` (dict part)  | `'a{si}', {a=1, b=2}`        | `{a=1, b=2}`                      |

**Notes**:

- More examples can be found in the unit tests: `test/message.lua`
- *Variant* is the only type whose conversion is *asymmetrical*,
  i.e. the input arguments are not equal to the result. This is
  because variants are unpacked automatically. However, in some cases
  it is desirable to get the variant in its raw table form (e.g. when
  the *identical* value needs to be returned). For that, the "raw"
  methods `callr` (and `testmsgr`) can be used.
- the tables of deserialized arrays, stucts and variants each have a
  metatable with the `__name` field set to the respective type. This
  permits identifying the original type after the conversion to
  Lua. This can be useful in corner cases where the Lua representation
  is not unique (empty arrays vs. dictionaries).
- the 64 bit integers `x` and `t` are Lua integers on Lua 5.3 and
  later, where a `t` value of 2^63 or more reads back as a negative
  number. On Lua 5.1 and 5.2 numbers are doubles: values beyond 2^53
  lose precision (LuaJIT: see below).
- a D-Bus *string* (`s`, `o`, `g`) ends at its first NUL byte. NUL
  bytes at the end of a Lua string (the padding of a fixed-size field)
  are dropped: `"foo\0\0"` is sent as `"foo"`. A NUL byte followed by
  other data is an error, as that data would be lost.
- a *file descriptor* in the results of `bus:call` (and thus of the
  proxy calls) is a duplicate that belongs to the caller, which must
  close it (e.g. with `posix.unistd.close` of luaposix), also if it
  has no use for it. In a callback (signal, async reply, method
  handler, property setter) a descriptor belongs to the message: it
  is valid until the callback returns and closed then. To keep it,
  duplicate it (`posix.unistd.dup`). A descriptor that is sent stays
  with the sender.

#### LuaJIT specifics

Under LuaJIT, Lua numbers are double-precision floats, so values
beyond 2^53 lose precision when round-tripped through a 64-bit D-Bus
integer slot (`t` / `x`). lsdbus has explicit FFI cdata support for
this case.

**Input side (Lua to D-Bus):** 64bit integer cdata is accepted in
every D-Bus integer slot (`y`, `n`, `q`, `i`, `u`, `x`, `t`, `h`),
either signedness in any slot. Acceptance is by width rather than by
ctype name, so `int64_t`, `uint64_t` and friends all work, as do
`long`, `size_t` and `ptrdiff_t` where they are 64 bit wide (LP64; on
32 bit targets they are narrow cdata and rejected). There is no range
check -- truncation mirrors the plain Lua-number path. This is always
on under LuaJIT.

Narrower cdata (`int32_t`, `uint8_t`, ...) is *not* accepted, nor are
pointers, structs or floats. Narrow integers fit a Lua number exactly,
so pass them through `tonumber()`.

```lua
local ffi = require("ffi")
b:call(svc, path, intf, "Method", "t", ffi.new("uint64_t", 0xdeadbeefULL))
b:call(svc, path, intf, "Method", "t", 0xdeadbeefULL)        -- LL/ULL literal
b:call(svc, path, intf, "Method", "i", ffi.new("uint64_t", 42))  -- fits, OK
```

**Output side (D-Bus to Lua):** automatic and value-dependent. A `t`
or `x` value whose magnitude is at most 2^53 is returned as a plain
Lua number, exactly as before. Anything larger -- which a Lua number
could not have represented correctly anyway -- is returned as
`uint64_t` / `int64_t` cdata:

```lua
-- bus:call returns the call status first, then the results
local ok, small = b:call(svc, path, intf, "GetU64")   --> true, 42 (number)
local ok, big   = b:call(svc, path, intf, "GetU64")   --> true, 18446744073709551615ULL (cdata)
```

Note that `type()` therefore depends on the value. cdata and numbers
interoperate under `==` and arithmetic, so comparisons and maths keep
working, but a few things behave differently once a value is cdata:

- `tostring(v)` appends `ULL` / `LL`, and string concatenation (`..`)
  errors outright.
- `string.format("%d", v)` accepts cdata but reinterprets it as
  *signed* 64bit, so a large `t` value prints negative. Format with
  `%s` instead.
- `math.floor()` and friends reject cdata; use `tonumber(v)` where the
  precision loss is acceptable.
- As a table key, a cdata value does not hash to the equivalent
  number: `t[1ULL]` is not `t[1]`. This matters for D-Bus dicts keyed
  by `t` / `x` whose keys exceed 2^53.

### Client API

There are two client APIs: the high level `lsdbus.proxy` API uses
introspection to create a proxy object, that can be used to
conveniently call methods or get and set properties. The plumbing API
allows the same, however more arguments (destination, path, interface,
member, typestring and args) need to be provided.

#### lsdb.proxy

**Example**

```lua
> lsdb = require("lsdbus")
> b = lsdb.open("system")
> td = lsdb.proxy.new(b, 'org.freedesktop.timedate1', '/org/freedesktop/timedate1', 'org.freedesktop.timedate1')
> td
srv: org.freedesktop.timedate1, obj: /org/freedesktop/timedate1, intf: org.freedesktop.timedate1
Methods:
  SetLocalRTC (bbb) ->
  SetTime (xbb) ->
  SetTimezone (sb) ->
  SetNTP (bb) ->
  ListTimezones () -> as
Properties:
  Timezone: s, read
  LocalRTC: b, read
  NTP: b, read
  TimeUSec: t, read
  NTPSynchronized: b, read
  RTCTimeUSec: t, read
  CanNTP: b, read
Signals:
```

**Properties** can be accessed by indexing the proxy:

```lua
> td.Timezone
Pacific/Tahiti
```

**Methods** can be called by "calling" the proxy and providing the method
name as the first argument:

```lua
> td('ListTimezones')
lsdbus.array: 0x55ecc7152e90
> for i,v in ipairs(td('ListTimezones')) do print(i,v) end
1	Africa/Abidjan
2	Africa/Accra
3	Africa/Addis_Ababa
4	Africa/Algiers
5	Africa/Asmara
...
```

Unlike with the low-level `bus:call`, no D-Bus types need to be
provided.

**examples**: ␇[micro-client.lua](examples/micro-client.lua), [mini-client.lua](examples/mini-client.lua), [maxi-client.lua](examples/maxi-client.lua), [maxi-client-async.lua](examples/maxi-client-async.lua)

#### Plumbing API

*Syntax*

```lua
ret, res0, ... = bus:call(dest, path, intf, member, typestr, arg0...)
```

In case of success `ret` is `true` and `res0`, `res1`, ... are the
return values of the call.

In case of failure `ret` is `false` and `res0` is a table of the form
`{ error, message }`.


*Example*

```lua
lsdb = require("lsdbus.core")
b = lsdb.open('default_system')
u = require("utils")

-- calling a valid method
u.pp(b:call('org.freedesktop.timedate1', '/org/freedesktop/timedate1', 'org.freedesktop.timedate1', 'ListTimezones'))
true, {"Africa/Abidjan","Africa/Accra","Africa/Addis_Ababa", ...

-- calling an invalid method
u.pp(b:call('org.freedesktop.timedate1', '/org/freedesktop/timedate1', 'org.freedesktop.timedate1', 'NoMethod'))
false, {"org.freedesktop.DBus.Error.UnknownMethod","Unknown method NoMethod or interface org.freedesktop.timedate1."}
```

**examples**: [call-basic.lua](examples/call-basic.lua), [call-basic-async.lua](examples/call-basic-async.lua)

#### Emitting signals

```lua
b:emit_signal(PATH, INTERFACE, MEMBER, TYPESTR, ARG0...)
```

**Example**

```lua
b:emit_signal("/foo", "lsdbus.foo.bar0", "Alarm", "ia{ss}", 999, {x="one", y="two"})
```

### Server API

#### Event loop

The event loop can be entered and exited by calling

```lua
b:loop()
-- and
b:exit_loop()
```

respectively. Alternatively,

```
b:run(usec)
```

allows running the loop for a limited time, or without a limit if
`usec` is `math.huge` (see `sd_event_loop(3)`,
`sd_event_run(3)` and `sd_event_exit(3)`.)

If the bus connection is lost (e.g. the bus daemon restarted),
`b:loop()` and `b:run()` raise an `org.freedesktop.DBus.Error.Disconnected`
error (`lsdbus.error.DISCONNECTED`, see `lsdbus.parse_err`). A lost
connection can not be reopened: either let the error end the process
and have the supervisor restart it, or open a new bus and set up
everything again. Use `user` or `system` for that: the `default*` buses
are shared, and opening one again raises the same error until every
reference to the closed bus is gone, as does using it.

**example**: [reconnect.lua](examples/reconnect.lua)

Any callback can use the method `b:context()` to retrieve additional
information which depending on the callback type may include

- `interface`
- `path`
- `member`
- `sender`
- `destination`

(these are retrieved using `sd_bus_get_current_message(3)` and the
respective `sd_bus_message_get_*(3)` functions).

The method `b:credentials()` can be used within a callback to get the
credentials of a caller. While the underlying API supports many fields within
credentials, they are mostly unpopulated so only the `euid`, `pid`, and
`unique_name` fields will be in the resulting table.

#### Registering Interfaces: Properties, Methods and Signal

Server object callbacks can be registered with
`vtab=lsdbus.server.new`. The interface uses the same Lua
representation of the D-Bus interface XML (see below) decorated with
callback functions:

```lua
local interface_table = {
   name="foo.bar.interface0",
   methods = {
      Method1 = {
             { direction=['in'|'out'], name=ARG0NAME, type=TYPESTR },
               ...
              handler=function(vtab, in0, in1...) return out0, out1... end
      }
   },
   properties  = {
      Property1 = {
         access = ['read'|'readwrite'|'write'],
         type = TYPESTR,
         get = function(vtab) return VALUE end
         set = function(vtab, value)
                  -- store, e.g. vtab.Propterty1=value
                  b:emit_properties_changed(PATH, INTF, Property1)
                end
      }
   },
   signals = {
      Signal1 = {
             { name=ARG0NAME, type=TYPESTR },
              ...
      }
   },
}

local b = lsdb.open('user')
b:request_name("well.known.name")
srv = lsdb.server.new(b, PATH, interface_table)
b:loop()
```

The `vtable` table returned by `lsdb.server.new` has the following
fields set: `_bus`, `_slot`, `_path` and `_intf` and apart from these
fields can be freely used for storing state such as property values.

Methods handlers and Properties getters/setters can be directly
invoked on the vtable using the `vt('METHOD')`, `vt:Get('PROPERTY')`
and `vt:Set('PROPERTY')` respectively.

Additionally, `vtable` objects allow emitting declared `signals`
conveniently via `vt:emit('Signal1', arg0, ...)` instead of the longer
`bus:emit_signal(path, intf, member, ...)`. See the the API section
for the available methods.

**examples**: [micro-server.lua](examples/micro-server.lua), [mini-server.lua](examples/mini-server.lua), [maxi-server.lua](examples/maxi-server.lua), [middleclass-server.lua](examples/middleclass-server.lua)

#### D-Bus signal matching and callbacks

```lua
function callback(bus, sender, path, interface, member, arg0...)
  -- do something
end

slot = bus:match_signal(sender, path, interface, member, callback, raw)
slot = bus:match(match_expr, callback, raw)
```

These correspond to `sd_bus_match_signal(3)` and `sd_bus_add_match(3)`
respectively. If the optional `raw` is true, variants in the signal
arguments are not unpacked (like `callr`).

> **Note**: returning `1` will result in no further callbacks matching
> the same rule to be called (see manpage for details).

**Example**: dump all signals on the system bus:

```lua
local u = require("utils")
local lsdb = require("lsdbus")
local b = lsdb.open('system')
local slot = b:match_signal(nil, nil, nil, nil, function (b,...) u.pp(...) end)
b:loop()
```

**examples**: [mon-signal.lua](examples/mon-signal.lua), [properties-changed.lua](examples/properties-changed.lua), [mini-client.lua](examples/mini-client.lua)

#### Watching a bus name

```lua
function callback(bus, name, owner)
  -- owner is the unique name of the owner or nil
end

slot = lsdbus.watch_name(bus, name, callback)
```

Calls `callback` with the current owner of `name` and then whenever
the owner changes. `owner` is the unique name (e.g. `:1.42`) of the
owner, or `nil` if the name has none (e.g. after it was released).
This is similar to GDBus `g_bus_watch_name`.

All calls, the first one included, come from the event loop:
`watch_name` returns before `callback` has been called, and the loop
(`bus:loop()` or `bus:run()`) must run for the watch to report
anything.

It first subscribes to the `NameOwnerChanged` signal for this name, then queries
the current owner with an asynchronous `GetNameOwner` call and ignores the
signal until the reply has been handled. The bus delivers messages to a
connection in order, so the reply reflects every change signalled before it:
such changes are folded into the first call, and no change is lost. Only signals
sent by the bus itself count. The query is sent without a timeout, so a loop
blocked longer than the bus' method call timeout does not lose it. If it fails
(other than with `NameHasNoOwner`), the error is raised in the format of
`lsdbus.throw` into the event loop, which prints it to stderr, and `callback` is
first called on the next change of the owner. An error raised by `callback` is
printed the same way and does not end the watch.

> **Note**: the watch lasts as long as the returned slot. Hold a
> reference to it, or the slot is garbage collected and the callback
> is no longer called. Once the slot is unref'ed or collected, the
> callback is not called again, not even for a query still pending.

**example**: [watch-name.lua](examples/watch-name.lua)

#### Periodic callbacks

```lua
local function callback(bus, usec)
  -- usec is planned trigger time
end

evsrc = b:add_periodic(period, accuracy, callback, enabled)
```

The `period` and `accuracy` (both in microseconds) correspond to the
same parameters in `sd_event_add_time(3)`. The `period` must be
greater than 0.

The `enabled` defines if the periodic event should be enabled after
creation. The default value is `true`. Passing `nil` is equivalent to
omitting the argument.

The returned `event_src` object supports methods `set_enabled(int)`
that allows enabling and disabling the event source, and `int get_enabled()`,
that returns event's current mode.

**example**: [periodic.lua](examples/periodic.lua)

#### Long running jobs

A common pattern is a D-Bus method that triggers a long running
operation: the method shall return immediately and the actual work
take place afterwards, e.g. emitting progress signals along the
way. As the event loop is single threaded, the work must be divided
into short slices to keep the service responsive. The `lsdbus.job`
module supports this pattern:

```lua
j = lsdb.job.start(bus, fn, period, errh)
```

`fn` is run as a coroutine that is resumed every `period` microseconds
(default 1ms) and must call `coroutine.yield()` between slices of
work. Once `fn` returns or raises an error, the job cleans up its
event source automatically and becomes collectable like any other
value. While running, the job is kept alive by the event source, so
unlike with plain event sources it is *not* necessary to keep a
reference to the job object. Do keep one, however, if the job must be
stopped early via its `stop` method -- in particular for jobs that
never return, since a dropped handle leaves no way to stop them.

Errors raised by `fn` are passed to the optional `errh(err)` handler
if provided, otherwise they propagate to the event loop where they are
printed to stderr.

*Example:*

```lua
StartJob = {
   {direction="in", name="steps", type="i"},
   handler = function(vt, steps)
      lsdb.job.start(vt._bus, function()
	 for i=1,steps do
	    do_chunk_of_work(i)
	    vt:emit('JobProgress', i)
	    coroutine.yield()
	 end
	 vt:emit('JobDone')
      end)
      -- method returns immediately, work starts on the next loop iteration
   end
}
```

Keep in mind that each slice (the code between two yields) blocks the
event loop while it runs, so keep slices short.

#### Unix Signal callbacks

```lua
local function callback(bus, signal)
  print("received signal:", signal)
end
local sig = b:add_signal(lsdb.SIGINT, callback)
```

The lsdbus module defines the following constants `SIGINT`, `SIGTERM`,
`SIGUSR1`, `SIGUSR2`, `SIGHUP`.

**examples**: [mini-server.lua](examples/mini-server.lua), [maxi-server.lua](examples/maxi-server.lua), [periodic.lua](examples/periodic.lua)

#### I/O event callback

Add a callback to be called upon IO activity on the given file
descriptor (see `sd_event_add_io(3)` for details):

*Example:*

```Lua
local function callback(bus, fd, revents)
  print("activity on fd", fd)
end

local io_src = b:add_io(fd, lsdb.EPOLLIN|lsdb.EPOLLOUT, callback)
```

`events` are any `EPOLLIN`, `EPOLLOUT`, `EPOLLRDHUP`, `EPOLLPRI` or
`EPOLLET`.

**example**: [inotify-io.lua](examples/inotify-io.lua) (uses
[linotify](https://github.com/hoelzro/linotify))

#### Child pid callback

Add a callback to be called upon changes to the given child pid. (see
`sd_event_add_child(3)` and `waitid(2)`).

```Lua
local function callback(b, si)
	utils.pp(si) -- prints {uid=1000,pid=33236,code=2,status=9}
end

local child_src = b:add_child(pid, lsdb.WEXITED|lsdb.WSTOPPED|lsdb.WCONTINUED, callback)
```

- `status` is either exit code (if code is `CLD_EXITED`) or signal
  otherwise
- `code`: one of `lsdb.CLD_EXITED`, `lsdb.CLD_KILLED`,
  `lsdb.CLD_DUMPED`, `lsdb.CLD_STOPPED`, `lsdb.CLD_TRAPPED`,
  `lsdb.CLD_CONTINUED` (see `si_code` in `waitid(2)` manpage)

**example**: [wait-child.lua](examples/wait-child.lua)

#### Returning D-Bus errors

D-Bus errors can be returned by raising a Lua error of the following
form

```Lua
error("org.freedesktop.DBus.Error.InvalidArgs|Something is wrong")
-- or using the standard errors lsdbus.errors
error(string.format("%s|%s", lsdbus.error.INVALID_ARGS, "Something is wrong"))
```

**examples**: [mini-server.lua](examples/mini-server.lua), [maxi-server.lua](examples/maxi-server.lua)

## Error Handling

### Proxy side (client)

When a proxy method call fails, `lsdbus.proxy` raises an error object
(table) with the following fields:

- `name`: D-Bus error name (e.g., `"org.freedesktop.DBus.Error.Failed"`)
- `msg`: human-readable error message
- `srv`: service name
- `obj`: object path
- `intf`: interface name

The error object has a `__tostring` metamethod that formats it as:
`"ERR: MSG (srv, obj, intf)"`.

**Catching errors with pcall:**

```lua
local ok, res = pcall(proxy, 'MethodName', arg1, arg2)
if not ok then
   -- res is the error object
   print(string.format("D-Bus error: %s: %s (%s, %s, %s)", res.name, res.msg, res.srv, res.obj, res.intf))

   -- or just print the formatted error:
   print(tostring(res))
end
```

**Custom error handler**

To provide a custom per proxy `error` function via the `opts`
parameter to `proxy.new`:

```lua
local function my_error_handler(proxy, err, msg)
   -- Custom logging or handling
   io.stderr:write(string.format("Proxy error on %s: %s - %s\n",
                                  proxy._obj, err, msg))
end

local p = lsdb.proxy.new(b, srv, obj, intf, {error = my_error_handler})
```

To globally override error handling (e.g. in scripts), you can
override the `proxy:error` method

```lua
function lsdb.proxy.error(_, err, msg)
   io.stderr:write(string.format("%s: %s", err, msg))
   os.exit(1)
end
```

Note that this will affect all process users.

**examples**: [mini-client.lua](examples/mini-client.lua), [maxi-client.lua](examples/maxi-client.lua)

### Server side

By default, errors raised in server method handlers or property
getters/setters are converted to D-Bus errors as follows:

1. **D-Bus error format** `"ERROR_NAME|ERROR_MESSAGE"`: returned as
   standard D-Bus error with name and message (`sd_bus_error(3)`) to
   the caller
2. **Plain Lua errors**: logged to stderr and returned as
	`org.freedesktop.DBus.Error.Failed` with error as message.

**Custom error handler:**

A custom error handler can be provided as the fourth argument to
`lsdbus.server.new`. The handler has the signature:

```lua
function errhdl(e, bt, ctx)
```

where:
- `e`: the error value (string, table, or other type)
- `bt`: backtrace string from `debug.traceback`
- `ctx`: context table with the following fields:
  - `type`: one of `"method"`, `"property-get"`, `"property-set"`
  - `name`: the method or property name
  - `def`: the method/property definition table

The handler may `error()` with a D-Bus error string in the format
`"ERROR_NAME|MESSAGE"`, which replaces the original error. If it
returns, the original error propagates: a handler that only logs does
not turn a failed call into a successful one. Local calls
(`vt:call`, `vt:Get`, `vt:Set`) go through the handler too.

**Example custom error handler:**

```lua
local function vt_errhdl(e, bt, ctx)
   local estr = tostring(e)

   -- lsdb.throw uses error(..., 2) which prepends "file:line: " to the
   -- string; lsdb.parse_err has no ^ anchor so it finds the name anywhere.
   if lsdb.parse_err(estr) then error(estr) end

   -- Unexpected Lua error: log with context and return as D-Bus Failed
   io.stderr:write(string.format(
      "Error in %s '%s': %s\nBacktrace:\n%s\n",
      ctx.type, ctx.name, estr, bt))

   error(lsdb.error.FAILED .. "|" .. estr)
end

local vt = lsdb.server.new(b, "/my/path", interface, vt_errhdl)
```

**examples**: [mini-server.lua](examples/mini-server.lua), [maxi-server.lua](examples/maxi-server.lua)

## API

### Functions

| Functions                          | Description                                                    |
|------------------------------------|----------------------------------------------------------------|
| `lsdbus.open(NAME)`                | open bus connection                                            |
| `lsdbus.xml_fromfile(file)`        | parse a D-Bus XML file and return as Lua table                 |
| `lsdbus.xml_fromstr(str)`          | parse a D-Bus XML string and return as Lua table               |
| `lsdbus.find_intf(node, interface` | find and return `interface` in the introspection table         |
| `lsdbus.watch_name(bus, name, cb)` | report the owner of `name` and its changes to `cb` (slot)      |
| `lsdbus.service_name_is_valid(n)`  | true if `n` is a valid bus name (`sd_bus_service_name_is_valid`) |
| `lsdbus.tovariant(value)`          | encode an arbitrary Lua data structure into a lsdb variant table |
| `lsdbus.tovariant2(value)`         | like above, but just return the value, not the typestr         |
| `lsdbus.version()`                 | lsdbus version, e.g. `1.0.0`, or `git describe` of a checkout  |

*Example* for `tovariant`

``` lua
-- encode a table into a lsdbus variant
> utils.pp(lsdbus.tovariant{a=1,b={foo='hi'}})
{"a{sv}",{a={"x",1},b={"a{sv}",{foo={"s","hi"}}}}}

-- do the message roundtrip via a variant
> utils.pp(b:testmsg('v', lsdbus.tovariant{a=1,b={foo='hi'}}))
{a=1,b={foo="hi"}}
```

> **Note**: the only limitation of `tovariant` is that for mixed
> array/dictionary tables, numeric indices get converted to strings,
> e.g `{ 1,2, bar='nope' }` becomes `{"1"=1, "2"=2, bar="nope"}`. This
> is a limitation of D-Bus which doesn't allow dictionaries with
> heterogeneous keys.

> **Note**: an empty Lua table is encoded as an empty dict `a{sv}`,
> which is what most D-Bus APIs expect. To send an empty array of a
> different type, construct the variant explicitly, e.g.
> `{ 'a{iv}', {} }` or `{ 'as', {} }`.

The `proxy:SetAV` uses the tovariant functions internally.

### Bus connection object

| Methods                                                                       | Description                                  |
|-------------------------------------------------------------------------------|----------------------------------------------|
| `bus:request_name(NAME)`                                                      | see `sd_bus_request_name(3)`                 |
| `bus:release_name(NAME)`                                                      | see `sd_bus_release_name(3)`                 |
| `open, ready = bus:state()`                                                   | see `sd_bus_is_open` and `sd_bus_is_ready`   |
| `slot = bus:match_signal(sender, path, intf, member, callback, raw)`          | see `sd_bus_add_match(3)`                    |
| `slot = bus:match(match_expr, handler, raw)`                                  | see `sd_bus_add_match(3)`                    |
| `bus:emit_properties_changed(path, intf, propA, propB...)`                    | see `sd_bus_emit_properties_changed(3)`      |
| `bus:emit_signal(path, intf, member, typestr, args...)`                       | see `sd_bus_emit_signal(3)`                  |
| `evsrc = bus:add_signal(SIGNAL, callback)`                                    | see `sd_event_add_signal(3)`                 |
| `evsrc = bus:add_periodic(period, accuracy, callback)`                        | see `sd_event_add_time_relative(3)`          |
| `evsrc = bus:add_io(fd, mask, callback)`                                      | see `sd_event_add_io(3)`                     |
| `evsrc = bus:add_child(pid, options, callback)`                               | see `sd_event_add_child(3)`                  |
| `bus:loop()`                                                                  | see `sd_event_loop(3)`                       |
| `bus:run(usec)`                                                               | see `sd_event_run(3)`                        |
| `bus:exit_loop()`                                                             | see `sd_event_exit(3)`                       |
| `bus:get_fd()`                                                                | see `sd_event_get_fd(3)`                     |
| `table = bus:context()`                                                       | see `sd_bus_message_set_destination(3)` etc. |
| `table = bus:credentials()`                                                   | see `sd_bus_query_sender_creds(3)`           |
| `usec = bus:get_method_call_timeout()`                                        | see `sd_bus_get_method_call_timeout(3)`      |
| `bus:set_method_call_timeout(usec)`                                           | see `sd_bus_set_method_call_timeout(3)`      |
| `res = bus:testmsg(typestr, args...)`                                         | test Lua->D-Bus->Lua message roundtrip       |
| `ret, res... = bus:call(dest, path, intf, member, typestr, args...)`          | plumbing, prefer lsdbus.proxy                |
| `ret, res... = bus:callr(dest, path, intf, member, typestr, args...)`         | `call` with raw variants in the results      |
| `ret, res... = bus:call_timeout(usec, dest, ...)`                             | `call` with a timeout, see below             |
| `ret, res... = bus:callr_timeout(usec, dest, ...)`                            | `callr` with a timeout, see below            |
| `slot = bus:call_async(callback, dest, path, intf, member, typestr, args...)` | plumbing async method invocation             |
| `slot = bus:call_async_timeout(usec, callback, dest, ...)`                    | `call_async` with a timeout, see below       |
| `slot = bus:add_object_vtable(path, vtab_raw)`                                | plumbing, use lsdbus.server instead          |


**Notes**:

- `call_timeout`, `callr_timeout` and `call_async_timeout` take the method call
  timeout for this call as their first argument, followed by the arguments of
  `call`, `callr` and `call_async`. `usec` is an integer from 1 to 2^63-1, or
  `math.huge` for no timeout. Anything else, 0 included, raises an argument
  error. For the bus' timeout (`set_method_call_timeout`), use the methods
  without `_timeout`. A call that times out fails as with the bus' timeout:
  `call` returns `false` and a `Timeout` error, the `call_async` callback gets
  `"__error__"` and a `NoReply` error. A call with `math.huge` waits until it is
  answered, the peer disconnects, the connection is closed or (async) the slot
  is unref'ed: a peer that never answers blocks `call_timeout` and keeps a
  `call_async_timeout` pending.

- `lsdb.open` accepts an optional string parameter to indicate which
  bus to open:
    - `new` (`sd_bus_open`)
    - `system` (`sd_bus_open_system`)
    - `user` (`sd_bus_open_user`)
    - `default` (`sd_bus_default`)
    - `default_system` (`sd_bus_default_system`)
    - `default_user` (`sd_bus_default_user`)

  If not given, default is `new`

- `evsrc` (event source) objects are garbage collected: when the Lua
  object is collected, the underlying event source is unreferenced and
  destroyed. To explicitly remove an event source before it goes out of
  scope, call its `unref` method. On Lua 5.4+, event sources support
  the `<close>` attribute for deterministic cleanup.

> **Note**: upon being collected the `default_*` type bus objects are
> only `flush`ed and `unref`ed, whereas on non default (`new`,
> `system` and `user`) bus objects `sd_bus_flush_close_unref` is
> called.

> **Note**: if there can be other in-process users that use the event
> loop (i.e. that call `loop` or `run`) in different threads and Lua
> states, to avoid interference it is advisable to create a new bus
> and event loop (using the `new`, `system` or `user` open variants).

### lsdbus.proxy

| Method                                         | Description                                           |
|------------------------------------------------|-------------------------------------------------------|
| `prxy = lsdbus.proxy.new(bus, srv, obj, intf)` | constructor                                           |
| `prxy(method, arg0, ...)`                      | call a D-Bus method                                   |
| `prxy:call(method, arg0, ...)`                 | same as above, long form                              |
| `prxy:HasMethod(method)`                       | check if prxy has a method with the given name        |
| `prxy:callt(method, ARGTAB, av)`               | call a method with a table of arguments               |
| `prxy:calltt(method, ARGTAB, av)`              | like `callt`, but returns a result table              |
| `prxy:callttAV(method, ARGTAB)`                | alias for `calltt(method, ARGTAB, true)`              |
| `prxy:call_async(method, callback, arg0, ...)` | call a method asynchronously (returns slot)           |
| `prxy:callr(method, arg0, ...)`                | raw call, will not unpack variants                    |
| `prxy:callrt(method, ARGTAB, av)`              | like `callt`, but will not unpack variants            |
| `prxy:Get(name)`                               | get a properties value                                |
| `prxy.name`                                    | short form, same as previous                          |
| `prxy:Getr(name)`                              | like `Get`, but will not unpack the variant           |
| `prxy:Set(name, value)`                        | set a property                                        |
| `prxy:SetAV(name, value)`                      | set a property (auto convert variants)                |
| `prxy.name = value`                            | short form for setting a property to value            |
| `prxy:GetAll(filter)`                          | get all properties that match the optional filter     |
| `prxy:GetAllr()`                               | like `GetAll` without filter, raw variants            |
| `prxy:SetAll(t)`                               | set all properties from a table                       |
| `prxy:HasProperty(prop)`                       | check if prxy has a property of the given name        |
| `prxy:Ping`                                    | call the `Ping` method on `org.freedesktop.DBus.Peer` |
| `prxy:error(err, msg)`                         | raise an error object (see below)                     |

*Notes*

- `callt` is a convenience method that can be used to invoke a method
  using named arguments: `b:callt{argA=2, argB="that"}`.
- `GetAll` accepts a filter which can be either
  1. a string [`read`|`readwrite`|`write`] describing the access mode
  2. a filter function that accepts `(name, value, description)` and
  returns `true` or `false` depending on whether the value shall be
  included in the result or not.
- automatic variant conversion (AV): `SetAV`, `callttAV` (or when
  passing the `av` arg as true to `callt` or `calltt`) will use
  `tovariant` to automatically convert Lua types to lsdbus
  variants. Currently supported are `a{sv}`, `v`, `av` and `a{iv}`.
- see *Internals* about how `lsdbus.proxy` works.
- `proxy:error` raises an error object (table) instead of a plain
  string. The object has the fields `name` (D-Bus error name), `msg`
  (human-readable message), `srv`, `obj` and `intf`. A `__tostring`
  metamethod formats the object identically to the former string
  error, so existing `tostring(e)` based error handling continues to
  work. Use `pcall` to catch the object and access individual fields
  directly.

### lsdbus.server

| Method                                            | Description                                                |
|---------------------------------------------------|------------------------------------------------------------|
| `vt = lsdbus.server.new(bus, path, intf, errhdl)` | create a new obj with the given path and interface         |
| `vt:call('METHOD', ...)`                          | locally call the D-Bus method handler                      |
| `vt(METHOD, ...)`                                 | same as above                                              |
| `vt:Get(PROPERTY)`                                | locally call the `get` function                            |
| `vt:Set(PROPERTY, value)`                         | locally call the `set` function                            |
| `vt:emit(SIGNAL, args...)`                        | emit a signal that is defined in the servers interface     |
| `vt:emitPropertiesChanged(prop0, ...)`            | emit a PropertiesChanged signal for one or more properties |
| `vt:emitAllPropertiesChanged(filter)`             | emit a PropertiesChanged signal for all properties         |
| `vt:HasMethod(METHOD)`                            | check if vt has a method                                   |
| `vt:HasProperty(PROPERTY)`                        | check if vt has a property                                 |
| `vt:HasSignal(SIGNAL)`                            | check if vt has a signal                                   |
| `vt:get_interface()`                              | return the original interface                              |
| `vt:unref()`                                      | remove the interface and release the resources             |
| `error("dbus.error.name\|message")`               | return a D-Bus error and message from a callback           |

**Notes**:

- the optional `errhdl` arg of `lsdbus.server.new` allows providing a
  custom error handler. See section "Error handling".
- The `emitAllPropertiesChanged(filter)` takes an optional filter
  function which accepts the property name and property table and
  returns true or false depending on whether the property shall be
  included in the `PropertiesChanged` signal or not.
- the vtable slot (`srv._slot`) is garbage collected which will remove
  the respective D-Bus interface. Call `srv:unref()` to explicitly
  remove the interface.

### lsdbus.job

| Method                                 | Description                                                  |
|----------------------------------------|--------------------------------------------------------------|
| `j = job.start(bus, fn, period, errh)` | run `fn` as a coroutine resumed every `period` usec          |
| `j:stop()`                             | stop (cancel) the job and clean up. Idempotent.              |
| `j:running()`                          | return `true` while the job is running                       |

See section [Long running jobs](#long-running-jobs) for details.

### slots

`slot` (`sd_bus_slot`) objects are returned by `match`,
`match_signal`, `server.new`, `call_async` and `lsdbus.watch_name`
calls.

| Method    | Description                               |
|-----------|-------------------------------------------|
| `unref()` | remove slot. calls `sd_bus_slot_unref(3)` |

All slot types are garbage collected: when the Lua object is collected,
the underlying slot is unreferenced and destroyed. On Lua 5.4+, slots
support the `<close>` attribute for deterministic cleanup.

> **Note**: you must hold a reference to a `vtable` or `match*` slot to
> prevent it from being garbage collected and removed. Typically one just
> stores a reference to the `srv` object returned by `server.new`.

The slot of a `call_async` is kept until its callback has been called,
so it need not be held. Unref it to cancel the call.


### event sources

`evsrc` (`sd_event_source`) objects are returned by `bus:add_signal`,
`bus:add_periodic`, `bus:add_io` and `bus:add_child`.

| Method                 | Description                                                                           |
|------------------------|---------------------------------------------------------------------------------------|
| `set_enabled(enabled)` | `enabled`: `lsdbus.SD_EVENT_[ON\|OFF\|ONESHOT]`. see `sd_event_source_set_enabled(3)` |
| `get_enabled()`        | returns `lsdbus.SD_EVENT_[ON\|OFF\|ONESHOT]`. see `sd_event_source_get_enabled(3)`    |
| `unref()`              | remove event source. calls `sd_event_source_unref(3)`                                 |

`evsrc` objects are garbage collected: when the Lua object is collected,
the underlying event source is unreferenced and destroyed. To explicitly
remove an event source before it goes out of scope, call `unref()`. On
Lua 5.4+, `<close>` is supported for deterministic cleanup:

```lua
local evsrc <close> = b:add_io(fd, lsdbus.EPOLLIN, cb)
```

> **Note**: you must hold a reference to an `evsrc` object to prevent it
> from being garbage collected and removed.


## Internals

### Introspection

The fourth parameter of `lsdbus.proxy.new` is typically a string
interface name, whose XML is then retrieved using the standard D-Bus
introspection interfaces and converted to a Lua representation using
`lsdb.xml_fromstr(xml)`. It is available as `proxy._intf`.

However, if introspection is not available, this Lua interface table
can be manually specified and provided directly as the fourth
parameter instead of a string. This way, `lsdb.proxy` can be used also
without introspection.

**Example**

```lua
intf = {
      name = 'foo.bar.myintf1',

      methods = {
         Foo = {},
         Bar = {
            { name='x', type='s', direction='in' },
            { name='y', type='u', direction='out' }
         },
      },

      properties = {
         Flip = {  type='s', access='readwrite' },
         Flop = { type='a{ss}', access='readwrite' },
         Flup = { type='s', access='read' },
      }
}

prx = proxy.new(b, 'foo.bar.ick1', '/my/nice/obj', intf)
print(prx)
srv: foo.bar.ick1, obj: /my/nice/obj, intf: foo.bar.myintf1
Methods:
  Foo () ->
  Bar (s) -> u
Properties:
  Flup: s, read
  Flip: s, readwrite
  Flop: a{ss}, readwrite
Signals:
```

## Tests

After installing lsdbus, the tests can be run from the project root as

```sh
$ ./scripts/test-runner.sh -r 3 -s
Launching peer test server...
running tests with Lua 5.4, luaunit args  -r 3 -s
using bus: default
..................................................................
Ran 66 tests in 0.166 seconds, 66 successes, 0 failures
OK
tests completed with exit code  0
Stopping peer test server with PID  1790834
```

This also starts the testserver peer service. The environment variable
`LUA_VERSION` can be set to specify which Lua version to use. All
arguments to the script are passed to luaunit.

To run in dedicated D-Bus session:

```sh
$ dbus-run-session -- ./scripts/test-runner.sh
...
```

## License

LGPLv2. A portion of the lsdbus type conversion is based on code from
systemd.

The Lua logo in the banner is Copyright (c) 1998 [Lua.org](https://www.lua.org),
graphic design by Alexandre Nakonechnyj.

## FAQ

### match or signal callbacks are never called

A subtle pitfall is to use a different bus connection object for
registering the callbacks than the one that later runs the event loop
(`:loop()` or `:run()`). This can happen if the bus is obtained twice
by calling `lsdb.open` *without* using the `*default*` open flags.

### Error `System.Error.ENOTCONN: Transport endpoint is not connected`

This happens if a non-default bus (open flags `new`, `user` and
`system`) goes out of scope and is collected.

### `System.Error.ENOTCONN` after exiting loop

After exiting the sd_event loop using `exit_loop`, the bus is
disconnected and can't be used anymore: sd-bus closes a bus attached
to an event loop when the loop exits (see
`sd_bus_set_close_on_exit(3)`). The simple workaround is to perform
any actions requiring the bus before exiting the loop.

## ChangeLog

(only API changes)

### 1.0.0

- first stable release, no changes since 1.0.0-rc4.

### 1.0.0-rc4

- build: the version reported by `lsdbus.version()` is the release tag in
  builds from a release tarball or a release rock too, where it used to be
  `unknown`. CMake takes it from `-DLSDBUS_VERSION=...` if given.
- `lsdbus.watch_name` sends its `GetNameOwner` query without a timeout (it had
  the bus' method call timeout, 25s by default), and reports the owner changes
  after a query that failed. Such a watch used to stay silent for good. It calls
  `bus:call_async_timeout` instead of `bus:call_async`.
- `bus:call_timeout`, `bus:callr_timeout` and `bus:call_async_timeout` call a
  method with a timeout for this call only, in usec, or `math.huge` for none.
- an error about a value that can not be converted to D-Bus names its message
  argument, counted in the signature, and its position in arrays and structs,
  e.g. `message argument #2 element 3 (integer expected, got string)`. The same
  value gives the same number for every caller (`bus:call`, a proxy, a signal, a
  server result). It used to name a Lua stack slot (`bad argument #7 (...)`,
  `failed to convert arg #7 (...)`), which differed per caller.
- `lsdb-call`, `lsdb-prop` and `lsdb-info`: an exact service, path or interface
  name wins over longer names containing it, e.g.
  `lsdb-call org.freedesktop.DBus,/org/freedesktop/DBus,org.freedesktop.DBus,ReloadConfig`
  no longer fails as ambiguous with `org.freedesktop.DBus.Debug.Stats`.
  `lsdbus.find_proxy` resolves the same way.

### 1.0.0-rc3

- build: without a build type and without C flags, CMake builds
  `RelWithDebInfo` (`-O2 -g -DNDEBUG`) instead of without any `-O`
  flag. `core.so` exports only `luaopen_lsdbus_core`.
  `-DUSE_MXML=OFF` installs the expat backend only with
  `-DUSE_EXPAT=ON`; without it `lsdbus.xml_fromstr` is `nil`.
- the slot returned by `bus:add_object_vtable` keeps its vtable
  table alive. The handlers got `nil` instead of that table once it
  had been collected.
- an error handler of `lsdbus.server.new` that returns no longer
  turns a failed call into a successful one: the original error
  propagates, unless the handler raises another one. `vt:call`,
  `vt:Get` and `vt:Set` go through the error handler too.
- `vt(METHOD, ...)` on the object returned by `lsdbus.server.new`
  calls the method handler locally, as documented. It used to fail
  with "attempt to call a table value".
- `lsdbus.open` completes the connection to the bus (authentication
  and `Hello`) instead of leaving that to the first use. It fails
  right away if the connection is refused, waits for a daemon that
  does not answer (up to its timeouts), and raises the
  `Disconnected` error for a shared `default*` bus that is closed.
  A bus that was first used more than ~30s after opening it used to
  fail with `System.Error.ENOTCONN`, as the bus daemon had dropped
  the unauthenticated connection.
- the slot returned by `call_async` need not be held any more: the
  call stays pending until its callback has been called. It used to
  be cancelled without notice when the slot was collected. `unref`
  of the slot still cancels it.
- write-only properties are no longer part of `GetAll` (they are
  flagged `SD_BUS_VTABLE_PROPERTY_EXPLICIT`). `GetAll` used to fail
  for an interface with a write-only property.
- a method or property getter result that can not be converted to
  D-Bus names the method or property and the reason in the message
  of the D-Bus error, instead of just `invalid return value`.
  `emit_properties_changed` (`vt:emitPropertiesChanged`) raises with
  the reason a getter failed. It used to raise with the text of the
  errno sd-bus maps the error to (e.g. `Permission denied`).
- **BREAKING**: a string with data after a NUL byte is rejected with
  an error when it is converted to a D-Bus string. It used to be cut
  off at that byte. NUL bytes at its end (the padding of a fixed-size
  field) are dropped as before.
- **BREAKING**: a file descriptor (`h`) in the results of `bus:call`
  is a duplicate owned by the caller, which must close it. It used
  to be closed already when `bus:call` returned (see
  [Type mapping](#type-mapping)).
- callbacks registered from a coroutine (e.g. in a `lsdbus.job`) run
  on the Lua state that runs the loop and get its bus as `bus`
  argument. They used to run on the coroutine, with a wrong `bus`,
  and crashed once the coroutine was collected. The same holds for
  the property getters called by `emit_properties_changed`.
- a server object can be removed from one of its own handlers
  (`vt:unref()`), which used to crash. A handler of it that is called
  after that, e.g. a getter via `emit_properties_changed`, fails with
  `org.freedesktop.DBus.Error.UnknownObject` ("object removed").
- added `lsdbus.watch_name(bus, name, callback)`: calls `callback`
  from the event loop with the current owner of a bus name and on
  every change of it (see [Watching a bus name](#watching-a-bus-name)).
- added `lsdbus.service_name_is_valid(name)`.
- **BREAKING**: `b:loop()` and `b:run()` raise an
  `org.freedesktop.DBus.Error.Disconnected` error when the bus
  connection is lost. `b:loop()` used to keep running without the
  bus, and `b:exit_loop()` failed with "bus not attached" (see
  [Event loop](#event-loop)). Running a loop again after
  `b:exit_loop()` raises "event loop has exited" instead of hanging.

### 1.0.0-rc2

- **BREAKING**: `proxy.new` with a Lua interface table raises an
  error if a method arg has no valid `direction` (`in` or `out`).
  Such args used to be left out of the call silently. Introspected
  XML is not affected: there a missing `direction` defaults to `in`,
  as the D-Bus specification defines.
- **BREAKING**: the `lsdb-call`, `lsdb-prop` and `lsdb-emit` tools
  encode variant arguments (`v`, `av`, `a{sv}`, `a{iv}`) from plain
  Lua values via `lsdbus.tovariant`, e.g. `lsdb-call ...
  "{opts={a=1}}"`. Hand-encoded variants such as `{'s','x'}` are now
  encoded a second time; pass them with the new `-R` (raw variants)
  flag instead. `-R` also disables decoding of variants in the output
  of `lsdb-call`, `lsdb-prop` and `lsdb-mon`.
- `bus:match_signal` and `bus:match` accept an optional `raw` argument
  to receive signal arguments with variants not unpacked.
- added `proxy:callrt`, `proxy:Getr` and `proxy:GetAllr`, the raw
  (variants not unpacked) versions of `callt`, `Get` and `GetAll`.

### 1.0.0-rc1

- **BREAKING** (LuaJIT only): the 64bit integer slots `t` and `x` now
  decode to `uint64_t` / `int64_t` cdata when the value exceeds 2^53,
  where a Lua number (a double there) silently lost precision. Values
  up to 2^53 are still returned as plain Lua numbers, so only the
  range that used to decode incorrectly is affected. `type()`
  therefore depends on the value, and cdata does not concatenate, is
  rejected by `math.*` and does not work as a table key equivalent to
  the number.
- (LuaJIT only) 64bit integer cdata is now accepted in every D-Bus
  integer slot (`y`, `n`, `q`, `i`, `u`, `x`, `t`, `h`) and by
  `lsdbus.tovariant`, so values beyond 2^53 can be sent too.
  Acceptance is by width, so `int64_t`, `uint64_t` and friends all
  work, as do `long` and `size_t` where they are 64 bit wide (LP64);
  narrower cdata does not. See [LuaJIT specifics](#luajit-specifics).
- **BREAKING**: `lsdbus.tovariant` (and everything built on it such as
  `tovariant2`, `proxy:SetAV` and `proxy:callttAV`) encodes an empty
  Lua table as an empty dict `a{sv}` instead of `a{iv}`. Almost all
  D-Bus APIs that accept variant dictionaries expect `a{sv}`, so
  empty option tables used to be rejected by the peer with a type
  mismatch. Code that relies on the old behavior must construct the
  variant explicitly: `{ 'a{iv}', {} }`.
- **BREAKING**: `b:add_periodic` rejects a `period` of 0 with an error
  (it used to hang the process in the timer rearm loop once the
  callback fired). This also applies to `lsdbus.job.start`.
- `b:add_periodic`: passing an explicit `nil` for the `enabled`
  argument now means *default* (enabled), consistent with omitting
  the argument. Previously `nil` disabled the event source.
- a Lua error raised in a `match`/`match_signal` or `call_async`
  callback no longer terminates the event loop. As for the other
  event callbacks, the error is reported to stderr and the loop keeps
  running.
- non-string error values raised in server method/property handlers
  (e.g. tables with a `__tostring` metamethod) are now rendered into
  the D-Bus error message instead of being dropped.
- added `lsdbus.job`: helper for running long running jobs in slices
  from the event loop (see section [Long running jobs](#long-running-jobs)).
- **BREAKING**: all handles are now garbage collected. `match*` slots
  and `evsrc` objects are no longer set to *floating* on GC — they are
  unreferenced and destroyed like all other handle types. Make sure to hold a
  reference to any handle you want to keep alive. On Lua 5.4+, handles
  support the `<close>` attribute for deterministic cleanup.

### 0.9.0 and earlier

- `proxy:error` now throws an error object (table with fields `name`,
  `msg`, `srv`, `obj`, `intf`) instead of a plain string. The object
  has a `__tostring` metamethod that produces the same format as
  before, so `tostring(e)` based error handling is unchanged.
- proxy methods `callt` and `calltt` support an extra parameter `av`
  to enable automatic encoding of variants from Lua types (akin to
  `SetAV` for properties). If omitted, the behavior is the same as
  before. `callttAV` is a convenience method for calling `calltt` with
  `av=true`.
- `b:add_periodic`: accepts additional argument `enabled` which defines
  if periodic event should be enabled or disabled after creation. The
  default value is `true` == `enabled`.
- added `proxy:SetAV` (Auto Variant) property set method
- `lsdbus.server`: prefixing of internal fields (`.bus`, `.path`,
  `.slot`, `.intf`) with `_` to prevent name collisions with user
  fields. The low-level vtable is moved to `._vt)`.
- constructors are now functions: use `lsdbus.server.new` and
  `lsdbus.proxy.new` instead of `lsdbus.server:new` and
  `lsdbus.proxy:new` respectively.
- `lsdb.open()` now defaults to `new`, i.e. `sd_bus_open(3)`. This is
  the safer default, since it will not piggy back onto a potentially
  existing event loop.
- added `bus:get_fd()` (see `sd_event_get_fd(3)`)
- added `bus:release_name`
- **vtab slots are now also garbage collected**. So make sure to hold
  onto the vtab object returned by `server:new` (this itself contains
  a ref to the slot `.slot`) or the interface will disappear after
  the next GC cycle.
- `b:add_signal`: takes a numeric signals numbers instead of a
  string. the `lsdbus` module defines constants for supported signals.
- additional parameter for callbacks. The callbacks for `match`,
  `match_signal`, `call_async`, `add_signal`, `add_periodic` and
  `add_io` receive the `bus` object as an additional first
  parameter. This avoids the need to pass the bus (e.g. for
  `b:exit_loop()` via the scope.
  The server method `handler` and property `get` and `set` handlers
  receive the `vtable` table returned from `lsdbus.server.new`. Again
  this avoids the need to pass the `bus` object in via the scope and
  moreover provides a table that can be freely used to store state
  such as property values.
