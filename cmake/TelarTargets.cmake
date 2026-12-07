include_guard(GLOBAL)

include("${CMAKE_CURRENT_LIST_DIR}/TelarBuild.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/TelarChecks.cmake")

# Every target that provides C++ modules compiles through cmake/scripts/bmi-launcher.sh, which
# keeps a BMI whose bytes did not change, so that Ninja's restat skips the units importing it. The
# launcher is set on each target once every folder has declared its own: CMAKE_CXX_COMPILER_LAUNCHER
# would also reach the managed dependencies, whose cache keys name it.
function(_telar_bmi_launcher directory)
  get_property(targets DIRECTORY "${directory}" PROPERTY BUILDSYSTEM_TARGETS)
  foreach(target IN LISTS targets)
    get_target_property(module_sets ${target} CXX_MODULE_SETS)
    if(module_sets)
      get_target_property(launcher ${target} CXX_COMPILER_LAUNCHER)
      if(NOT launcher)
        set(launcher)
      endif()
      set_property(TARGET ${target} PROPERTY CXX_COMPILER_LAUNCHER "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/scripts/bmi-launcher.sh" ${launcher})
    endif()
  endforeach()
  get_property(folders DIRECTORY "${directory}" PROPERTY SUBDIRECTORIES)
  foreach(folder IN LISTS folders)
    _telar_bmi_launcher("${folder}")
  endforeach()
endfunction()
if(CMAKE_GENERATOR MATCHES "Ninja" AND NOT WIN32)
  cmake_language(DEFER DIRECTORY "${CMAKE_SOURCE_DIR}" CALL _telar_bmi_launcher "${CMAKE_SOURCE_DIR}")
endif()

# How every telar library, domain and test is declared. A library or domain is a
# static archive whose module interfaces are every .cppm below its folder; a test
# builds beside the process it tests. Each helper registers its target for the
# quality checks of cmake/TelarChecks.cmake, which take their scope from here.

