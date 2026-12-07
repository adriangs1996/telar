include_guard(GLOBAL)

# CMake helpers for compiling Qt C++23 module units with telar-qt-plugin.so
# and generating Qt 6.12 meta-objects, QML type registrations, and .qmltypes
# with telar-moc (zero Qt moc / zero AUTOMOC).

# TELAR_QT_PLUGIN is the cache entry cmake/TelarBuild.cmake loads into every C++ target.
set(TELAR_QT_MOC "${CMAKE_SOURCE_DIR}/tools/qt_moc/out/release/telar-moc"
  CACHE FILEPATH "Path to telar-moc")

if(NOT EXISTS "${TELAR_QT_PLUGIN}" OR NOT EXISTS "${TELAR_QT_MOC}")
  message(FATAL_ERROR
    "telar-qt-plugin.so (${TELAR_QT_PLUGIN}) or telar-moc (${TELAR_QT_MOC}) is missing. "
    "Build tools/qt_moc with just qt-moc, or configure through tools/cpp configure.")
endif()

# The Qt modules whose types the QML types of the window derive from or name, as
# qt_add_qml_module passes them to qmltyperegistrar for gui-quick.
set(TELAR_QT_FOREIGN_METATYPES core gui concurrent quick qml network opengl quickcontrols2 svg)

