# Resolve the development SDK beside the selected compiler, including presets.
get_filename_component(tbc_compiler "${CMAKE_CXX_COMPILER}" REALPATH)
get_filename_component(tbc_bin "${tbc_compiler}" DIRECTORY)
get_filename_component(tbc_llvm "${tbc_bin}/.." ABSOLUTE)
find_package(LLVM CONFIG REQUIRED HINTS "${tbc_llvm}/lib/cmake/llvm")
find_package(Clang CONFIG REQUIRED HINTS "${LLVM_DIR}/../clang")

if(LLVM_VERSION_MAJOR LESS 18)
  message(FATAL_ERROR "tbc-lint requires LLVM/Clang 18 or newer")
endif()

find_program(tbc_clang NAMES clang HINTS "${LLVM_TOOLS_BINARY_DIR}" NO_DEFAULT_PATH REQUIRED)
find_program(tbc_clang_format NAMES clang-format HINTS "${LLVM_TOOLS_BINARY_DIR}" NO_DEFAULT_PATH REQUIRED)
execute_process(COMMAND "${tbc_clang}" -print-resource-dir
  OUTPUT_VARIABLE tbc_clang_resources OUTPUT_STRIP_TRAILING_WHITESPACE
  COMMAND_ERROR_IS_FATAL ANY)

# Use named modules for project declarations while compiling the Clang SDK with its own ABI.
set(CMAKE_CXX_SCAN_FOR_MODULES ON)
separate_arguments(tbc_llvm_definitions NATIVE_COMMAND "${LLVM_DEFINITIONS}")

add_library(tbc-linter-options INTERFACE)
target_link_libraries(tbc-linter-options INTERFACE tbc_options)
target_include_directories(tbc-linter-options SYSTEM INTERFACE ${LLVM_INCLUDE_DIRS} ${CLANG_INCLUDE_DIRS})
target_compile_options(tbc-linter-options INTERFACE ${tbc_llvm_definitions})
if(NOT LLVM_ENABLE_RTTI)
  if(MSVC)
    target_compile_options(tbc-linter-options INTERFACE /GR-)
  else()
    target_compile_options(tbc-linter-options INTERFACE -fno-rtti)
  endif()
endif()

add_library(tbc-attributes STATIC linter/attributes/attributes.cpp)
target_sources(tbc-attributes PUBLIC FILE_SET CXX_MODULES FILES linter/attributes/attributes.cppm)
set_target_properties(tbc-attributes PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_link_libraries(tbc-attributes PRIVATE tbc-linter-options)

add_library(tbc-core OBJECT
  linter/pipeline.cpp
  linter/lifetime_analysis.cpp
  linter/const_overloads.cpp
  linter/shared_access.cpp
  linter/soundness_checks.cpp
  linter/access_validity.cpp
  linter/exclusive_borrows.cpp
  linter/standard_containers.cpp
  linter/blank_lines.cpp
  linter/interface_bodies.cpp
  linter/core_lowering.cpp
  linter/core_lowering_places.cpp
  linter/core_lowering_expr.cpp
  linter/core_lowering_stmt.cpp
  linter/heap_lowering.cpp
  linter/safety_checks.cpp)
set_target_properties(tbc-core PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_sources(tbc-core PUBLIC FILE_SET CXX_MODULES FILES
  linter/linter.cppm
  linter/linter-access_validity.cppm
  linter/linter-blank_lines.cppm
  linter/linter-checked_definitions.cppm
  linter/linter-const_overloads.cppm
  linter/linter-core_lowering.cppm
  linter/linter-exclusive_borrows.cppm
  linter/linter-heap_lowering.cppm
  linter/linter-interface_bodies.cppm
  linter/linter-lifetime_analysis.cppm
  linter/linter-pipeline.cppm
  linter/linter-safety_checks.cppm
  linter/linter-shared_access.cppm
  linter/linter-soundness_checks.cppm
  linter/linter-standard_containers.cppm)
target_sources(tbc-core PRIVATE FILE_SET private_modules TYPE CXX_MODULES FILES
  linter/linter-core_lowering_internal.cppm
  linter/linter-view_type.cppm)
target_link_libraries(tbc-core PUBLIC tbc-linter-options tbc-attributes)

add_executable(tbc-lint linter/main.cpp)
target_compile_definitions(tbc-lint PRIVATE "TBC_CLANG_RESOURCE_DIR=\"${tbc_clang_resources}\"")
target_link_libraries(tbc-lint PRIVATE tbc-core clang-cpp)
# Official LLVM distributions may embed LLVM in clang-cpp instead of shipping
# the separate monolithic LLVM shared library used by distro development SDKs.
if(TARGET LLVM)
  target_link_libraries(tbc-lint PRIVATE LLVM)
endif()

# clang and clang-tidy load plugins into their own processes and resolve LLVM's and Clang's symbols
# there, so the plugins link neither. An instrumented plugin does not load into a host that is not.
if(NOT TBC_SANITIZERS)
  # The plugin is also an LLVM pass plugin (linter/frame_attributes.cpp), loaded again with
  # -fpass-plugin, so the pass reads what the frontend found in the same image.
  add_library(tbc-plugin MODULE linter/plugin.cpp linter/frame_attributes.cpp)
  target_sources(tbc-plugin PRIVATE FILE_SET CXX_MODULES FILES linter/linter-frame_attributes.cppm)
  set_target_properties(tbc-plugin PROPERTIES PREFIX "" SUFFIX ".so")
  target_link_libraries(tbc-plugin PRIVATE tbc-core)
  if(APPLE)
    target_link_options(tbc-plugin PRIVATE -undefined dynamic_lookup)
  endif()
  if(NOT LLVM_ENABLE_RTTI)
    target_compile_options(tbc-plugin PRIVATE -fno-rtti)
  endif()

  find_program(tbc_clang_tidy NAMES clang-tidy HINTS "${LLVM_TOOLS_BINARY_DIR}" NO_DEFAULT_PATH)
  add_library(tbc-tidy-scope MODULE linter/tidy_scope.cpp)
  set_target_properties(tbc-tidy-scope PROPERTIES PREFIX "" SUFFIX ".so")
  target_link_libraries(tbc-tidy-scope PRIVATE tbc-linter-options tbc-attributes)
  if(APPLE)
    target_link_options(tbc-tidy-scope PRIVATE -undefined dynamic_lookup)
  endif()
  if(NOT LLVM_ENABLE_RTTI)
    target_compile_options(tbc-tidy-scope PRIVATE -fno-rtti)
  endif()
endif()