# telar_process(<name> [OPTIONS <option>...] [QML <folder>]): the folder that calls it is
# the process <name>. Its source and binary directories become TELAR_PROCESS_SOURCE_DIR and
# TELAR_PROCESS_BINARY_DIR for the helpers called here and in the folders below, which
# build tests and probes beside the process. It creates <name>-settings, the INTERFACE
# target every domain of the process links: before declaring its domains, the process gives
# it the include directories, definitions and libraries they compile and link with. OPTIONS
# are the compile options of every domain and of everything that links one. QML is the
# folder below the process that holds its QML, which its Qt tests scan for QML imports.
function(telar_process name)
  cmake_parse_arguments(PARSE_ARGV 1 process "" "QML" "OPTIONS")
  if(process_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_process(${name}): unexpected arguments ${process_UNPARSED_ARGUMENTS}")
  endif()
  set(TELAR_PROCESS "${name}" PARENT_SCOPE)
  set(TELAR_PROCESS_SOURCE_DIR "${CMAKE_CURRENT_SOURCE_DIR}" PARENT_SCOPE)
  set(TELAR_PROCESS_BINARY_DIR "${CMAKE_CURRENT_BINARY_DIR}" PARENT_SCOPE)
  set(TELAR_PROCESS_OPTIONS "${process_OPTIONS}" PARENT_SCOPE)
  set(qml_directory)
  if(process_QML)
    cmake_path(ABSOLUTE_PATH process_QML BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE
      OUTPUT_VARIABLE qml_directory)
  endif()
  set(TELAR_PROCESS_QML_DIR "${qml_directory}" PARENT_SCOPE)
  add_library(${name}-settings INTERFACE)
endfunction()

# telar_modules(<target> [EXCLUDE <folder>...] [MACOS_SOURCES <file>...]
#               [LINUX_SOURCES <file>...]): makes every module interface below the
# current folder part of the target's public module file set, so scanning, transitive
# ordering and installed consumers use CMake's native module graph. EXCLUDE names
# subfolders that build their modules into a target of their own. MACOS_SOURCES and
# LINUX_SOURCES are the files of one platform, interfaces among them: elsewhere their
# interfaces leave the module set, and on it their other files are added as sources.
function(telar_modules target)
  cmake_parse_arguments(PARSE_ARGV 1 modules "" "" "EXCLUDE;MACOS_SOURCES;LINUX_SOURCES")
  file(GLOB_RECURSE interfaces CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/*.cppm")
  list(FILTER interfaces EXCLUDE REGEX "/(tests|tools|vendor|out(-[^/]*)?|CMakeFiles)/")
  foreach(folder IN LISTS modules_EXCLUDE)
    foreach(source IN LISTS interfaces)
      string(FIND "${source}" "${CMAKE_CURRENT_SOURCE_DIR}/${folder}/" position)
      if(position EQUAL 0)
        list(REMOVE_ITEM interfaces "${source}")
      endif()
    endforeach()
  endforeach()
  set(sources)
  foreach(platform IN ITEMS MACOS LINUX)
    if((platform STREQUAL "MACOS" AND APPLE) OR (platform STREQUAL "LINUX" AND CMAKE_SYSTEM_NAME STREQUAL "Linux"))
      set(current ON)
    else()
      set(current OFF)
    endif()
    foreach(source IN LISTS modules_${platform}_SOURCES)
      cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE)
      if(NOT source MATCHES "\\.cppm$")
        if(current)
          list(APPEND sources "${source}")
        endif()
      elseif(NOT source IN_LIST interfaces)
        message(FATAL_ERROR "${target}: ${source} is not a module interface below ${CMAKE_CURRENT_SOURCE_DIR}")
      elseif(NOT current)
        list(REMOVE_ITEM interfaces "${source}")
      endif()
    endforeach()
  endforeach()
  if(NOT interfaces)
    message(FATAL_ERROR "No module interfaces for ${target}")
  endif()
  target_sources(${target} PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}" FILES ${interfaces})
  if(sources)
    target_sources(${target} PRIVATE ${sources})
  endif()
  target_compile_features(${target} PUBLIC cxx_std_23)
  target_link_libraries(${target} PUBLIC telar::build_flags)
  set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE ON)
endfunction()

# telar_process_settings(<out>): sets <out> to what a domain of the current process links
# to compile and link as one, <process>-settings and the libraries it names. CMake compiles
# the interfaces a target imports again with the target's flags when they differ (the GUI's
# -ffp-contract=off), but only those of the libraries the target links itself, not those an
# INTERFACE library brings. So a domain links the libraries of <process>-settings directly
# as well, and passes them on to its importers.
function(telar_process_settings out)
  get_target_property(libraries ${TELAR_PROCESS}-settings INTERFACE_LINK_LIBRARIES)
  set(settings ${TELAR_PROCESS}-settings)
  if(libraries)
    list(APPEND settings ${libraries})
  endif()
  set(${out} "${settings}" PARENT_SCOPE)
endfunction()

# telar_add_library(<name> [ALIAS <alias>] [SOURCES <file>...] [MACOS_SOURCES <file>...]
#                   [LINUX_SOURCES <file>...] [EXCLUDE <folder>...] [INCLUDES <directory>...]
#                   [DEPS <target>...] [CHECKS <check>...])
# A static library of the module interfaces below the current folder and SOURCES, its
# implementation units; MACOS_SOURCES and LINUX_SOURCES are those of one platform, as in
# telar_modules. ALIAS defaults to telar::<x> for a name telar-<x>. INCLUDES are public
# include directories and DEPS public dependencies. CHECKS defaults to every check.
function(telar_add_library name)
  cmake_parse_arguments(PARSE_ARGV 1 library "" "ALIAS" "SOURCES;MACOS_SOURCES;LINUX_SOURCES;EXCLUDE;INCLUDES;DEPS;CHECKS")
  if(library_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_add_library(${name}): unexpected arguments ${library_UNPARSED_ARGUMENTS}")
  endif()
  if(NOT library_ALIAS)
    if(NOT name MATCHES "^telar-(.+)$")
      message(FATAL_ERROR "telar_add_library(${name}): name an ALIAS for a target outside telar-*")
    endif()
    set(library_ALIAS "telar::${CMAKE_MATCH_1}")
  endif()
  if(NOT DEFINED library_CHECKS AND NOT "CHECKS" IN_LIST library_KEYWORDS_MISSING_VALUES)
    set(library_CHECKS ${TELAR_CHECKS})
  endif()

  add_library(${name} STATIC ${library_SOURCES})
  add_library(${library_ALIAS} ALIAS ${name})
  telar_modules(${name} EXCLUDE ${library_EXCLUDE}
    MACOS_SOURCES ${library_MACOS_SOURCES} LINUX_SOURCES ${library_LINUX_SOURCES})
  if(library_INCLUDES)
    target_include_directories(${name} PUBLIC ${library_INCLUDES})
  endif()
  if(library_DEPS)
    target_link_libraries(${name} PUBLIC ${library_DEPS})
  endif()
  telar_register_checks(${name} CHECKS ${library_CHECKS})
endfunction()

# telar_add_domain(<process> <domain> [SOURCES <file>...] [MACOS_SOURCES <file>...]
#                  [LINUX_SOURCES <file>...] [INCLUDES <directory>...]
#                  [EXCLUDE <folder>...] [DEPS <domain or target>...] [CHECKS <check>...])
# A domain of a process (docs/build/modules.json, process_layers) as the library
# <process>-<domain>, aliased telar::<process>::<domain>, from the folder whose
# CMakeLists.txt declares it, below the folder of telar_process(<process>). A domain may be
# a nested folder, features/terminal/links: its target and alias spell the folders with
# dashes and with ::, and EXCLUDE leaves out the folders below it that are domains of their
# own. It links <process>-settings. A plain name or folder in DEPS is a domain of the same
# process, and tools/check-cpp-modules.py checks those against the domain's imports.
function(telar_add_domain process domain)
  cmake_parse_arguments(PARSE_ARGV 2 domain "" "" "SOURCES;MACOS_SOURCES;LINUX_SOURCES;INCLUDES;DEPS;CHECKS;EXCLUDE")
  if(domain_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_add_domain(${process} ${domain}): unexpected arguments ${domain_UNPARSED_ARGUMENTS}")
  endif()
  if(NOT process STREQUAL TELAR_PROCESS)
    message(FATAL_ERROR "telar_add_domain(${process} ${domain}): declare it below the folder of telar_process(${process})")
  endif()
  telar_process_settings(dependencies)
  foreach(dependency IN LISTS domain_DEPS)
    if(dependency MATCHES "^[a-z0-9_]+(/[a-z0-9_]+)*$")
      string(REPLACE "/" "::" dependency "${dependency}")
      set(dependency "telar::${process}::${dependency}")
    endif()
    list(APPEND dependencies "${dependency}")
  endforeach()
  set(checks)
  if(DEFINED domain_CHECKS OR "CHECKS" IN_LIST domain_KEYWORDS_MISSING_VALUES)
    set(checks CHECKS ${domain_CHECKS})
  endif()
  # A nested domain (features/terminal/links) names its target with dashes and its alias with
  # the namespaces of its modules: gui-features-terminal-links, telar::gui::features::terminal::links.
  string(REPLACE "/" "-" target "${process}-${domain}")
  string(REPLACE "/" "::" alias "telar::${process}::${domain}")
  telar_add_library(${target} ALIAS ${alias}
    SOURCES ${domain_SOURCES}
    MACOS_SOURCES ${domain_MACOS_SOURCES}
    LINUX_SOURCES ${domain_LINUX_SOURCES}
    INCLUDES ${domain_INCLUDES}
    EXCLUDE ${domain_EXCLUDE}
    DEPS ${dependencies}
    ${checks})
  # The process's options are the domain's own, so they come before those of the targets
  # it links (telar::build_flags), in its sources and in those of its importers.
  target_compile_options(${target} PUBLIC ${TELAR_PROCESS_OPTIONS})
endfunction()

# telar_add_entry(<resource> <entry>): an entry of the resource the current folder declares as
# the domain resources/<resource>. Its declaration, <entry>/<entry>.cppm, is an interface of the
# domain like any other; <entry>/<entry>.cpp, when there is one, joins the domain's sources; and
# the entry joins the table the process's dispatch/entry_table writes, in the order of the calls.
function(telar_add_entry resource entry)
  string(REPLACE "/" "-" target "${TELAR_PROCESS}-resources-${resource}")
  if(NOT TARGET ${target})
    message(FATAL_ERROR "telar_add_entry(${resource} ${entry}): declare telar_add_domain(${TELAR_PROCESS} resources/${resource}) first")
  endif()
  if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${entry}/${entry}.cppm")
    message(FATAL_ERROR "telar_add_entry(${resource} ${entry}): ${entry}/${entry}.cppm declares the entry")
  endif()
  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${entry}/${entry}.cpp")
    target_sources(${target} PRIVATE "${entry}/${entry}.cpp")
  endif()
  set_property(GLOBAL APPEND PROPERTY TELAR_${TELAR_PROCESS}_ENTRIES "${resource}/${entry}")
endfunction()

# telar_add_entry_table(<domain>): the domain of the current folder as the module the configure
# writes from the process's telar_add_entry calls, telar.<process>.<domain with dots>. It imports
# each entry's declaration and lists it, with its resource, in `Entries`, and the target links every
# resource that declared one.
function(telar_add_entry_table domain)
  get_property(entries GLOBAL PROPERTY TELAR_${TELAR_PROCESS}_ENTRIES)
  string(REPLACE "/" "." module "telar.${TELAR_PROCESS}.${domain}")
  set(imports "")
  set(listed "")
  set(resources "")
  foreach(entry IN LISTS entries)
    string(REPLACE "/" ";" parts "${entry}")
    list(GET parts 0 resource)
    list(GET parts 1 name)
    string(REPLACE "_" ";" words "${name}")
    set(type "")
    foreach(word IN LISTS words)
      string(SUBSTRING "${word}" 0 1 first)
      string(SUBSTRING "${word}" 1 -1 rest)
      string(TOUPPER "${first}" first)
      string(APPEND type "${first}${rest}")
    endforeach()
    string(APPEND imports "import telar.${TELAR_PROCESS}.resources.${resource}.${name};\n")
    if(listed)
      string(APPEND listed ",\n")
    endif()
    string(APPEND listed "      Entry<\"${resource}\", resources::${resource}::${type}>")
    list(APPEND resources "telar::${TELAR_PROCESS}::resources::${resource}")
  endforeach()
  list(REMOVE_DUPLICATES resources)
  set(source "${CMAKE_CURRENT_BINARY_DIR}/entry_table.cppm")
  file(CONFIGURE OUTPUT "${source}" CONTENT "// Written by the configure from the telar_add_entry calls of src/${TELAR_PROCESS}/resources.
export module ${module};

import telar.${TELAR_PROCESS}.dispatch;
${imports}
export namespace telar::${TELAR_PROCESS}::dispatch {

  using Entries = EntryList<
${listed}>;

}

namespace telar::${TELAR_PROCESS}::dispatch {

  static_assert(Entries::covers_every_request, \"Each request of ClientTag needs exactly one entry\");

}
" @ONLY)
  string(REPLACE "/" "-" target "${TELAR_PROCESS}-${domain}")
  string(REPLACE "/" "::" alias "telar::${TELAR_PROCESS}::${domain}")
  telar_process_settings(dependencies)
  add_library(${target} STATIC)
  add_library(${alias} ALIAS ${target})
  target_sources(${target} PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${source}")
  target_compile_features(${target} PUBLIC cxx_std_23)
  target_link_libraries(${target} PUBLIC telar::build_flags ${dependencies} telar::${TELAR_PROCESS}::dispatch ${resources})
  target_compile_options(${target} PUBLIC ${TELAR_PROCESS_OPTIONS})
  set_target_properties(${target} PROPERTIES POSITION_INDEPENDENT_CODE ON)
endfunction()

# telar_add_test(<name> [QT | STATIC | SHARED] SOURCES <file>... [LIBRARIES <target>...]
#                [NO_TEST | PROBE] [TEST <test>] [ARGS <argument>...]
#                [LABELS <label>...] [TIMEOUT <seconds>] [ENVIRONMENT <variable=value>...])
# telar_add_test(<test> COMMAND <command>... LABELS <label>... [TIMEOUT ...] [ENVIRONMENT ...])
#
# With SOURCES, a test program <name> (qt_add_executable with QT), or with STATIC or
# SHARED a library for tests to link, whose .cppm sources are module interfaces. It
# builds into the process's build directory, where tools and tests find it beside the
# process, and a test runs there. LIBRARIES are linked privately into a program and
# publicly into a library.
# CTest runs the program as TEST (default <name>) with ARGS, unless NO_TEST, or PROBE,
# a program run by hand that only the <process>-probes target builds. Without SOURCES
# it registers the test <test> that runs COMMAND. A test carries LABELS
# <process>.<domain>, so `ctest -L runtime.terminal` runs the tests of a domain.
# The quality checks leave its sources out, as they do every test, probe and tool.
function(telar_add_test name)
  cmake_parse_arguments(PARSE_ARGV 1 test "QT;STATIC;SHARED;NO_TEST;PROBE" "TEST;TIMEOUT"
    "SOURCES;LIBRARIES;ARGS;COMMAND;LABELS;ENVIRONMENT")
  if(test_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_add_test(${name}): unexpected arguments ${test_UNPARSED_ARGUMENTS}")
  endif()

  set(register OFF)
  if(test_SOURCES)
    if(test_STATIC OR test_SHARED)
      set(interfaces ${test_SOURCES})
      list(FILTER interfaces INCLUDE REGEX "\\.cppm$")
      set(sources ${test_SOURCES})
      list(FILTER sources EXCLUDE REGEX "\\.cppm$")
      if(test_STATIC)
        add_library(${name} STATIC ${sources})
      else()
        add_library(${name} SHARED ${sources})
      endif()
      if(interfaces)
        target_sources(${name} PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}" FILES ${interfaces})
        set_target_properties(${name} PROPERTIES POSITION_INDEPENDENT_CODE ON)
      endif()
      if(test_LIBRARIES AND test_STATIC)
        target_link_libraries(${name} PUBLIC ${test_LIBRARIES})
      elseif(test_LIBRARIES)
        target_link_libraries(${name} PRIVATE ${test_LIBRARIES})
      endif()
    else()
      if(test_QT)
        qt_add_executable(${name} ${test_SOURCES})
        # Static Qt links the QML plugins a program imports. Programs that link gui-quickplugin
        # already inherit those plugins via gui-quick-qml's single qt_import_qml_plugins() scan,
        # avoiding re-running qmlimportscanner for every Qt test executable during configure.
        if("gui-quickplugin" IN_LIST test_LIBRARIES)
          set_target_properties(${name} PROPERTIES QT_QML_MODULE_NO_IMPORT_SCAN TRUE)
        else()
          set_target_properties(${name} PROPERTIES
            QT_QML_IMPORT_SCANNER_EXTRA_ROOT_PATHS "${TELAR_PROCESS_QML_DIR}"
            QT_QML_IMPORT_PATH "${TELAR_PROCESS_BINARY_DIR}")
        endif()
      else()
        add_executable(${name} ${test_SOURCES})
      endif()
      if(test_LIBRARIES)
        target_link_libraries(${name} PRIVATE ${test_LIBRARIES})
      endif()
      if(NOT test_NO_TEST AND NOT test_PROBE)
        set(register ON)
        if(NOT test_COMMAND)
          set(test_COMMAND ${name})
        endif()
      endif()
    endif()
    set_target_properties(${name} PROPERTIES
      RUNTIME_OUTPUT_DIRECTORY "${TELAR_PROCESS_BINARY_DIR}"
      LIBRARY_OUTPUT_DIRECTORY "${TELAR_PROCESS_BINARY_DIR}"
      ARCHIVE_OUTPUT_DIRECTORY "${TELAR_PROCESS_BINARY_DIR}")
    if(test_PROBE)
      set_target_properties(${name} PROPERTIES EXCLUDE_FROM_ALL ON)
      set_property(DIRECTORY "${TELAR_PROCESS_SOURCE_DIR}" APPEND PROPERTY TELAR_PROBES ${name})
    endif()
  elseif(test_COMMAND)
    set(register ON)
  else()
    message(FATAL_ERROR "telar_add_test(${name}): give SOURCES or COMMAND")
  endif()

  if(NOT register)
    return()
  endif()
  if(NOT test_LABELS)
    message(FATAL_ERROR "telar_add_test(${name}): a test needs LABELS <process>.<domain>")
  endif()
  if(NOT test_TEST)
    set(test_TEST ${name})
  endif()
  add_test(NAME ${test_TEST} COMMAND ${test_COMMAND} ${test_ARGS} WORKING_DIRECTORY "${TELAR_PROCESS_BINARY_DIR}")
  set_tests_properties(${test_TEST} PROPERTIES LABELS "${test_LABELS}")
  if(test_TIMEOUT)
    set_tests_properties(${test_TEST} PROPERTIES TIMEOUT ${test_TIMEOUT})
  endif()
  if(test_ENVIRONMENT)
    set_tests_properties(${test_TEST} PROPERTIES ENVIRONMENT "${test_ENVIRONMENT}")
  endif()
endfunction()

# telar_add_probes(<target>): the target that builds every PROBE of this process.
function(telar_add_probes target)
  get_property(probes DIRECTORY "${TELAR_PROCESS_SOURCE_DIR}" PROPERTY TELAR_PROBES)
  add_custom_target(${target} DEPENDS ${probes})
endfunction()

# telar_add_tests(<target> LABEL <label> [DIRECTORY <folder>] [RECURSE] [QT] [MAIN <target>]
#                 [RUN_SERIAL] [NO_TEST] [LINK <target>...] [SOURCES <file>...] [MACOS_SOURCES <file>...]
#                 [LINUX_SOURCES <file>...] [TIMEOUT <seconds>] [ENVIRONMENT <variable=value>...])
# The test program of the current folder: <folder>/*_test.cpp, <folder>/macos/*_test.{cpp,mm}
# on macOS and <folder>/linux/*_test.cpp on Linux, and SOURCES, with MACOS_SOURCES and
# LINUX_SOURCES on their platform. DIRECTORY defaults to tests, and is . for a program
# declared in its tests folder itself. With RECURSE, DIRECTORY is a tree and the program
# gathers the tests of every tests/ folder under it, as one program serves the folders of
# src/gui/ui/app. Module interfaces in <folder>/<x>/<x>.cppm (with RECURSE, in every
# tests/<x>/<x>.cppm) are its support, the library <target>-support, which tests of the
# folders above may link as well; a folder with support and no tests builds only that. Both
# link LINK and telar::testing; the program links MAIN, telar::testing-main by default, the
# main that runs the cases. QT builds it as a Qt program that finds the process's QML
# modules. Every case is a CTest test of its own, <label>.<suite>.<case>, carrying LABELS
# <label>, TIMEOUT and ENVIRONMENT, and with RUN_SERIAL runs alone, as a case that drives the
# window server must. NO_TEST builds the program without registering its cases, for a tree
# that lacks what they need. The quality checks leave out the program and its support.
function(telar_add_tests target)
  cmake_parse_arguments(PARSE_ARGV 1 tests "QT;RECURSE;RUN_SERIAL;NO_TEST" "LABEL;TIMEOUT;DIRECTORY;MAIN"
    "LINK;SOURCES;MACOS_SOURCES;LINUX_SOURCES;ENVIRONMENT")
  if(tests_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_add_tests(${target}): unexpected arguments ${tests_UNPARSED_ARGUMENTS}")
  endif()
  if(NOT tests_LABEL)
    message(FATAL_ERROR "telar_add_tests(${target}): name its LABEL")
  endif()
  if(NOT tests_DIRECTORY)
    set(tests_DIRECTORY tests)
  endif()
  if(NOT tests_MAIN)
    set(tests_MAIN telar::testing-main)
  endif()
  cmake_path(ABSOLUTE_PATH tests_DIRECTORY BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE OUTPUT_VARIABLE folder)
  string(REGEX REPLACE "/$" "" folder "${folder}")

  # The tests of one platform live in its own subfolder.
  if(APPLE)
    set(platform macos)
  elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    set(platform linux)
  endif()
  if(tests_RECURSE)
    file(GLOB_RECURSE found CONFIGURE_DEPENDS "${folder}/*_test.cpp" "${folder}/*_test.mm" "${folder}/*.cppm")
    set(sources "")
    set(interfaces "")
    foreach(file IN LISTS found)
      if(file MATCHES "/(out(-[^/]*)?|CMakeFiles)/")
        continue()
      elseif(file MATCHES "/tests/[^/]+_test\\.cpp$" OR file MATCHES "/tests/${platform}/[^/]+_test\\.(cpp|mm)$")
        list(APPEND sources "${file}")
      elseif(file MATCHES "/tests/[^/]+/[^/]+\\.cppm$")
        list(APPEND interfaces "${file}")
      endif()
    endforeach()
  else()
    file(GLOB sources CONFIGURE_DEPENDS "${folder}/*_test.cpp" "${folder}/${platform}/*_test.cpp")
    if(platform STREQUAL "macos")
      file(GLOB objective CONFIGURE_DEPENDS "${folder}/macos/*_test.mm")
      list(APPEND sources ${objective})
    endif()
    file(GLOB interfaces CONFIGURE_DEPENDS "${folder}/*/*.cppm")
  endif()
  list(APPEND sources ${tests_SOURCES})
  if(platform STREQUAL "macos")
    list(APPEND sources ${tests_MACOS_SOURCES})
  elseif(platform STREQUAL "linux")
    list(APPEND sources ${tests_LINUX_SOURCES})
  endif()
  if(DEFINED TELAR_PROCESS_BINARY_DIR)
    set(directory "${TELAR_PROCESS_BINARY_DIR}")
  else()
    set(directory "${CMAKE_CURRENT_BINARY_DIR}")
  endif()

  set(links ${tests_LINK} telar::testing)
  if(interfaces)
    add_library(${target}-support STATIC)
    target_sources(${target}-support PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${folder}" FILES ${interfaces})
    target_link_libraries(${target}-support PUBLIC ${links})
    set_target_properties(${target}-support PROPERTIES POSITION_INDEPENDENT_CODE ON ARCHIVE_OUTPUT_DIRECTORY "${directory}")
    list(PREPEND links ${target}-support)
  endif()
  # A folder may hold only the support of the tests above it.
  if(NOT sources)
    if(NOT interfaces)
      message(FATAL_ERROR "telar_add_tests(${target}): ${folder} has no tests and no support")
    endif()
    return()
  endif()

  if(tests_QT)
    qt_add_executable(${target} ${sources})
    # Static Qt links the QML plugins a program imports; programs linking gui-quickplugin
    # inherit them from gui-quick-qml's single configure-time scan.
    if("gui-quickplugin" IN_LIST tests_LINK)
      set_target_properties(${target} PROPERTIES QT_QML_MODULE_NO_IMPORT_SCAN TRUE)
    else()
      set_target_properties(${target} PROPERTIES
        QT_QML_IMPORT_SCANNER_EXTRA_ROOT_PATHS "${TELAR_PROCESS_QML_DIR}"
        QT_QML_IMPORT_PATH "${TELAR_PROCESS_BINARY_DIR}")
    endif()
  else()
    add_executable(${target} ${sources})
  endif()
  set(objective_sources ${sources})
  list(FILTER objective_sources INCLUDE REGEX "\\.mm$")
  if(objective_sources)
    set_source_files_properties(${objective_sources} TARGET_DIRECTORY ${target} PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
  endif()
  target_link_libraries(${target} PRIVATE ${links} ${tests_MAIN})
  set_target_properties(${target} PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${directory}")
  if(tests_NO_TEST)
    return()
  endif()

  set(properties LABELS "${tests_LABEL}")
  if(tests_TIMEOUT)
    list(APPEND properties TIMEOUT ${tests_TIMEOUT})
  endif()
  if(tests_ENVIRONMENT)
    list(JOIN tests_ENVIRONMENT "\\;" environment)
    list(APPEND properties ENVIRONMENT "${environment}")
  endif()
  if(tests_RUN_SERIAL)
    list(APPEND properties RUN_SERIAL TRUE)
  endif()
  include(GoogleTest)
  gtest_discover_tests(${target}
    TEST_PREFIX "${tests_LABEL}."
    WORKING_DIRECTORY "${directory}"
    DISCOVERY_MODE PRE_TEST
    PROPERTIES ${properties})
endfunction()

# telar_add_domain_tests(<domain> [LINK <target>...] [...]): telar_add_tests for the
# domain the current folder declares, as <process>-<domain>-tests labelled
# <process>.<domain>, linking the domain. The other arguments are telar_add_tests'.
function(telar_add_domain_tests domain)
  string(REPLACE "/" "-" target "${TELAR_PROCESS}-${domain}-tests")
  string(REPLACE "/" "." label "${TELAR_PROCESS}.${domain}")
  string(REPLACE "/" "::" alias "telar::${TELAR_PROCESS}::${domain}")
  # A repeated LINK adds to the first, so the caller's own LINK keeps the domain.
  telar_add_tests(${target} LABEL ${label} LINK ${alias} ${ARGN})
endfunction()

# telar_add_qml_sources(<target> [SOURCES <file>...] [QML_FILES <file>...]
#                       [FP_CONTRACT_OFF <file>...] [REGISTERS])
# Adds the files of the current folder to <target>, whose QML module an ancestor folder
# defines. SOURCES are its C++ sources and headers; FP_CONTRACT_OFF, some of them, compile
# with -ffp-contract=off. REGISTERS puts the folder on the target's include path, where
# the generated QML type registration finds each registered header by its bare name.
# QML_FILES are appended to the target's TELAR_QML_FILES, relative to the target's folder,
# for the ancestor to pass to qt_add_qml_module once every folder is added: the module
# keeps one resource and each file the resource path it has from the target's folder.
function(telar_add_qml_sources target)
  cmake_parse_arguments(PARSE_ARGV 1 qml "REGISTERS" "" "SOURCES;QML_FILES;FP_CONTRACT_OFF")
  if(qml_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_add_qml_sources(${target}): unexpected arguments ${qml_UNPARSED_ARGUMENTS}")
  endif()
  if(qml_SOURCES)
    target_sources(${target} PRIVATE ${qml_SOURCES})
  endif()
  # Source properties belong to a directory: the target's is where its sources compile.
  if(qml_FP_CONTRACT_OFF)
    set_source_files_properties(${qml_FP_CONTRACT_OFF} TARGET_DIRECTORY ${target}
      PROPERTIES COMPILE_OPTIONS "-ffp-contract=off")
  endif()
  if(qml_REGISTERS)
    target_include_directories(${target} PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  endif()
  get_target_property(directory ${target} SOURCE_DIR)
  foreach(file IN LISTS qml_QML_FILES)
    cmake_path(ABSOLUTE_PATH file BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE)
    cmake_path(RELATIVE_PATH file BASE_DIRECTORY "${directory}")
    set_property(TARGET ${target} APPEND PROPERTY TELAR_QML_FILES "${file}")
  endforeach()
endfunction()