# Generates Qt 6.12 meta-object implementation units (*_moc.cpp) for every module interface
# in SOURCES that declares [[qt::object]] or [[qt::ns]], and optionally generates the QML
# type registration unit and .qmltypes file for a QML module.
#
# MODULES_TARGET must be the target that compiles SOURCES as CXX_MODULES: telar-qt-plugin writes
# each interface's metadata into <build>/qt_meta as it compiles it, and telar-moc --merge-batch
# joins those files, once per primary module, after MODULES_TARGET is built.
function(telar_add_qt_moc target)
  cmake_parse_arguments(PARSE_ARGV 1 qt_moc ""
    "MODULES_TARGET;QML_URI;QML_MAJOR;QML_MINOR;QML_OUTPUT_DIR;QML_TYPEINFO"
    "SOURCES")
  if(qt_moc_UNPARSED_ARGUMENTS)
    message(FATAL_ERROR "telar_add_qt_moc(${target}): unexpected arguments ${qt_moc_UNPARSED_ARGUMENTS}")
  endif()
  if(NOT qt_moc_MODULES_TARGET)
    message(FATAL_ERROR "telar_add_qt_moc(${target}): MODULES_TARGET is required")
  endif()

  set(gen_dir "${CMAKE_CURRENT_BINARY_DIR}/qt_moc/${target}")
  set(plugin_meta_dir "${CMAKE_BINARY_DIR}/qt_meta")
  file(MAKE_DIRECTORY "${gen_dir}" "${plugin_meta_dir}")
  file(REAL_PATH "${CMAKE_SOURCE_DIR}" telar_source_real)

  set(moc_sources)
  set(meta_jsons)
  set(qml_metas)
  set(all_qt_sources)
  set(module_groups)

  foreach(source IN LISTS qt_moc_SOURCES)
    cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE OUTPUT_VARIABLE abs_source)
    file(STRINGS "${abs_source}" qt_markers REGEX "\\[\\[[^]]*qt::(object|ns)")
    if(NOT qt_markers)
      continue()
    endif()

    file(STRINGS "${abs_source}" mod_decl REGEX "^export[ \t]+module[ \t]+[A-Za-z0-9_.:]+")
    if(NOT mod_decl)
      message(FATAL_ERROR "telar_add_qt_moc(${target}): cannot find 'export module' declaration in ${abs_source}")
    endif()
    list(GET mod_decl 0 mod_line)
    string(REGEX MATCH "module[ \t]+([A-Za-z0-9_.]+)" _ "${mod_line}")
    set(primary_mod "${CMAKE_MATCH_1}")
    string(REGEX REPLACE "[^A-Za-z0-9_]" "_" group_key "${primary_mod}")

    file(REAL_PATH "${abs_source}" abs_source_real)
    file(RELATIVE_PATH rel_from_root "${telar_source_real}" "${abs_source_real}")
    string(REGEX REPLACE "[^A-Za-z0-9_]" "_" plugin_stem "${rel_from_root}")

    if(NOT group_key IN_LIST module_groups)
      list(APPEND module_groups "${group_key}")
      set(group_primary_${group_key} "${primary_mod}")
      set(group_parts_${group_key})
      set(group_sources_${group_key})
    endif()
    list(APPEND group_parts_${group_key} "${plugin_meta_dir}/${plugin_stem}.moc.part")
    list(APPEND group_sources_${group_key} "${abs_source}")
    list(APPEND all_qt_sources "${abs_source}")

    if(qt_moc_QML_URI)
      list(APPEND meta_jsons "${plugin_meta_dir}/${plugin_stem}.metatypes.json")
      list(APPEND qml_metas "${plugin_meta_dir}/${plugin_stem}.qmlmeta")
    endif()
  endforeach()

  set(batch_outputs)
  set(manifest_lines)
  foreach(group_key IN LISTS module_groups)
    set(moc_cpp "${gen_dir}/${group_key}_moc.cpp")
    list(APPEND batch_outputs "${moc_cpp}")
    list(APPEND manifest_lines "moc_out ${moc_cpp}")
    foreach(part IN LISTS group_parts_${group_key})
      list(APPEND manifest_lines "part ${part}")
    endforeach()

    set_source_files_properties("${moc_cpp}" PROPERTIES GENERATED TRUE CXX_SCAN_FOR_MODULES ON SKIP_AUTOMOC ON)
    list(APPEND moc_sources "${moc_cpp}")
  endforeach()

  set(batch_extra_args)
  set(merged_json)
  set(reg_cpp)
  if(qt_moc_QML_URI AND meta_jsons)
    if(NOT DEFINED qt_moc_QML_MAJOR)
      set(qt_moc_QML_MAJOR 1)
    endif()
    if(NOT DEFINED qt_moc_QML_MINOR)
      set(qt_moc_QML_MINOR 0)
    endif()
    if(NOT qt_moc_QML_TYPEINFO)
      set(qt_moc_QML_TYPEINFO "${target}.qmltypes")
    endif()

    set(merged_json "${gen_dir}/${target}_metatypes.json")
    set(reg_cpp "${gen_dir}/${target}_qmltyperegistrations.cpp")
    list(APPEND batch_outputs "${merged_json}" "${reg_cpp}")
    list(APPEND batch_extra_args
      "--uri=${qt_moc_QML_URI}"
      "--major=${qt_moc_QML_MAJOR}"
      "--minor=${qt_moc_QML_MINOR}"
      "--merge-json=${merged_json}"
      "--reg-out=${reg_cpp}")
    foreach(qml IN LISTS qml_metas)
      list(APPEND manifest_lines "qml ${qml}")
    endforeach()
    foreach(json IN LISTS meta_jsons)
      list(APPEND manifest_lines "json ${json}")
    endforeach()
  endif()

  if(batch_outputs)
    # telar-qt-plugin writes the parts while it compiles each interface, so a new plugin must
    # compile them again for its output to reach the dispatch.
    set_source_files_properties(${all_qt_sources} PROPERTIES OBJECT_DEPENDS "${TELAR_QT_PLUGIN}")
    set(manifest_file "${gen_dir}/${target}_moc_manifest.txt")
    list(JOIN manifest_lines "\n" manifest_content)
    file(CONFIGURE OUTPUT "${manifest_file}" CONTENT "${manifest_content}\n" @ONLY)

    add_custom_command(
      OUTPUT ${batch_outputs}
      COMMAND "${TELAR_QT_MOC}"
        "--merge-batch=${manifest_file}"
        --qt-module=telar.gui.qt
        ${batch_extra_args}
      DEPENDS ${all_qt_sources} "${manifest_file}" ${qt_moc_MODULES_TARGET} "${TELAR_QT_MOC}"
      COMMENT "telar-moc merge metadata for ${target}"
      VERBATIM)
  endif()

  if(moc_sources)
    target_sources(${target} PRIVATE ${moc_sources})
    # The dispatch copies each argument before it calls a member, so the borrow checker can hold
    # it to the rules of every other caller.
    telar_register_generated_checks(SOURCES ${moc_sources} CHECKS lifetime)
    # The interfaces' vtables name the meta-object and the member functions that ${target}
    # defines, and ${target} imports the interfaces: two archives that need each other. A
    # cycle of static libraries makes CMake repeat them on the link line, which GNU ld needs
    # and ld64 does without. $<LINK_ONLY:...> keeps the link cycle without blocking
    # importers' compilation on ${target}'s generated moc / qmltypes outputs.
    target_link_libraries(${qt_moc_MODULES_TARGET} INTERFACE $<LINK_ONLY:${target}>)
  endif()

  if(qt_moc_QML_URI AND meta_jsons)
    set(qmltypes_file "${qt_moc_QML_OUTPUT_DIR}/${qt_moc_QML_TYPEINFO}")
    set(unused_reg_cpp "${gen_dir}/${target}_unused_qmlreg.cpp")

    set_source_files_properties("${reg_cpp}" PROPERTIES GENERATED TRUE CXX_SCAN_FOR_MODULES ON SKIP_AUTOMOC ON)
    target_sources(${target} PRIVATE "${reg_cpp}")

    set(foreign_jsons)
    foreach(module IN LISTS TELAR_QT_FOREIGN_METATYPES)
      set(json "${QT6_INSTALL_PREFIX}/metatypes/qt6${module}_metatypes.json")
      if(NOT EXISTS "${json}")
        message(FATAL_ERROR "telar_add_qt_moc(${target}): Qt has no metatypes for ${module} at ${json}")
      endif()
      list(APPEND foreign_jsons "${json}")
    endforeach()
    list(JOIN foreign_jsons "," foreign_arg)

    add_custom_command(
      OUTPUT "${qmltypes_file}"
      COMMAND "${CMAKE_COMMAND}" -E make_directory "${qt_moc_QML_OUTPUT_DIR}"
      COMMAND "$<TARGET_FILE:Qt6::qmltyperegistrar>"
        "--generate-qmltypes=${qmltypes_file}"
        "--import-name=${qt_moc_QML_URI}"
        "--major-version=${qt_moc_QML_MAJOR}"
        "--minor-version=${qt_moc_QML_MINOR}"
        "--foreign-types=${foreign_arg}"
        -o "${unused_reg_cpp}"
        "${merged_json}"
      DEPENDS "${merged_json}" ${foreign_jsons} Qt6::qmltyperegistrar
      COMMENT "Generating ${qt_moc_QML_TYPEINFO} for ${target}"
      VERBATIM)

    add_custom_target(${target}_telar_qmltypes DEPENDS "${qmltypes_file}")
    add_dependencies(${target} ${target}_telar_qmltypes)
    if(TARGET all_qmltyperegistrations)
      add_dependencies(all_qmltyperegistrations ${target}_telar_qmltypes)
    endif()
  endif()
