# cmake -DBUILD_DIRECTORY=<build> [-DTBC_LINTER=<tbc-lint>] [-DTBC_VERIFY=<tbc-verify> | -DLAKE=<lake>]
#       [-DJOBS=<n>] -P cmake/scripts/certify.cmake
#
# tbc-lint is found as the other checks find it (.tbc.json); tbc-verify is built with LAKE when it is
# given one, which the tree's test tbc.certify does.
#
# Lowers every source of the lifetime check's scope to tbc-core (lib/tbc/docs/rust-parity.md) and
# checks each function with tbc-verify, the checker lib/tbc/formal proves sound. Any function the
# checker rejects or that tbc-core cannot lower (unsupported) fails the run.
#
# It also writes frame.txt, the certified functions whose body makes no call, which a tree configured
# with TELAR_EMIT_CERTIFIED_ATTRIBUTES gives LLVM's memory(argmem: readwrite) and nofree
# (cmake/TelarBuild.cmake).
# The list survives the run and is rewritten only when it changes, since every unit of such a tree
# depends on it.
cmake_path(GET CMAKE_CURRENT_LIST_DIR PARENT_PATH cmake_directory)
cmake_path(GET cmake_directory PARENT_PATH project)
include("${project}/lib/tbc/cmake/tbcLifetimeCheck.cmake")
if(NOT BUILD_DIRECTORY)
  message(FATAL_ERROR "certify.cmake needs -DBUILD_DIRECTORY=")
endif()
if(NOT TBC_LINTER)
  tbc_find_linter("${project}" TBC_LINTER)
endif()
if(NOT TBC_VERIFY)
  if(NOT LAKE)
    message(FATAL_ERROR "certify.cmake needs -DTBC_VERIFY= or -DLAKE=")
  endif()
  execute_process(COMMAND "${LAKE}" build tbc-verify WORKING_DIRECTORY "${project}/lib/tbc/formal" OUTPUT_QUIET COMMAND_ERROR_IS_FATAL ANY)
  set(TBC_VERIFY "${project}/lib/tbc/formal/.lake/build/bin/tbc-verify")
endif()

set(scope "${BUILD_DIRECTORY}/checks/lifetime.txt")
if(NOT EXISTS "${scope}")
  message(FATAL_ERROR "${scope} does not exist; configure the tree first")
endif()

file(STRINGS "${scope}" sources)
set(output "${BUILD_DIRECTORY}/certify")
set(frame "${output}/frame.txt")
file(GLOB previous "${output}/*")
list(REMOVE_ITEM previous "${frame}")
if(previous)
  file(REMOVE_RECURSE ${previous})
endif()
file(MAKE_DIRECTORY "${output}")

# Record and print the exact unit scope so certification reports never conflate partial builds
# (e.g., TELAR_BUILD_GUI=OFF) with full-tree runs.
set(scope_lib 0)
set(scope_runtime 0)
set(scope_cli 0)
set(scope_gateway 0)
set(scope_gui 0)
set(scope_other 0)
set(scope_rel "")
foreach(src IN LISTS sources)
  cmake_path(RELATIVE_PATH src BASE_DIRECTORY "${project}" OUTPUT_VARIABLE rel)
  list(APPEND scope_rel "${rel}")
  if(rel MATCHES "^lib/")
    math(EXPR scope_lib "${scope_lib} + 1")
  elseif(rel MATCHES "^src/runtime/")
    math(EXPR scope_runtime "${scope_runtime} + 1")
  elseif(rel MATCHES "^src/cli/")
    math(EXPR scope_cli "${scope_cli} + 1")
  elseif(rel MATCHES "^src/gateway/")
    math(EXPR scope_gateway "${scope_gateway} + 1")
  elseif(rel MATCHES "^src/gui/")
    math(EXPR scope_gui "${scope_gui} + 1")
  else()
    math(EXPR scope_other "${scope_other} + 1")
  endif()
