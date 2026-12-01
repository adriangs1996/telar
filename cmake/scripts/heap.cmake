# cmake -DBUILD_DIRECTORY=<build> [-DTBC_LINTER=<tbc-lint>] [-DTBC_VERIFY=<tbc-verify> | -DLAKE=<lake>]
#       -P cmake/scripts/heap.cmake
#
# tbc-lint is found as the other checks find it (.tbc.json); with LAKE, every library of the proofs, with
# its Audit, whose sweep fails on a `sorry`, and tbc-verify are built first, which the tree's test tbc.heap
# and CI do, so that a run that passes is one whose proofs compile.
#
# Builds the fixtures' target and telar-base, so that the lowering parses the modules of the current
# source, then lowers lib/tbc/tests/fixtures/heap/ds_int.cpp and map_int.cpp, which instantiate the
# parts of telar::ds that lib/tbc/formal/TbcHeap proves, and lib/base/memory/allocators/allocators.cpp,
# which defines the SystemAllocator methods they call, to tbc-heap with the flags the build compiles
# them with, and checks with tbc-verify that the program each fixture makes with the allocator's unit is
# equal to the terms the proofs are about (lib/tbc/formal/TbcHeap/Lowered/DsInt.lean and MapInt.lean).
# A change to ds, to the allocator, to the standard
# library or to the flags that changes what the instantiations lower to fails the run, until the terms
# are printed again (tbc-verify print-lean) and the proofs hold of them (lib/tbc/docs/rust-parity.md,
# phase 5).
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
  execute_process(COMMAND "${LAKE}" build WORKING_DIRECTORY "${project}/lib/tbc/formal" OUTPUT_QUIET COMMAND_ERROR_IS_FATAL ANY)
  set(TBC_VERIFY "${project}/lib/tbc/formal/.lake/build/bin/tbc-verify")
endif()

set(source "${project}/lib/tbc/tests/fixtures/heap/ds_int.cpp")
set(map_source "${project}/lib/tbc/tests/fixtures/heap/map_int.cpp")
set(allocators "${project}/lib/base/memory/allocators/allocators.cpp")
set(output "${BUILD_DIRECTORY}/heap")
file(REMOVE_RECURSE "${output}")
file(MAKE_DIRECTORY "${output}")

# The units are parsed with the module interfaces their build leaves, so the fixture and telar-base,
# whose allocators.cpp imports modules the fixture does not, are built first.
execute_process(
  COMMAND "${CMAKE_COMMAND}" --build "${BUILD_DIRECTORY}" --target telar-base-heap-fixture telar-base
  RESULT_VARIABLE built
  OUTPUT_VARIABLE build_output
  ERROR_VARIABLE build_output)
if(NOT built EQUAL 0)
  message(FATAL_ERROR "the fixture's target or telar-base did not build:\n${build_output}")
endif()

# The empty safety scope runs no check: the run only lowers.
set(none "${output}/none.txt")
file(WRITE "${none}" "")
execute_process(
  COMMAND "${TBC_LINTER}" -p "${BUILD_DIRECTORY}" --checks=safety "--scope=safety=${none}" "--emit-heap=${output}" "${source}" "${map_source}" "${allocators}"
  RESULT_VARIABLE lowered
  OUTPUT_QUIET
  ERROR_VARIABLE lowering_errors)
file(GLOB fixture_core "${output}/*ds_int.cpp.core")
file(GLOB map_core "${output}/*map_int.cpp.core")
file(GLOB allocators_core "${output}/*allocators.cpp.core")
if(NOT lowered EQUAL 0 OR NOT fixture_core OR NOT map_core OR NOT allocators_core)
  message(FATAL_ERROR "tbc-lint could not lower ${source}, ${map_source} and ${allocators} (exit ${lowered}):\n${lowering_errors}")
endif()

# Each fixture's unit first: the program is its items, with what the allocator's unit defines of what
# they call.
foreach(program IN ITEMS "DsInt;${fixture_core}" "MapInt;${map_core}")
  list(GET program 0 name)
  list(GET program 1 core)
  execute_process(
    COMMAND "${TBC_VERIFY}" match --program "${name}" "${core}" "${allocators_core}"
    RESULT_VARIABLE matched
    OUTPUT_VARIABLE verdict
    ERROR_VARIABLE mismatch)
  if(NOT matched EQUAL 0)
    message(FATAL_ERROR "${mismatch}")
  endif()
  message(STATUS "${verdict}")
endforeach()
