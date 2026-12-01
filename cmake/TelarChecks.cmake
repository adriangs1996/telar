include_guard(GLOBAL)

# The quality checks of a configured tree. Each runs cmake/scripts/check.cmake on the
# sources of the targets that registered for it (telar_register_checks, which the
# helpers of TelarTargets.cmake call):
#
#   lint              clang-tidy, with the .clang-tidy nearest each source; a source with
#                     none in the project has no lint profile and is not linted
#   analyze           clang-tidy's static analyzer, which lint leaves out, over lint's sources, in
#                     its shallow mode unless the script is given DEEP
#   lifetime          tbc-lint's lifetime analysis
#   blank_lines       tbc-lint's blank lines of docs/code-style.md
#   interface_bodies  tbc-lint's rule that module interfaces keep no function bodies
#   standard_containers  tbc-lint's rule that telar code uses telar::ds, not the standard
#                     containers it replaces
#
# Tests, their support, the harness of lib/testing, probes and tools register for none of
# them. format and format-check run cmake/scripts/format.cmake over every C++ file Git
# tracks.

# The quality checks a target can register for.
set(TELAR_CHECKS lint lifetime blank_lines interface_bodies standard_containers)

set(TELAR_CHECK_JOBS "" CACHE STRING "Parallel processes of a quality check; empty uses each check's default")
set(TBC_LINTER "" CACHE FILEPATH "Path to tbc-lint; otherwise use the project .tbc.json or PATH")

# telar_register_checks(<target>... CHECKS <check>...): adds the sources of the targets
# to the scope of each check. The helpers of TelarTargets.cmake call it; a target they do
# not declare calls it itself.
function(telar_register_checks)
  cmake_parse_arguments(PARSE_ARGV 0 register "" "" "CHECKS")
  foreach(check IN LISTS register_CHECKS)
    if(NOT check IN_LIST TELAR_CHECKS)
      message(FATAL_ERROR "Unknown check '${check}'; the checks are ${TELAR_CHECKS}")
    endif()
  endforeach()
  foreach(target IN LISTS register_UNPARSED_ARGUMENTS)
    set_property(TARGET ${target} APPEND PROPERTY TELAR_CHECKS ${register_CHECKS})
    set_property(GLOBAL APPEND PROPERTY TELAR_CHECK_TARGETS ${target})
  endforeach()
endfunction()