endforeach()
list(LENGTH sources scope_total)
set(scope_summary "total=${scope_total} lib=${scope_lib} runtime=${scope_runtime} cli=${scope_cli} gateway=${scope_gateway} gui=${scope_gui} other=${scope_other}")
message(STATUS "tbc-verify scope: ${scope_summary} (${BUILD_DIRECTORY})")
list(SORT scope_rel)
string(JOIN "\n" scope_rel_text ${scope_rel})
file(WRITE "${output}/scope.txt" "${scope_summary}\n${scope_rel_text}\n")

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
# tbc-lint dies before it. Fail closed on any non-zero lowerer exit status too.
list(LENGTH cores core_count)
if(NOT lowered EQUAL 0 OR NOT core_count EQUAL source_count)
  message(FATAL_ERROR "tbc-lint lowered ${core_count} of ${source_count} units (exit ${lowered}):\n${lowering_errors}")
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

# Every identifier names one function (Text.lean); a repeated one would be an ODR violation, and is
# counted once.
string(REGEX MATCHALL "(^|\n)accepted [^ \n]+" accepted "${verdicts}")
string(REGEX MATCHALL "(^|\n)approximate [^ \n]+" approximate "${verdicts}")
string(REGEX MATCHALL "(^|\n)rejected [^\n]*" rejected "${verdicts}")
string(REGEX MATCHALL "(^|\n)unsupported [^ \n]+" unsupported "${verdicts}")
foreach(list IN ITEMS accepted approximate rejected unsupported)
  list(TRANSFORM ${list} STRIP)
  list(REMOVE_DUPLICATES ${list})
endforeach()
list(LENGTH accepted accepted_count)
list(LENGTH approximate approximate_count)
list(LENGTH rejected rejected_count)
list(LENGTH unsupported unsupported_count)
math(EXPR functions "${accepted_count} + ${approximate_count} + ${rejected_count} + ${unsupported_count}")
if(functions EQUAL 0)
  message(FATAL_ERROR "tbc-verify found no function in ${source_count} units")
endif()

message(STATUS "tbc-verify: ${accepted_count} precise, ${approximate_count} approximate (synthetic calls or lossy lowering), ${rejected_count} rejected, ${unsupported_count} outside tbc-core, from ${source_count} units (${scope_summary}); every verdict is in ${output}/verdicts.txt")

# Summarize the most frequent approximation reasons from verdicts.txt when python3 is available.
find_program(TBC_PYTHON3 NAMES python3)
if(TBC_PYTHON3)
  execute_process(
    COMMAND "${TBC_PYTHON3}" -c "
import collections, sys
counts = collections.Counter()
seen = set()
for line in open(sys.argv[1], encoding='utf-8'):
    if not line.startswith('approximate '):
        continue
    parts = line.split(None, 2)
    if len(parts) < 3 or parts[1] in seen:
        continue
    seen.add(parts[1])
    if ': ' in parts[2]:
        for reason in parts[2].split(': ', 1)[1].strip().split(', '):
            if reason:
                counts[reason] += 1
ordered = counts.most_common()
with open(sys.argv[2], 'w', encoding='utf-8') as out:
    for reason, count in ordered:
        out.write(f'{count}\\t{reason}\\n')
top = ', '.join(f'{reason}={count}' for reason, count in ordered[:8])
if top:
    print(top)
" "${output}/verdicts.txt" "${output}/approx-reasons.txt"
    OUTPUT_VARIABLE approx_top
    OUTPUT_STRIP_TRAILING_WHITESPACE)
  if(approx_top)
    message(STATUS "tbc-verify top approximate reasons: ${approx_top} (full list in ${output}/approx-reasons.txt)")
  endif()
endif()

if(NOT DEFINED MIN_PRECISE)
  set(MIN_PRECISE 500)
endif()
if(accepted_count LESS MIN_PRECISE)
  message(FATAL_ERROR "tbc-verify failed: ${accepted_count} precise functions is below required minimum ${MIN_PRECISE}")
endif()

# Publish sorted precise symbol entries (`ID DISPLAY_NAME`) so overload identity is preserved,
# additions and removals are inspectable per commit, and no overload can hide another's loss.
string(REGEX MATCHALL "(^|\n)accepted [^ \n]+ [^\n]+" accepted_lines "${verdicts}")
set(precise_entries "")
set(precise_ids "")
set(precise_names "")
foreach(line IN LISTS accepted_lines)
  string(STRIP "${line}" line)
  string(REGEX REPLACE "^accepted " "" entry "${line}")
  string(REGEX REPLACE "^([^ ]+) .*$" "\\1" symbol_id "${entry}")
  string(REGEX REPLACE "^[^ ]+ " "" display_name "${entry}")
  list(APPEND precise_entries "${entry}")
  list(APPEND precise_ids "${symbol_id}")
  list(APPEND precise_names "${display_name}")
