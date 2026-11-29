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

# A unit of a target the tree has not built has no module map to parse it with; it is named, not
# certified.
execute_process(
  COMMAND "${TBC_LINTER}" -p "${BUILD_DIRECTORY}" --checks=safety "--scope=safety=${none}" "--emit-core=${output}" ${jobs} ${sources}
  OUTPUT_QUIET
  ERROR_VARIABLE lowering_errors)

file(GLOB cores "${output}/*.core")
string(REGEX MATCHALL "Error while processing [^\n]*" unparsed "${lowering_errors}")
list(REMOVE_DUPLICATES unparsed)
list(LENGTH unparsed unparsed_count)
list(LENGTH sources source_count)
foreach(line IN LISTS unparsed)
  message(STATUS "  not parsed: ${line}")
endforeach()
execute_process(
  COMMAND "${TBC_VERIFY}" check ${cores}
  RESULT_VARIABLE verified
  OUTPUT_VARIABLE verdicts)

string(REGEX MATCHALL "(^|\n)accepted [^\n]*" accepted "${verdicts}")
string(REGEX MATCHALL "(^|\n)rejected [^\n]*" rejected "${verdicts}")
string(REGEX MATCHALL "(^|\n)unsupported [^\n]*" unsupported "${verdicts}")
list(LENGTH accepted accepted_count)
list(LENGTH rejected rejected_count)
list(LENGTH unsupported unsupported_count)
file(WRITE "${output}/verdicts.txt" "${verdicts}")
message(STATUS "tbc-verify: ${accepted_count} functions certified, ${rejected_count} rejected, ${unsupported_count} outside tbc-core, from ${source_count} units of which ${unparsed_count} were not parsed; every verdict is in ${output}/verdicts.txt")

if(NOT verified EQUAL 0)
  foreach(line IN LISTS rejected)
    string(STRIP "${line}" line)
    message(STATUS "  ${line}")
  endforeach()
  message(FATAL_ERROR "tbc-verify rejected ${rejected_count} functions")
endif()