# telar_register_generated_checks(SOURCES <source>... CHECKS <check>...): adds sources the
# build generates to the scope of each check. The scope leaves out every source of the build
# tree, so a generator whose output must be checked, as telar-moc's dispatch is by lifetime,
# names its output here.
function(telar_register_generated_checks)
  cmake_parse_arguments(PARSE_ARGV 0 generated "" "" "SOURCES;CHECKS")
  if(generated_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_register_generated_checks(): unexpected arguments ${generated_UNPARSED_ARGUMENTS}")
  endif()
  foreach(check IN LISTS generated_CHECKS)
    if(NOT check IN_LIST TELAR_CHECKS)
      message(FATAL_ERROR "Unknown check '${check}'; the checks are ${TELAR_CHECKS}")
    endif()
    set_property(GLOBAL APPEND PROPERTY TELAR_GENERATED_CHECK_SOURCES_${check} ${generated_SOURCES})
  endforeach()
endfunction()

# telar_checks(): the check targets of the top-level project, lint, lifetime, blank-lines
# and interface-bodies for each check some target registered for, analyze with lint, and
# format and format-check. Their scope is written to <build>/checks/<check>.txt once the project is
# configured, so the call can come before the targets.
function(telar_checks)
  if(ARGN)
    message(FATAL_ERROR "telar_checks(): unexpected arguments ${ARGN}")
  endif()
  set(script "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/scripts/format.cmake")
  add_custom_target(format
    COMMAND "${CMAKE_COMMAND}" -P "${script}"
    USES_TERMINAL
    VERBATIM)
  add_custom_target(format-check
    COMMAND "${CMAKE_COMMAND}" -DMODE=format-check -P "${script}"
    USES_TERMINAL
    VERBATIM)
  cmake_language(DEFER DIRECTORY "${CMAKE_SOURCE_DIR}" CALL _telar_checks_define)
endfunction()

# Writes the scope of each check and defines its target.
function(_telar_checks_define)
  get_property(targets GLOBAL PROPERTY TELAR_CHECK_TARGETS)
  list(REMOVE_DUPLICATES targets)
  foreach(check IN LISTS TELAR_CHECKS)
    set(scope_${check})
  endforeach()
  foreach(target IN LISTS targets)
    _telar_check_sources(${target} sources)
    get_target_property(checks ${target} TELAR_CHECKS)
    if(NOT checks)
      continue()
    endif()
    list(REMOVE_DUPLICATES checks)
    foreach(check IN LISTS checks)
      if(check STREQUAL "interface_bodies")
        set(pattern "\\.cppm$")
      else()
        set(pattern "\\.(cpp|cppm|mm)$")
      endif()
      set(selected ${sources})
      list(FILTER selected INCLUDE REGEX "${pattern}")
      list(APPEND scope_${check} ${selected})
    endforeach()
  endforeach()
  # The safety check's scope is the lifetime check's before the generated units join it: every unit
  # of a target that registers for lifetime, so a new one is checked as soon as the tree builds it,
  # with no list to add it to (lib/tbc/docs/rust-parity.md, phase 8). The targets that do not register,
  # the wrappers of lib/clipboard, lib/ghostty and src/gui/qt and lib/ebnf's interfaces, stay outside
  # it. Each scope is written even when it is empty, as tbc-plugin fails a unit whose scope it cannot
  # read.
  set(scope_safety ${scope_lifetime})
  list(REMOVE_DUPLICATES scope_safety)
  list(SORT scope_safety)
  list(JOIN scope_safety "\n" content)
  file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/checks/safety.txt" CONTENT "${content}\n" @ONLY)

  foreach(check IN LISTS TELAR_CHECKS)
    get_property(generated GLOBAL PROPERTY TELAR_GENERATED_CHECK_SOURCES_${check})
    list(APPEND scope_${check} ${generated})
  endforeach()

  # clang-tidy analyses a source with the .clang-tidy nearest it, its project's profile. A
  # folder without one has no lint profile, so lint leaves its sources out; the profiles it
  # uses go to <build>/checks/lint-profiles.txt for the check to verify.
  list(REMOVE_DUPLICATES scope_lint)
  set(linted)
  set(profiles)
  foreach(source IN LISTS scope_lint)
    _telar_lint_profile("${source}" profile)
    if(profile)
      list(APPEND linted "${source}")
      list(APPEND profiles "${profile}")
    endif()
  endforeach()
  set(scope_lint ${linted})
  if(profiles)
    list(REMOVE_DUPLICATES profiles)
    list(SORT profiles)
    list(JOIN profiles "\n" content)
    file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/checks/lint-profiles.txt" CONTENT "${content}\n" @ONLY)
  endif()

  # Where Lean is installed, the tests certify the lifetime check's scope with the checker
  # lib/tbc/formal proves sound, and fail when it rejects a function (lib/tbc/docs/rust-parity.md,
  # phase 4).
  find_program(TELAR_LAKE lake HINTS "$ENV{HOME}/.elan/bin")
  if(TELAR_LAKE AND scope_lifetime AND BUILD_TESTING)
    add_test(NAME tbc.certify
      COMMAND "${CMAKE_COMMAND}" "-DBUILD_DIRECTORY=${CMAKE_BINARY_DIR}" "-DTBC_LINTER=${TBC_LINTER}"
        "-DLAKE=${TELAR_LAKE}" "-DJOBS=${TELAR_CHECK_JOBS}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/scripts/certify.cmake")
    set_tests_properties(tbc.certify PROPERTIES LABELS tbc TIMEOUT 3600 RUN_SERIAL TRUE)
  endif()

  # The instantiations of telar::ds that lib/tbc/formal/TbcHeap proves lower, with this tree's flags,
  # to the terms the proofs, which the test builds, are about (lib/tbc/docs/rust-parity.md, phase 5).
  # It builds the fixture's target before it lowers, as ctest builds nothing.
  if(TELAR_LAKE AND TARGET telar-base-heap-fixture AND BUILD_TESTING)
    add_test(NAME tbc.heap
      COMMAND "${CMAKE_COMMAND}" "-DBUILD_DIRECTORY=${CMAKE_BINARY_DIR}" "-DTBC_LINTER=${TBC_LINTER}"
        "-DLAKE=${TELAR_LAKE}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/scripts/heap.cmake")
    set_tests_properties(tbc.heap PROPERTIES LABELS tbc TIMEOUT 1800)
  endif()

  # Every unit of checks/safety.txt stays in the safe subset, with the checks the plugin runs
  # (lib/tbc/docs/rust-parity.md, phase 8). Only macOS's units have been migrated, so the test, as
  # the plugin's safety check, runs there only.
  if(scope_lifetime AND BUILD_TESTING AND APPLE)
    add_test(NAME tbc.safety
      COMMAND "${CMAKE_COMMAND}" "-DBUILD_DIRECTORY=${CMAKE_BINARY_DIR}" "-DTBC_LINTER=${TBC_LINTER}"
        "-DJOBS=${TELAR_CHECK_JOBS}" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/scripts/safety.cmake")
    set_tests_properties(tbc.safety PROPERTIES LABELS tbc TIMEOUT 3600 RUN_SERIAL TRUE)
  endif()

  set(script "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/scripts/check.cmake")
  foreach(check IN LISTS TELAR_CHECKS)
    list(REMOVE_DUPLICATES scope_${check})
    list(SORT scope_${check})
    list(JOIN scope_${check} "\n" content)
    file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/checks/${check}.txt" CONTENT "${content}\n" @ONLY)
    if(NOT scope_${check})
      continue()
    endif()
    set(names ${check})
    # The static analyzer runs over lint's sources as a check of its own.
    if(check STREQUAL "lint")
      list(APPEND names analyze)
    endif()
    foreach(name IN LISTS names)
      string(REPLACE "_" "-" target "${name}")
      add_custom_target(${target}
        COMMAND "${CMAKE_COMMAND}" "-DCHECK=${name}" "-DBUILD_DIRECTORY=${CMAKE_BINARY_DIR}"
          "-DJOBS=${TELAR_CHECK_JOBS}" "-DTBC_LINTER=${TBC_LINTER}" -P "${script}"
        USES_TERMINAL
        VERBATIM)
    endforeach()
  endforeach()
endfunction()

# Sets <out> to the .clang-tidy nearest the source within the project, or to nothing.
function(_telar_lint_profile source out)
  cmake_path(GET source PARENT_PATH directory)
  while(TRUE)
    if(EXISTS "${directory}/.clang-tidy")
      set(${out} "${directory}/.clang-tidy" PARENT_SCOPE)
      return()
    endif()
    if(directory STREQUAL CMAKE_SOURCE_DIR)
      break()
    endif()
    cmake_path(GET directory PARENT_PATH parent)
    cmake_path(IS_PREFIX CMAKE_SOURCE_DIR "${parent}" NORMALIZE inside)
    if(NOT inside OR parent STREQUAL directory)
      break()
    endif()
    set(directory "${parent}")
  endwhile()
  set(${out} "" PARENT_SCOPE)
endfunction()

# Sets <out> to the absolute paths of the target's sources and module interfaces that
# are in the repository rather than generated into the build tree.
function(_telar_check_sources target out)
  get_target_property(directory ${target} SOURCE_DIR)
  get_target_property(sources ${target} SOURCES)
  if(NOT sources)
    set(sources)
  endif()
  get_target_property(sets ${target} CXX_MODULE_SETS)
  foreach(set IN LISTS sets)
    if(set STREQUAL "CXX_MODULES")
      get_target_property(interfaces ${target} CXX_MODULE_SET)
    else()
      get_target_property(interfaces ${target} CXX_MODULE_SET_${set})
    endif()
    list(APPEND sources ${interfaces})
  endforeach()
  set(paths)
  foreach(source IN LISTS sources)
    if(source MATCHES "\\$<")
      continue()
    endif()
    cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${directory}" NORMALIZE)
    cmake_path(IS_PREFIX CMAKE_BINARY_DIR "${source}" NORMALIZE generated)
    if(NOT generated)
      list(APPEND paths "${source}")
    endif()
  endforeach()
  set(${out} "${paths}" PARENT_SCOPE)
endfunction()