endfunction()

function(_telar_collect_module_deps target out_var visited_var)
  if(NOT TARGET ${target})
    return()
  endif()
  get_target_property(aliased ${target} ALIASED_TARGET)
  if(aliased)
    set(target "${aliased}")
  endif()
  list(FIND ${visited_var} "${target}" seen_idx)
  if(NOT seen_idx EQUAL -1)
    return()
  endif()
  list(APPEND ${visited_var} "${target}")
  get_target_property(ttype ${target} TYPE)
  if(ttype STREQUAL "STATIC_LIBRARY" OR ttype STREQUAL "OBJECT_LIBRARY" OR ttype STREQUAL "SHARED_LIBRARY")
    get_target_property(mod_sets ${target} CXX_MODULE_SETS)
    if(mod_sets)
      list(APPEND ${out_var} "${target}")
    endif()
  endif()
  foreach(prop IN ITEMS LINK_LIBRARIES INTERFACE_LINK_LIBRARIES)
    get_target_property(libs ${target} ${prop})
    if(libs)
      foreach(lib IN LISTS libs)
        string(REGEX REPLACE "^\\$<LINK_ONLY:([^>]+)>$" "\\1" lib "${lib}")
        if(TARGET ${lib})
          _telar_collect_module_deps("${lib}" ${out_var} ${visited_var})
        endif()
      endforeach()
    endif()
  endforeach()
  set(${out_var} "${${out_var}}" PARENT_SCOPE)
  set(${visited_var} "${${visited_var}}" PARENT_SCOPE)
