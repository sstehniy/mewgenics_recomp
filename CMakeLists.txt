cmake_minimum_required(VERSION 3.24)
project(MewgenicsMac LANGUAGES C CXX OBJC)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin" OR NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
  message(FATAL_ERROR "Run ./setup.sh on Apple Silicon to configure the native build")
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POLICY_DEFAULT_CMP0077 NEW)
set(BUILD_SHARED_LIBS OFF)
include(cmake/Dependencies.cmake)

function(add_guest target generated)
  add_library(${target}_guest OBJECT ${ARGN})
  target_include_directories(${target}_guest PRIVATE "${runtime}/include" "${generated}")
  target_compile_options(${target}_guest PRIVATE -O1 -w -fwrapv -fno-strict-aliasing
    -ffp-contract=off -fno-unwind-tables -fno-asynchronous-unwind-tables)
  file(STRINGS "${port}/config/o0_units.txt" slow_units REGEX "^[a-z]")
  foreach(unit IN LISTS slow_units)
    set_source_files_properties("${generated}/${unit}.c" PROPERTIES COMPILE_OPTIONS -O0)
  endforeach()
endfunction()

# The runtime's import and dispatch headers are specific to each translated input.
function(add_mac_host target generated)
  add_guest(${target} "${generated}" ${ARGN})
  file(GLOB sources CONFIGURE_DEPENDS "${runtime}/src/*.c")
  list(REMOVE_ITEM sources "${runtime}/src/w64_jit.c")
  add_executable(${target} ${sources} "${runtime}/include/eh64.c"
    "${runtime}/src/glsl_xlate.cpp" $<TARGET_OBJECTS:${target}_guest>)
  target_include_directories(${target} PRIVATE "${runtime}/include" "${runtime}/src"
    "${generated}" "${third_party}/glslang-14.3.0" "${third_party}/angle-ios/include")
  target_compile_options(${target} PRIVATE -O2 -fwrapv -fno-strict-aliasing -ffp-contract=off -fsigned-char)
  target_link_libraries(${target} PRIVATE SDL3::SDL3-static glslang
    glslang-default-resource-limits SPIRV spirv-cross-glsl spirv-cross-core)
endfunction()

# Only the freestanding test goes through the lifter during setup.
find_program(ZIG zig REQUIRED)
set(python "${CMAKE_CURRENT_SOURCE_DIR}/build/venv/bin/python")
set(fixture "${CMAKE_CURRENT_BINARY_DIR}/fixture")
set(gen "${fixture}/gen")
set(units "${gen}/recomp_funcs_0000.c" "${gen}/recomp_dispatch.c" "${gen}/recomp_imports.c")
set(lifter "${third_party}/pcrecomp/tools/lift")
add_custom_command(
  OUTPUT ${units} "${gen}/recomp_dispatch.h" "${gen}/recomp_funcs.h" "${fixture}/test.exe"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${fixture}"
  COMMAND "${CMAKE_C_COMPILER}" -target x86_64-pc-windows-msvc -O1 -c
          "${CMAKE_CURRENT_SOURCE_DIR}/tests/fixture.c" -o "${fixture}/test.obj"
  COMMAND "${ZIG}" lld-link /entry:entry /subsystem:console /nodefaultlib /base:0x140000000
          "/out:${fixture}/test.exe" "${fixture}/test.obj"
  COMMAND "${python}" "${port}/tools/pdata_catalog.py" "${fixture}/test.exe" "${fixture}/functions.txt"
  COMMAND "${python}" "${lifter}/generate64.py" "${fixture}/test.exe" "${fixture}/functions.txt" "${gen}"
  COMMAND "${python}" "${port}/tools/directcalls.py" "${gen}" "${port}/config/keep_dispatch.txt"
  COMMAND "${python}" "${port}/tools/shadowcpu.py" "${gen}" "${port}/config/o0_units.txt"
  DEPENDS tests/fixture.c "${lifter}/generate64.py" "${lifter}/lift64_cpu.py"
          "${port}/tools/pdata_catalog.py" "${port}/tools/directcalls.py" "${port}/tools/shadowcpu.py"
          "${port}/config/keep_dispatch.txt" "${port}/config/o0_units.txt"
  VERBATIM)
add_mac_host(preflight "${gen}" ${units})
target_sources(preflight PRIVATE tests/preflight.c)
enable_testing()
add_test(NAME win64 COMMAND preflight --fixture "${fixture}/test.exe")
add_test(NAME metal COMMAND preflight --metal)
set_tests_properties(win64 metal PROPERTIES TIMEOUT 60)

# ./translate.sh writes these files. Build them with ./compile.sh.
set(game_gen "${CMAKE_CURRENT_SOURCE_DIR}/build/game/gen")
file(GLOB game_units CONFIGURE_DEPENDS "${game_gen}/recomp_*.c")
if(game_units)
  add_guest(mewgenics "${game_gen}" ${game_units})
  set_target_properties(mewgenics_guest PROPERTIES EXCLUDE_FROM_ALL ON)
endif()
