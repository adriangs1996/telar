# cmake -DBUILD_DIRECTORY=<build> [-DTBC_LINTER=<tbc-lint>] [-DJOBS=<n>] -P cmake/scripts/safety.cmake
#
# Runs tbc-lint's safety check (lib/tbc/docs/rust-parity.md, "The safe subset") on
# <build>/checks/safety.txt, which telar_checks() writes from the lifetime check's scope: every unit
# of a target that registers for lifetime, but the generated ones. It fails on any report: no unit of
# those targets leaves the safe subset, nor joins them outside it.
cmake_path(GET CMAKE_CURRENT_LIST_DIR PARENT_PATH cmake_directory)
cmake_path(GET cmake_directory PARENT_PATH project)
include("${project}/lib/tbc/cmake/tbcLifetimeCheck.cmake")
if(NOT BUILD_DIRECTORY)
  message(FATAL_ERROR "safety.cmake needs -DBUILD_DIRECTORY=")
endif()
if(NOT TBC_LINTER)
  tbc_find_linter("${project}" TBC_LINTER)
endif()

set(scope "${BUILD_DIRECTORY}/checks/safety.txt")
if(NOT EXISTS "${scope}")
  message(FATAL_ERROR "safety: ${scope} is missing; configure the tree first")
endif()
file(STRINGS "${scope}" sources)
list(LENGTH sources count)
if(count EQUAL 0)
  message(FATAL_ERROR "safety: ${scope} is empty; expected at least one unit to check")
endif()

set(jobs)
if(JOBS)
  set(jobs -j "${JOBS}")
endif()
# With lifetime, as the plugin runs it: the safe subset's nullable pointers, conflicting accesses and
# uninitialized reads are reported only beside the lifetime analysis.
execute_process(
  COMMAND "${TBC_LINTER}" -p "${BUILD_DIRECTORY}" --checks=lifetime,safety --warnings-as-errors ${jobs} ${sources}
  RESULT_VARIABLE result
  OUTPUT_VARIABLE output
  ERROR_VARIABLE output)
if(NOT result EQUAL 0)
  message("${output}")
  if(NOT output MATCHES "\\[tbc-")
    message(FATAL_ERROR "safety: tbc-lint failed without a report (exit ${result}); build the tree first, as a module it reads may be out of date")
  endif()
  message(FATAL_ERROR "safety: a unit of the tree is outside the safe subset")
endif()
message(STATUS "safety: ${count} units in the safe subset")
