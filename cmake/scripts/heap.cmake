# cmake -DBUILD_DIRECTORY=<build> [-DTBC_LINTER=<tbc-lint>] [-DTBC_VERIFY=<tbc-verify> | -DLAKE=<lake>]
#       -P cmake/scripts/heap.cmake
#
# tbc-lint is found as the other checks find it (.tbc.json); tbc-verify is built with LAKE when it is
# given one, which the tree's test tbc.heap does.
#
# Lowers lib/tbc/tests/fixtures/heap/ds_int.cpp, which instantiates the parts of telar::ds that
# lib/tbc/formal/TbcHeap proves, to tbc-heap with the flags the build compiles it with, and checks with
# tbc-verify that the lowering is equal to the terms the proofs are about
# (lib/tbc/formal/TbcHeap/Lowered/OptionInt.lean). A change to ds, to the standard library or to the
# flags that changes what the instantiations lower to fails the run, until the terms are printed again
# (tbc-verify print-lean) and the proofs hold of them (lib/tbc/docs/rust-parity.md, phase 5).
cmake_path(GET CMAKE_CURRENT_LIST_DIR PARENT_PATH cmake_directory)
cmake_path(GET cmake_directory PARENT_PATH project)
include("${project}/lib/tbc/cmake/tbcLifetimeCheck.cmake")
if(NOT BUILD_DIRECTORY)
  message(FATAL_ERROR "heap.cmake needs -DBUILD_DIRECTORY=")
endif()
if(NOT TBC_LINTER)
  tbc_find_linter("${project}" TBC_LINTER)
endif()
if(NOT TBC_VERIFY)
  if(NOT LAKE)
    message(FATAL_ERROR "heap.cmake needs -DTBC_VERIFY= or -DLAKE=")
  endif()
  execute_process(COMMAND "${LAKE}" build tbc-verify WORKING_DIRECTORY "${project}/lib/tbc/formal" OUTPUT_QUIET COMMAND_ERROR_IS_FATAL ANY)
  set(TBC_VERIFY "${project}/lib/tbc/formal/.lake/build/bin/tbc-verify")
endif()

set(source "${project}/lib/tbc/tests/fixtures/heap/ds_int.cpp")
set(output "${BUILD_DIRECTORY}/heap")
file(REMOVE_RECURSE "${output}")
file(MAKE_DIRECTORY "${output}")

# The empty safety scope runs no check: the run only lowers. The unit is parsed with the module map
# its build left, so the tree is built first.
set(none "${output}/none.txt")
file(WRITE "${none}" "")
execute_process(
  COMMAND "${TBC_LINTER}" -p "${BUILD_DIRECTORY}" --checks=safety "--scope=safety=${none}" "--emit-heap=${output}" "${source}"
  RESULT_VARIABLE lowered
  OUTPUT_QUIET
  ERROR_VARIABLE lowering_errors)
file(GLOB cores "${output}/*.core")
list(LENGTH cores core_count)
if(NOT lowered EQUAL 0 OR NOT core_count EQUAL 1)
  message(FATAL_ERROR "tbc-lint could not lower ${source} (exit ${lowered}); build the tree first:\n${lowering_errors}")
endif()

execute_process(
  COMMAND "${TBC_VERIFY}" match ${cores}
  RESULT_VARIABLE matched
  OUTPUT_VARIABLE verdict
  ERROR_VARIABLE mismatch)
if(NOT matched EQUAL 0)
  message(FATAL_ERROR "${mismatch}")
endif()
message(STATUS "${verdict}")
