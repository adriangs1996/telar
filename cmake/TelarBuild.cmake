include_guard(GLOBAL)

# The settings every telar C++ target builds with: the language standard and module
# scanning, the toolchain gates, the compile job pool, ThinLTO and telar::build_flags.

# The module ABI, diagnostics layouts and toolchain are selected once per build.
# Importers cannot change a compiled interface with their own preprocessor flags.
set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_CXX_SCAN_FOR_MODULES ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
# Module units import std: a textual standard library in every global module
# fragment is serialized into each BMI and merged again by every importer.
set(CMAKE_CXX_MODULE_STD ON)
if(NOT "23" IN_LIST CMAKE_CXX_COMPILER_IMPORT_STD)
  message(FATAL_ERROR "This toolchain cannot provide import std for C++23; configure through tools/cpp so the pinned libc++ and CMake's import std gate are selected")
endif()
option(TELAR_DIAGNOSTICS "Enable allocation and timing diagnostics outside Debug" OFF)
option(TELAR_SANITIZERS "Instrument all owned C++ targets with ASan/UBSan" OFF)
set(TELAR_PGO "" CACHE STRING "Profile-guided optimization: generate counters or use a merged profile file")

if(NOT CMAKE_GENERATOR STREQUAL "Ninja")
  message(FATAL_ERROR "Telar C++ modules require Ninja; run python3 tools/bootstrap-cpp.py and configure with -G Ninja")
endif()
if(NOT CMAKE_CXX_COMPILER_ID STREQUAL "Clang" OR CMAKE_CXX_COMPILER_VERSION VERSION_LESS 23.1.5)
  message(FATAL_ERROR "Telar requires LLVM Clang 23.1.5 or newer. Use the pinned tools/bootstrap-cpp.py toolchain (AppleClang cannot scan these modules).")
endif()

if(TELAR_PGO STREQUAL "generate")
  add_compile_options(-fprofile-generate)
  add_link_options(-fprofile-generate)
elseif(TELAR_PGO)
  get_filename_component(telar_profile "${TELAR_PGO}" ABSOLUTE)
  if(NOT EXISTS "${telar_profile}" OR IS_DIRECTORY "${telar_profile}")
    message(FATAL_ERROR "TELAR_PGO needs a merged LLVM profile file: ${telar_profile}")
  endif()

  # A retrained profile changes the compiler command even if its input name stays the same.
  file(SHA256 "${telar_profile}" telar_profile_hash)
  set(telar_build_profile "${CMAKE_BINARY_DIR}/telar-pgo-${telar_profile_hash}.profdata")
  configure_file("${telar_profile}" "${telar_build_profile}" COPYONLY)
  add_compile_options("-fprofile-use=${telar_build_profile}")
  add_link_options("-fprofile-use=${telar_build_profile}")
endif()