endforeach()
list(REMOVE_DUPLICATES precise_entries)
list(SORT precise_entries)
string(JOIN "\n" precise_text ${precise_entries})
if(precise_text)
  file(WRITE "${output}/precise.txt" "${precise_text}\n")
else()
  file(WRITE "${output}/precise.txt" "")
endif()

if(NOT DEFINED REQUIRED_PRECISE_FILE)
  set(REQUIRED_PRECISE_FILE "${CMAKE_CURRENT_LIST_DIR}/certify-required-precise.txt")
endif()
if(NOT EXISTS "${REQUIRED_PRECISE_FILE}")
  message(FATAL_ERROR "tbc-verify failed: required precise manifest is missing: ${REQUIRED_PRECISE_FILE}")
endif()
file(STRINGS "${REQUIRED_PRECISE_FILE}" required_precise)
set(missing_precise "")
foreach(entry IN LISTS required_precise)
  string(STRIP "${entry}" entry)
  if(entry STREQUAL "" OR entry MATCHES "^#")
    continue()
  endif()
  string(REPLACE "|" ";" alternatives "${entry}")
  set(matched_any FALSE)
  foreach(alt IN LISTS alternatives)
    string(STRIP "${alt}" alt)
    if(alt MATCHES " ")
      list(FIND precise_entries "${alt}" found_index)
    else()
      list(FIND precise_ids "${alt}" found_index)
    endif()
    if(NOT found_index EQUAL -1)
      set(matched_any TRUE)
      break()
    endif()
  endforeach()
  if(NOT matched_any)
    list(APPEND missing_precise "${entry}")
  endif()
endforeach()
if(missing_precise)
  string(JOIN "\n  " missing_list ${missing_precise})
  message(FATAL_ERROR "tbc-verify failed: required precise functions are no longer accepted:\n  ${missing_list}")
endif()

if(NOT verified EQUAL 0 OR rejected_count GREATER 0 OR unsupported_count GREATER 0)
  foreach(line IN LISTS rejected)
    message(STATUS "  ${line}")
  endforeach()
  foreach(line IN LISTS unsupported)
    message(STATUS "  ${line}")
  endforeach()
  message(FATAL_ERROR "tbc-verify failed: ${rejected_count} rejected, ${unsupported_count} unsupported")
endif()

# Run every policy check before publishing frame.txt so a failed audit never leaves a new optimizer input.
execute_process(
  COMMAND "${TBC_VERIFY}" calls --deny-std-containers ${cores}
  RESULT_VARIABLE audited
  OUTPUT_VARIABLE calls_summary
  ERROR_VARIABLE calls_errors)
if(NOT audited EQUAL 0 OR calls_errors)
  message(FATAL_ERROR "tbc-verify calls audit failed:\n${calls_errors}")
endif()
string(STRIP "${calls_summary}" calls_summary)
message(STATUS "tbc-verify: ${calls_summary}")

# A function's entry is its tbc-core text, which the plugin compares with the lowering of the
# definition it compiles: a list older than the code attaches nothing to what changed.
execute_process(
  COMMAND "${TBC_VERIFY}" frame ${cores}
  RESULT_VARIABLE framed
  OUTPUT_VARIABLE frame_text
  ERROR_VARIABLE frame_errors)
if(NOT framed EQUAL 0 OR frame_errors)
  message(FATAL_ERROR "tbc-verify could not list the call-free functions:\n${frame_errors}")
endif()
file(WRITE "${output}/frame.next" "${frame_text}")
file(COPY_FILE "${output}/frame.next" "${frame}" ONLY_IF_DIFFERENT)
file(REMOVE "${output}/frame.next")
string(REGEX MATCHALL "(^|\n)[(]func " framed_functions "${frame_text}")
list(LENGTH framed_functions framed_count)
message(STATUS "tbc-verify: ${framed_count} certified functions make no call; they are in ${frame}")