endfunction()

# Generates #include-able <stem>.moc fragments via telar-moc --fragment for QtTest
# translation units that declare [[qt::object]] classes directly inside *_test.cpp.
function(telar_add_qt_test_moc target)
  if(ARGC GREATER 1)
    message(FATAL_ERROR "telar_add_qt_test_moc(${target}): unexpected extra arguments")
  endif()

  set_target_properties(${target} PROPERTIES AUTOMOC OFF AUTOUIC OFF)

  get_target_property(qt_test_SOURCES ${target} SOURCES)

  set(qt_test_MODULE_DEPS)
  set(visited)
  _telar_collect_module_deps(${target} qt_test_MODULE_DEPS visited)
  list(REMOVE_DUPLICATES qt_test_MODULE_DEPS)

  set(cxx_mod_args)
  foreach(dep IN LISTS qt_test_MODULE_DEPS)
    if(TARGET ${dep})
      get_target_property(dep_bin ${dep} BINARY_DIR)
      list(APPEND cxx_mod_args "--cxx-modules-json=${dep_bin}/CMakeFiles/${dep}.dir/CXXModules.json")
    endif()
  endforeach()

  set(gen_dir "${CMAKE_CURRENT_BINARY_DIR}/qt_moc/${target}")
  set(added_any FALSE)

  foreach(source IN LISTS qt_test_SOURCES)
    if(source MATCHES "\\$<" OR NOT source MATCHES "\\.cpp$")
      continue()
    endif()
    cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" NORMALIZE OUTPUT_VARIABLE abs_source)
    if(NOT EXISTS "${abs_source}")
      continue()
    endif()
    file(STRINGS "${abs_source}" qt_markers REGEX "\\[\\[[^]]*qt::(object|ns)")
    if(NOT qt_markers)
      continue()
    endif()

    if(NOT added_any)
      file(MAKE_DIRECTORY "${gen_dir}")
      target_include_directories(${target} PRIVATE "${gen_dir}")
      set(added_any TRUE)
    endif()

    get_filename_component(stem "${abs_source}" NAME_WE)
    set(moc_fragment "${gen_dir}/${stem}.moc")

    # The depfile names the headers and BMIs the parse read, so a fragment is generated again
    # when an interface it imports changes, not when a library's implementation does; the
    # target's dependencies order it after the BMIs it reads.
    add_custom_command(
      OUTPUT "${moc_fragment}"
      COMMAND "${TELAR_QT_MOC}"
        -p "${CMAKE_BINARY_DIR}"
        --fragment
        "--build-root=${CMAKE_BINARY_DIR}"
        ${cxx_mod_args}
        "--moc-out=${moc_fragment}"
        "--depfile=${moc_fragment}.d"
        "${abs_source}"
      DEPENDS "${abs_source}" "${TELAR_QT_MOC}"
      DEPFILE "${moc_fragment}.d"
      COMMENT "telar-moc --fragment ${stem}.cpp"
      VERBATIM)

    set_source_files_properties("${moc_fragment}" PROPERTIES GENERATED TRUE HEADER_FILE_ONLY TRUE)
    target_sources(${target} PRIVATE "${moc_fragment}")
    set_property(SOURCE "${abs_source}" TARGET_DIRECTORY ${target} APPEND PROPERTY OBJECT_DEPENDS "${moc_fragment}")
  endforeach()
endfunction()
