cmake_minimum_required(VERSION 3.25)

if(MODE STREQUAL "lint" OR MODE STREQUAL "lifetime-check" OR MODE STREQUAL "blank-lines")
  if(MODE STREQUAL "lint")
    find_program(CLANG_TIDY NAMES clang-tidy HINTS "${COMPILER_DIR}")
    if(NOT CLANG_TIDY)
      message(FATAL_ERROR "clang-tidy was not found. Add your LLVM bin directory to PATH.")
    endif()
  else()
    include("${CMAKE_CURRENT_LIST_DIR}/tbcLifetimeCheck.cmake")
    tbc_find_linter("${SOURCE_DIR}" TBC_LINT)
    if(NOT EXISTS "${TBC_LINT}")
      message(FATAL_ERROR "tbc-lint was not found at '${TBC_LINT}'. Build lib/tbc (cmake --preset release) or set TBC_LINTER.")
    endif()
  endif()

  set(database "${BINARY_DIR}/compile_commands.json")
  if(NOT EXISTS "${database}")
    message(FATAL_ERROR "No compilation database at ${database}. Configure with a Ninja or Makefiles generator first.")
  endif()

  file(READ "${database}" commands)
  string(JSON count LENGTH "${commands}")
  if(count EQUAL 0)
    message(FATAL_ERROR "The compilation database is empty.")
  endif()

  math(EXPR last "${count} - 1")
  set(sources)
  foreach(index RANGE ${last})
    string(JSON source GET "${commands}" ${index} file)
    cmake_path(IS_PREFIX SOURCE_DIR "${source}" NORMALIZE in_project_directory)
    cmake_path(IS_PREFIX BINARY_DIR "${source}" NORMALIZE in_build_directory)
    if(in_project_directory AND NOT in_build_directory AND NOT source MATCHES "/(out[^/]*|build[^/]*|cmake-build[^/]*|vendor|third_party|generated)/")
      list(APPEND sources "${source}")
    endif()
  endforeach()
  list(REMOVE_DUPLICATES sources)
  if(NOT sources)
    message(FATAL_ERROR "No project translation units were found in the compilation database.")
  endif()

  if(MODE STREQUAL "lint")
    # One clang-tidy per source, as many at a time as cores and memory allow: the largest source takes
    # most of the time all of them add up to, and the others fit beside it. run-clang-tidy takes each
    # source as a regular expression over the database's paths.
    find_program(RUN_CLANG_TIDY NAMES run-clang-tidy HINTS "${COMPILER_DIR}")
    if(NOT RUN_CLANG_TIDY)
      message(FATAL_ERROR "run-clang-tidy was not found beside clang-tidy in ${COMPILER_DIR}.")
    endif()
    # A clang-tidy reaches about 4 GiB on this project's sources and one per core swaps a 16 GiB machine
    # to a halt, so the lint takes at most half the memory and leaves the rest to the desktop.
    # shortcut: the 4 GiB per process is measured, not derived; revisit it if sources grow or shrink a lot.
    cmake_host_system_information(RESULT cores QUERY NUMBER_OF_LOGICAL_CORES)
    cmake_host_system_information(RESULT memory_mib QUERY TOTAL_PHYSICAL_MEMORY)
    math(EXPR jobs "${memory_mib} / 2 / 4096")
    if(jobs LESS 1)
      set(jobs 1)
    elseif(jobs GREATER cores)
      set(jobs ${cores})
    endif()
    set(command "${RUN_CLANG_TIDY}" -clang-tidy-binary "${CLANG_TIDY}" -p "${BINARY_DIR}" -config-file "${SOURCE_DIR}/.clang-tidy" -quiet -j ${jobs})
    set(patterns)
    foreach(source IN LISTS sources)
      string(REGEX REPLACE "([][+.*()?^$\\|{}])" "\\\\\\1" pattern "${source}")
      list(APPEND patterns "^${pattern}$")
    endforeach()
    set(sources ${patterns})
  elseif(MODE STREQUAL "blank-lines")
    # HEADER_FILTER, a POSIX extended regular expression, adds the headers whose path it matches.
    set(command "${TBC_LINT}" --checks=blank-lines --warnings-as-errors "-p=${BINARY_DIR}")
    if(HEADER_FILTER)
      list(APPEND command "--header-filter=${HEADER_FILTER}")
    endif()
  else()
    set(command "${TBC_LINT}" --warnings-as-errors "-p=${BINARY_DIR}")
  endif()
  execute_process(
    COMMAND ${command} ${sources}
    WORKING_DIRECTORY "${SOURCE_DIR}"
    COMMAND_ERROR_IS_FATAL ANY)
elseif(MODE STREQUAL "format" OR MODE STREQUAL "format-check")
  find_program(CLANG_FORMAT NAMES clang-format HINTS "${COMPILER_DIR}")
  if(NOT CLANG_FORMAT)
    message(FATAL_ERROR "clang-format was not found. Add your LLVM bin directory to PATH.")
  endif()

  file(GLOB_RECURSE sources
    "${SOURCE_DIR}/*.cppm" "${SOURCE_DIR}/*.cpp" "${SOURCE_DIR}/*.cc" "${SOURCE_DIR}/*.cxx"
    "${SOURCE_DIR}/*.h" "${SOURCE_DIR}/*.hpp" "${SOURCE_DIR}/*.hh" "${SOURCE_DIR}/*.hxx"
    "${SOURCE_DIR}/*.ipp" "${SOURCE_DIR}/*.tpp")
  list(FILTER sources EXCLUDE REGEX "/(out[^/]*|build[^/]*|cmake-build[^/]*|\\.git|vendor|third_party|generated)/")
  foreach(source IN LISTS sources)
    cmake_path(IS_PREFIX BINARY_DIR "${source}" NORMALIZE in_build_directory)
    if(in_build_directory)
      list(REMOVE_ITEM sources "${source}")
    endif()
  endforeach()

  if(MODE STREQUAL "format-check")
    set(arguments --dry-run --Werror)
  else()
    set(arguments -i)
  endif()

  if(sources)
    execute_process(
      COMMAND "${CLANG_FORMAT}" --style=file ${arguments} ${sources}
      WORKING_DIRECTORY "${SOURCE_DIR}"
      COMMAND_ERROR_IS_FATAL ANY)
  endif()
else()
  message(FATAL_ERROR "Unknown tooling mode: ${MODE}")
endif()
