# cmake -DBUILD_DIRECTORY=<build> -DTBC_LINTER=<tbc-lint> -DTBC_VERIFY=<tbc-verify> [-DJOBS=<n>]
#       -P cmake/scripts/certify.cmake
#
# Lowers every source of the lifetime check's scope to tbc-core (lib/tbc/docs/rust-parity.md) and
# checks each function with tbc-verify, the checker lib/tbc/formal proves sound. A function the
# checker rejects fails the run: what tbc-core cannot express yet is reported as unsupported, with
# the first construct it lacks, and does not.
foreach(variable IN ITEMS BUILD_DIRECTORY TBC_LINTER TBC_VERIFY)
  if(NOT ${variable})
    message(FATAL_ERROR "certify.cmake needs -D${variable}=")
  endif()
endforeach()

set(scope "${BUILD_DIRECTORY}/checks/lifetime.txt")
if(NOT EXISTS "${scope}")
  message(FATAL_ERROR "${scope} does not exist; configure the tree first")
endif()

file(STRINGS "${scope}" sources)
set(output "${BUILD_DIRECTORY}/certify")
file(REMOVE_RECURSE "${output}")
file(MAKE_DIRECTORY "${output}")

# The empty safety scope runs no check: the run only lowers.
set(none "${output}/none.txt")
file(WRITE "${none}" "")
set(jobs)
if(JOBS)
  set(jobs -j "${JOBS}")
endif()

# Every unit is parsed with the module maps its build left, so the tree is built first; a unit that
# does not parse, a file tbc-verify cannot read, or a run that lowers nothing fails, as a rejection
# does: none of them may pass for a certified scope.
execute_process(
  COMMAND "${TBC_LINTER}" -p "${BUILD_DIRECTORY}" --checks=safety "--scope=safety=${none}" "--emit-core=${output}" ${jobs} ${sources}
  RESULT_VARIABLE lowered
  OUTPUT_QUIET
  ERROR_VARIABLE lowering_errors)

file(GLOB cores "${output}/*.core")
string(REGEX MATCHALL "Error while processing [^\n]*" unparsed "${lowering_errors}")
list(REMOVE_DUPLICATES unparsed)
list(LENGTH unparsed unparsed_count)
list(LENGTH sources source_count)
if(unparsed_count GREATER 0)
  foreach(line IN LISTS unparsed)
    message(STATUS "  ${line}")
  endforeach()
  message(FATAL_ERROR "tbc-lint could not parse ${unparsed_count} of ${source_count} units; build the tree first")
endif()

# Every unit leaves a core, even one with no function: a unit without one was not lowered, as when
# tbc-lint dies before it.
list(LENGTH cores core_count)
if(NOT core_count EQUAL source_count)
  message(FATAL_ERROR "tbc-lint lowered ${core_count} of ${source_count} units (exit ${lowered})")
endif()

execute_process(
  COMMAND "${TBC_VERIFY}" check ${cores}
  RESULT_VARIABLE verified
  OUTPUT_VARIABLE verdicts
  ERROR_VARIABLE verify_errors)
if(verify_errors)
  message(FATAL_ERROR "tbc-verify could not read the lowered units:\n${verify_errors}")
endif()

file(WRITE "${output}/verdicts.txt" "${verdicts}")

# A function an inline definition puts in several units is one function; one of internal linkage
# names its unit, so two of them are two.
string(REGEX MATCHALL "(^|\n)accepted [^ \n]+" accepted "${verdicts}")
string(REGEX MATCHALL "(^|\n)rejected [^\n]*" rejected "${verdicts}")
string(REGEX MATCHALL "(^|\n)unsupported [^ \n]+" unsupported "${verdicts}")
foreach(list IN ITEMS accepted rejected unsupported)
  list(TRANSFORM ${list} STRIP)
  list(REMOVE_DUPLICATES ${list})
endforeach()
list(LENGTH accepted accepted_count)
list(LENGTH rejected rejected_count)
list(LENGTH unsupported unsupported_count)
math(EXPR functions "${accepted_count} + ${rejected_count} + ${unsupported_count}")
if(functions EQUAL 0)
  message(FATAL_ERROR "tbc-verify found no function in ${source_count} units")
endif()

message(STATUS "tbc-verify: ${accepted_count} functions certified, ${rejected_count} rejected, ${unsupported_count} outside tbc-core, from ${source_count} units; every verdict is in ${output}/verdicts.txt")

if(NOT verified EQUAL 0 OR rejected_count GREATER 0)
  foreach(line IN LISTS rejected)
    message(STATUS "  ${line}")
  endforeach()
  message(FATAL_ERROR "tbc-verify rejected ${rejected_count} functions")
endif()
