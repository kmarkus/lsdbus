cmake_minimum_required(VERSION 3.20)

project(lsdbus LANGUAGES C)
set(CMAKE_C_STANDARD 11)

# without a build type the compiler gets no optimization flag at all.
# not when C flags are given (CFLAGS, -D or a toolchain file, e.g.
# Yocto): the build type's flags would override them
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES
    AND "${CMAKE_C_FLAGS}" STREQUAL "")
  set(CMAKE_BUILD_TYPE RelWithDebInfo CACHE STRING "build type" FORCE)
endif()

include(GNUInstallDirs)

find_package(PkgConfig REQUIRED)
pkg_check_modules(SYSTEMD REQUIRED libsystemd>=242)

option(USE_MXML  "Build with mxml XML parsing support (C library)" ON)
option(USE_EXPAT "Build with luaexpat XML parsing fallback (pure Lua)" OFF)

# the luarocks build passes both through unset unless overridden there
if("${USE_MXML}" STREQUAL "" AND "${USE_EXPAT}" STREQUAL "")
  set(USE_MXML OFF)
  set(USE_EXPAT ON)
endif()

set(MXML_COMPILE_DEFS "")
if(USE_MXML)
  pkg_check_modules(MXML mxml4)
  if(MXML_FOUND)
    set(MXML_COMPILE_DEFS HAVE_MXML4)
  else()
    pkg_check_modules(MXML REQUIRED mxml)
  endif()
  list(APPEND MXML_COMPILE_DEFS HAVE_XML_MXML)
  message(STATUS "XML backend: mxml")
elseif(USE_EXPAT)
  message(STATUS "XML backend: luaexpat (pure Lua fallback)")
else()
  message(STATUS "XML backend: none (xml_fromstr/xml_fromfile unavailable)")
endif()

set(CONFIG_LUA_VER "" CACHE STRING "build for exact Lua version")

# set by the luarocks build to the Lua it installs for; pkg-config would just
# pick the newest lua*.pc and silently build a module that fails to load
set(CONFIG_LUA_BIN "" CACHE FILEPATH "Lua interpreter to build against")
set(CONFIG_LUA_INCDIR "" CACHE PATH "Lua include dir to build against")

if(NOT "${CONFIG_LUA_INCDIR}" STREQUAL "")
  set(LUA_INCLUDE_DIRS "${CONFIG_LUA_INCDIR}")
  set(LUA_MODULE_NAME "${CONFIG_LUA_BIN}")
elseif(NOT "${CONFIG_LUA_VER}" STREQUAL "")
  pkg_search_module(LUA "lua${CONFIG_LUA_VER}" REQUIRED)
else()
  pkg_search_module(LUA lua5.4 lua5.3 luajit lua5.2 lua5.1 lua REQUIRED)
endif()

if (NOT "${CONFIG_LUA_INCDIR}" STREQUAL "")
  # ask the interpreter itself, so luajit reports its 5.1 ABI version
  execute_process(COMMAND ${CONFIG_LUA_BIN} -e "io.write(_VERSION:match('%d+%.%d+'))"
    OUTPUT_VARIABLE LUA_VER COMMAND_ERROR_IS_FATAL ANY)
elseif ("${LUA_MODULE_NAME}" STREQUAL "luajit")
  pkg_get_variable(LUA_VER ${LUA_MODULE_NAME} abiver)
else()
  # remove minor version (meta-oe pc file has no major_version)
  pkg_get_variable(LUA_VER ${LUA_MODULE_NAME} version)
  string(REGEX MATCH "^([0-9]+\\.[0-9]+)" LUA_VER ${LUA_VERSION})
endif()

message(STATUS "Found ${LUA_MODULE_NAME} (${LUA_VER})")

if( "${LUA_VER}" STREQUAL "5.1" OR "${LUA_VER}" STREQUAL "5.2" )
  find_file(COMPAT53 compat-5.3.h PATH_SUFFIXES "lua${LUA_VER}")

  if(NOT COMPAT53)
    message(FATAL_ERROR "failed to find compat-5.3.h for lua${LUA_VER}, please install lua-compat53-dev")
  else()
    message(STATUS "lua-compat53 found")
  endif()
  cmake_path(GET COMPAT53 PARENT_PATH COMPAT53_DIR)
endif()

# set by the release rockspecs: luarocks drops .git after cloning.
# else git archive (release tarballs) fills in src/VERSION via
# export-subst; in a checkout it stays unexpanded and git describe is used
# for this configure only: a later one without -D must not keep it
set(LSDBUS_VERSION_OVERRIDE "${LSDBUS_VERSION}")
unset(LSDBUS_VERSION CACHE)
set(LSDBUS_VERSION "${LSDBUS_VERSION_OVERRIDE}")
if("${LSDBUS_VERSION}" STREQUAL "")
  file(STRINGS src/VERSION LSDBUS_VERSION LIMIT_COUNT 1)
