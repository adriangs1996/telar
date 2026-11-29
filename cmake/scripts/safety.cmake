# cmake -DBUILD_DIRECTORY=<build> [-DTBC_LINTER=<tbc-lint>] [-DJOBS=<n>] -P cmake/scripts/safety.cmake
#
# Runs tbc-lint's safety check (lib/tbc/docs/rust-parity.md, "The safe subset") on the units
# docs/build/safety-scope.txt lists that the tree builds, and fails on any report: the units the
# migration has brought into the safe subset stay in it.
cmake_path(GET CMAKE_CURRENT_LIST_DIR PARENT_PATH cmake_directory)
cmake_path(GET cmake_directory PARENT_PATH project)
include("${project}/lib/tbc/cmake/tbcLifetimeCheck.cmake")
if(NOT BUILD_DIRECTORY)
  message(FATAL_ERROR "safety.cmake needs -DBUILD_DIRECTORY=")
endif()
if(NOT TBC_LINTER)
  tbc_find_linter("${project}" TBC_LINTER)
endif()

file(STRINGS "${project}/docs/build/safety-scope.txt" listed REGEX "^[^#]")
file(STRINGS "${BUILD_DIRECTORY}/checks/lifetime.txt" built)
set(sources)
foreach(unit IN LISTS listed)
  # A unit that moved or went away leaves the list with it, rather than out of the check unseen.
  if(NOT EXISTS "${project}/${unit}")
    message(FATAL_ERROR "safety: docs/build/safety-scope.txt lists ${unit}, which does not exist")
  endif()
  if("${project}/${unit}" IN_LIST built)
    list(APPEND sources "${project}/${unit}")
  endif()
endforeach()
list(LENGTH sources count)
if(count EQUAL 0)
  message(STATUS "safety: this tree builds none of the listed units")
  return()
endif()

set(jobs)
if(JOBS)
  set(jobs -j "${JOBS}")
endif()
execute_process(
  COMMAND "${TBC_LINTER}" -p "${BUILD_DIRECTORY}" --checks=safety --warnings-as-errors ${jobs} ${sources}
  RESULT_VARIABLE result
  OUTPUT_VARIABLE output
  ERROR_VARIABLE output)
if(NOT result EQUAL 0)
  message("${output}")
  if(NOT output MATCHES "\\[tbc-")
    message(FATAL_ERROR "safety: tbc-lint failed without a report (exit ${result}); build the tree first, as a module it reads may be out of date")
  endif()
  message(FATAL_ERROR "safety: a unit of docs/build/safety-scope.txt left the safe subset")
endif()
message(STATUS "safety: ${count} units in the safe subset")