# Archive and index each static library in one llvm-ar run, with no separate ranlib.
get_filename_component(telar_compiler_dir "${CMAKE_CXX_COMPILER}" DIRECTORY)
find_program(telar_llvm_ar NAMES llvm-ar HINTS "${telar_compiler_dir}" NO_DEFAULT_PATH)
if(telar_llvm_ar)
  set(CMAKE_AR "${telar_llvm_ar}" CACHE FILEPATH "Archiver" FORCE)
  set(CMAKE_C_ARCHIVE_CREATE "${telar_llvm_ar} qcs <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_CXX_ARCHIVE_CREATE "${telar_llvm_ar} qcs <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_OBJC_ARCHIVE_CREATE "${telar_llvm_ar} qcs <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_OBJCXX_ARCHIVE_CREATE "${telar_llvm_ar} qcs <TARGET> <LINK_FLAGS> <OBJECTS>")
  set(CMAKE_C_ARCHIVE_FINISH ":")
  set(CMAKE_CXX_ARCHIVE_FINISH ":")
  set(CMAKE_OBJC_ARCHIVE_FINISH ":")
  set(CMAKE_OBJCXX_ARCHIVE_FINISH ":")
endif()

# Clang reads the BMIs a translation unit imports into its heap: a unit of this tree peaks at
# 0.2 GiB at the median and, the largest test of the GUI with sanitizers, at 1.7 GiB. Scheduling
# by core count alone drives a machine with less than 2 GiB per core into swap, which costs far
# more than the lost parallelism, so each compilation is given 2 GiB.
cmake_host_system_information(RESULT telar_memory_mib QUERY TOTAL_PHYSICAL_MEMORY)
cmake_host_system_information(RESULT telar_core_count QUERY NUMBER_OF_LOGICAL_CORES)
math(EXPR telar_default_compile_jobs "${telar_memory_mib} / 2048")
if(telar_default_compile_jobs GREATER telar_core_count)
  set(telar_default_compile_jobs ${telar_core_count})
elseif(telar_default_compile_jobs LESS 1)
  set(telar_default_compile_jobs 1)
endif()
set(TELAR_COMPILE_JOBS ${telar_default_compile_jobs} CACHE STRING "Parallel compilations in one build")
set_property(GLOBAL PROPERTY JOB_POOLS telar_compile=${TELAR_COMPILE_JOBS})
set(CMAKE_JOB_POOL_COMPILE telar_compile)

# The warnings every telar process compiles with. A field a designated initializer leaves out is
# value-initialized, which is how this tree asks for a field's default, so only the designated
# variant of -Wmissing-field-initializers is off: a positional initializer still reports a field
# it misses.
set(TELAR_WARNINGS -Wall -Wextra -Wpedantic -Wno-missing-designated-field-initializers)

# The pinned toolchain compiles against its libc++ through CMAKE_CXX_FLAGS, which CMake also hands
# the link step, and links that libc++ itself after -nostdlib++. The driver then reports
# -stdlib=libc++ unused on every link; nothing a link drops is compiled code.
add_link_options("$<$<LINK_LANGUAGE:CXX,OBJCXX>:-Wno-unused-command-line-argument>")

# The build-wide variants every telar target compiles and links with. A library
# passes them on to its importers (telar_modules), so a module interface is
# compiled with the flags of the code that imports it; a target that imports
# none links them itself.
add_library(telar-build-flags INTERFACE)
add_library(telar::build_flags ALIAS telar-build-flags)
set_target_properties(telar-build-flags PROPERTIES EXPORT_NAME build_flags)
target_compile_definitions(telar-build-flags INTERFACE TELAR_DEBUG=$<CONFIG:Debug>
  TELAR_DIAGNOSTICS=$<OR:$<CONFIG:Debug>,$<BOOL:${TELAR_DIAGNOSTICS}>>)
# Disable automatic FMA contraction uniformly across all C++/ObjC++ targets so layout math is
# deterministic and CMake does not synthesize duplicate BMIs for every lib/* module imported by
# the GUI.
target_compile_options(telar-build-flags INTERFACE "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-ffp-contract=off>")
# What safe Rust defines where C++ leaves the behavior undefined (lib/tbc/docs/rust-parity.md, G6
# and G7): signed arithmetic wraps, as Rust's does in release; no access is assumed apart from
# another by its type, as Rust assumes none; a loop without side effects is not assumed to end; and
# a float converted out of an integer's range saturates, NaN to zero, as Rust's `as` does. A
# division by zero and a shift past the width trap, as Rust panics; so does reaching the end of a
# function that returns a value, which a switch over an enumeration does for a value no case names.
# A sanitizer build reports the traps instead. libc++ checks the preconditions of the standard
# types telar still uses, such as std::string_view and std::span, as Rust checks a slice's.
#
# They change the language a unit is compiled in, so they go in the flags every unit takes, the std
# module's too: a module built without them cannot be imported by a unit built with them, which
# clangd, building std once, would refuse. Managed dependencies are built and keyed without them
# (managed_build.cmake), and libc++ keeps units of different hardening modes apart where they link.
set(TELAR_LANGUAGE_FLAGS "-fwrapv -fno-strict-aliasing -fno-finite-loops -fno-strict-float-cast-overflow")
if(NOT TELAR_SANITIZERS)
  string(APPEND TELAR_LANGUAGE_FLAGS " -fsanitize=integer-divide-by-zero,shift -fsanitize-trap=integer-divide-by-zero,shift")
endif()
set(TELAR_CXX_LANGUAGE_FLAGS "${TELAR_LANGUAGE_FLAGS} -D_LIBCPP_HARDENING_MODE=_LIBCPP_HARDENING_MODE_FAST")
if(NOT TELAR_SANITIZERS)
  string(APPEND TELAR_CXX_LANGUAGE_FLAGS " -fsanitize=return -fsanitize-trap=return")
endif()
foreach(language IN ITEMS C OBJC)
  string(APPEND CMAKE_${language}_FLAGS " ${TELAR_LANGUAGE_FLAGS}")
endforeach()
foreach(language IN ITEMS CXX OBJCXX)
  string(APPEND CMAKE_${language}_FLAGS " ${TELAR_CXX_LANGUAGE_FLAGS}")
endforeach()
# The warnings that see undefined behavior for certain are errors.
target_compile_options(telar-build-flags INTERFACE
  "$<$<COMPILE_LANGUAGE:C,CXX,OBJC,OBJCXX>:-Werror=return-type;-Werror=unsequenced;-Werror=uninitialized;-Werror=invalid-noreturn>")
# A frame larger than the guard page probes each page it spans, so a stack overflow faults on the
# guard page instead of writing past it, as Rust's stack probes make it. Clang ignores the flag on
# arm64 macOS (lib/tbc/docs/rust-parity.md).
if(NOT APPLE)
  target_compile_options(telar-build-flags INTERFACE "$<$<COMPILE_LANGUAGE:C,CXX>:-fstack-clash-protection>")
endif()
# A Debug build describes lines alone unless it is asked for more: a backtrace, a sanitizer report
# and a breakpoint on a line need nothing else, and describing every type and variable as well takes
# an eighth of the time of each compilation and two thirds of each object. full is for a debugger
# that reads variables. The option follows CMake's -g, so it is the one that counts.
set(TELAR_DEBUG_INFO "lines" CACHE STRING "Debug information of a Debug build: lines, or full to inspect variables")
set_property(CACHE TELAR_DEBUG_INFO PROPERTY STRINGS lines full)
if(NOT TELAR_DEBUG_INFO MATCHES "^(lines|full)$")
  message(FATAL_ERROR "TELAR_DEBUG_INFO must be lines or full, not '${TELAR_DEBUG_INFO}'")
endif()
if(TELAR_DEBUG_INFO STREQUAL "lines")
  target_compile_options(telar-build-flags INTERFACE $<$<CONFIG:Debug>:-gline-tables-only>)
endif()
if(TELAR_SANITIZERS)
  target_compile_options(telar-build-flags INTERFACE -fsanitize=address,undefined -fno-omit-frame-pointer)
  target_link_options(telar-build-flags INTERFACE -fsanitize=address,undefined)
endif()

# Run the tbc Clang compiler plugin during C++ / Objective-C++ compilation so custom [[tbc::...]]
# attributes parse natively (no macro header) and borrow-checking, interface-bodies, blank-lines,
# and standard-containers run in the same parse without double-parsing every unit.
option(TELAR_TBC_PLUGIN "Load tbc-plugin.so during C++ compilation" ON)
set(TBC_PLUGIN "" CACHE FILEPATH "Path to tbc-plugin.so; defaults to lib/tbc/out/release/tbc-plugin.so")
if(TELAR_TBC_PLUGIN)
  set(telar_tbc_plugin "${TBC_PLUGIN}")
  if(NOT telar_tbc_plugin)
    set(telar_tbc_plugin "${CMAKE_SOURCE_DIR}/lib/tbc/out/release/tbc-plugin.so")
  endif()
  if(EXISTS "${telar_tbc_plugin}")
    # Only the macOS units have had the blank lines of docs/code-style.md applied, and been measured
    # free of safety reports (lib/tbc/docs/rust-parity.md, phase 8).
    set(telar_tbc_plugin_checks "lifetime,interface-bodies,standard-containers")
    if(APPLE)
      string(APPEND telar_tbc_plugin_checks ",blank-lines,safety")
    endif()
    # Loaded again as a pass plugin, it also drops the annotations its attributes lower to, which
    # would keep a marked local on the stack and an out-of-line copy of a marked inline function.
    target_compile_options(telar-build-flags INTERFACE
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin=${telar_tbc_plugin}>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fpass-plugin=${telar_tbc_plugin}>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-checks=${telar_tbc_plugin_checks}>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-warnings-as-errors>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-interface-allowlist=${CMAKE_SOURCE_DIR}/docs/build/interface-bodies-allowlist.txt>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-standard-containers-allowlist=${CMAKE_SOURCE_DIR}/docs/build/standard-containers-allowlist.txt>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-scope=lifetime=${CMAKE_BINARY_DIR}/checks/lifetime.txt>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-scope=interface-bodies=${CMAKE_BINARY_DIR}/checks/interface_bodies.txt>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-scope=blank-lines=${CMAKE_BINARY_DIR}/checks/blank_lines.txt>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-scope=safety=${CMAKE_BINARY_DIR}/checks/safety.txt>"
      "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-scope=standard-containers=${CMAKE_BINARY_DIR}/checks/standard_containers.txt>")
  else()
    message(FATAL_ERROR "tbc-plugin.so was not found at '${telar_tbc_plugin}'. Build it with `just tbc-plugin` or pass -DTELAR_TBC_PLUGIN=OFF.")
  endif()
endif()

# Give the functions tbc-verify certifies call-free LLVM's memory(argmem: readwrite) and nofree, which
# the frame theorems of lib/tbc/formal/TbcCore/Frame.lean justify (lib/tbc/docs/rust-parity.md, phase
# 7). The list is the certification of this tree, which `just certified-build` runs between two
# builds; tbc-plugin.so's pass attaches the attributes. A definition keeps them only while it lowers
# to the text the list certifies, and a unit that relies on another's certification links only
# against an object of the same image certified from the same list
# (lib/tbc/linter/frame_attributes.cpp), so a list older than the code costs attributes or a link,
# never a miscompilation; a listed definition its unit cannot vouch for, as under
# -finstrument-functions, is an error of that unit. Every unit depends on the list, so a new one
# rebuilds the tree. Until the tree is certified, the list is empty.
option(TELAR_EMIT_CERTIFIED_ATTRIBUTES "Attach the attributes the certification justifies to certified functions" OFF)
if(TELAR_EMIT_CERTIFIED_ATTRIBUTES)
  if(NOT TELAR_TBC_PLUGIN)
    message(FATAL_ERROR "TELAR_EMIT_CERTIFIED_ATTRIBUTES needs TELAR_TBC_PLUGIN: the plugin checks each certified definition as it compiles it.")
  endif()
  set(telar_frame_list "${CMAKE_BINARY_DIR}/certify/frame.txt")
  if(NOT EXISTS "${telar_frame_list}")
    file(WRITE "${telar_frame_list}" "")
  endif()
  target_compile_options(telar-build-flags INTERFACE
    "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:-fplugin-arg-tbc-frame=${telar_frame_list}>"
    "$<$<COMPILE_LANGUAGE:CXX,OBJCXX>:SHELL:-Xclang -fdepfile-entry=${telar_frame_list}>")
endif()

# Load telar-qt-plugin.so uniformly through telar::build_flags when built so all C++23 module
# targets share identical BMI flags (preventing CMake @synth BMI duplication) and recognize
# [[qt::...]] attributes natively.
# A tree configured before this default existed cached the entry empty; an empty
# entry takes the default, while a path someone passed is kept.
if(NOT TELAR_QT_PLUGIN)
  set(TELAR_QT_PLUGIN "${CMAKE_SOURCE_DIR}/tools/qt_moc/out/release/telar-qt-plugin.so"
    CACHE FILEPATH "Path to telar-qt-plugin.so" FORCE)
endif()
if(EXISTS "${TELAR_QT_PLUGIN}")
  target_compile_options(telar-build-flags INTERFACE
    "$<$<COMPILE_LANGUAGE:CXX>:-fplugin=${TELAR_QT_PLUGIN}>"
    "$<$<COMPILE_LANGUAGE:CXX>:-fplugin-arg-telar_qt-meta-dir=${CMAKE_BINARY_DIR}/qt_meta>"
    "$<$<COMPILE_LANGUAGE:CXX>:-fplugin-arg-telar_qt-source-root=${CMAKE_SOURCE_DIR}>")
endif()

# Linux links with the pinned toolchain's lld in every configuration. Like ld64, it resolves a
# symbol from an archive read earlier on the line, so the window's interfaces and the units that
# define their members link in any order, where GNU ld needs each archive after the ones that use
# it. It also links faster, and ThinLTO needs it.
if(NOT APPLE)
  set(CMAKE_LINKER_TYPE LLD)
endif()

# Optimized builds link with ThinLTO, so a function body can inline into
# callers in other translation units and modules. CMake's IPO compiles with
# -flto=thin and archives with the toolchain's llvm-ar, which indexes the
# bitcode. Managed dependencies stay native objects; their key ignores this.
option(TELAR_THIN_LTO "Link Release and RelWithDebInfo builds with ThinLTO" ON)
if(TELAR_THIN_LTO)
  set(CMAKE_INTERPROCEDURAL_OPTIMIZATION_RELEASE ON)
  set(CMAKE_INTERPROCEDURAL_OPTIMIZATION_RELWITHDEBINFO ON)
  # Relinking reuses the backend output of every module whose summary did not change.
  set(telar_lto_cache "${CMAKE_BINARY_DIR}/thinlto-cache")
  if(APPLE)
    # Clang passes ld64 its own libLTO, which reads the bitcode it writes.
    add_link_options("$<$<CONFIG:Release,RelWithDebInfo>:-Wl,-cache_path_lto,${telar_lto_cache}>")
  else()
    add_link_options("$<$<CONFIG:Release,RelWithDebInfo>:-Wl,--thinlto-cache-dir=${telar_lto_cache}>")
  endif()
endif()