endif()
# unexpanded, or left as %(...) by git < 2.35
if("${LSDBUS_VERSION}" MATCHES "^\\$Format|%\\(" OR "${LSDBUS_VERSION}" STREQUAL "")
  set(LSDBUS_VERSION "unknown")
  find_package(Git QUIET)
  if(Git_FOUND)
    execute_process(
      COMMAND ${GIT_EXECUTABLE} describe --tags --match "[0-9]*.[0-9]*.[0-9]*" --always --dirty
      WORKING_DIRECTORY ${CMAKE_SOURCE_DIR}
      OUTPUT_VARIABLE GIT_VERSION
      OUTPUT_STRIP_TRAILING_WHITESPACE
      ERROR_QUIET
      RESULT_VARIABLE GIT_RESULT
    )
    if(GIT_RESULT EQUAL 0)
      set(LSDBUS_VERSION "${GIT_VERSION}")
    endif()
  endif()
endif()
message(STATUS "lsdbus version: ${LSDBUS_VERSION}")
configure_file(src/lsdbus_version.h.in ${CMAKE_CURRENT_BINARY_DIR}/lsdbus_version.h)

set(LSDBUS_SRCS
  src/errparse.c
  src/evl.c
  src/lsdbus.c
  src/message.c
  src/vtab.c
)
if(USE_MXML)
  list(APPEND LSDBUS_SRCS src/introspect.c)
endif()

set(CONFIG_LUADIR "${CMAKE_INSTALL_PREFIX}/share/lua/${LUA_VER}" CACHE STRING "lua script dir")
set(CONFIG_LIBDIR "${CMAKE_INSTALL_PREFIX}/lib/lua/${LUA_VER}" CACHE STRING "lua lib dir")

set(LSDBUS_INST_DIR
  ${CONFIG_LIBDIR}/lsdbus/)

add_library(core SHARED ${LSDBUS_SRCS})
target_compile_options(core PRIVATE -Wall -Wextra)
target_compile_definitions(core PRIVATE LIBSYSTEMD_VERSION=${SYSTEMD_VERSION} ${MXML_COMPILE_DEFS})
target_include_directories(core PRIVATE ${LUA_INCLUDE_DIRS} ${COMPAT53_DIR} ${MXML_INCLUDE_DIRS} ${CMAKE_CURRENT_BINARY_DIR})
target_link_libraries(core ${SYSTEMD_LIBRARIES} ${MXML_LIBRARIES})
# only luaopen_lsdbus_core is exported: generic names like regtab_get
# or luaL_checkpath could clash with those of other modules
set_target_properties(core PROPERTIES PREFIX "" C_VISIBILITY_PRESET hidden)
install(TARGETS core LIBRARY DESTINATION ${LSDBUS_INST_DIR})

install(FILES
  src/lsdbus/init.lua
  src/lsdbus/proxy.lua
  src/lsdbus/server.lua
  src/lsdbus/job.lua
  src/lsdbus/common.lua
  src/lsdbus/error.lua
  DESTINATION ${CONFIG_LUADIR}/lsdbus/
  )

# init.lua falls back to it if mxml is not built in
if(USE_EXPAT)
  install(FILES src/lsdbus/expat.lua DESTINATION ${CONFIG_LUADIR}/lsdbus/)
endif()

set(LSDB_TOOLS
  tools/lsdb-call
  tools/lsdb-emit
  tools/lsdb-info
  tools/lsdb-mon
  tools/lsdb-prop)

install(PROGRAMS ${LSDB_TOOLS} DESTINATION ${CMAKE_INSTALL_BINDIR})

option(INSTALL_TESTS "Install the unit tests to CONFIG_TESTDIR" OFF)
set(CONFIG_TESTDIR "${CMAKE_INSTALL_DATADIR}/lsdbus/test" CACHE STRING "unit test install dir")

if(INSTALL_TESTS)
  install(DIRECTORY test/ DESTINATION ${CONFIG_TESTDIR})
  # run by TestDisconnect.TestReconnectExample
  install(FILES examples/reconnect.lua DESTINATION ${CONFIG_TESTDIR}/examples)
  # run by TestTools from ../tools, as in the source tree
  get_filename_component(TESTDIR_PARENT ${CONFIG_TESTDIR} DIRECTORY)
  # not executable: run with the test interpreter, and no shebang
  # dependency for packagers
  install(FILES ${LSDB_TOOLS} DESTINATION ${TESTDIR_PARENT}/tools)
endif()
