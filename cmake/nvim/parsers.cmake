# The tree-sitter parsers telar brings its editor for the languages Neovim ships none of, and
# the queries that highlight with them. Each grammar is pinned in grammars.cmake and built once
# into .dependencies-cache/nvim-parsers via telar_managed_build.
#
# telar_nvim_parsers(DIRECTORY dir) copies them into dir/parser and dir/queries, and installs
# both under share/telar/editor, where the runtime finds them beside its programs.

include_guard(GLOBAL)

cmake_path(GET CMAKE_CURRENT_LIST_DIR PARENT_PATH telar_nvim_cmake_dir)
include("${telar_nvim_cmake_dir}/dependencies.cmake")

function(telar_nvim_parsers)
  cmake_parse_arguments(PARSE_ARGV 0 arg "" "DIRECTORY" "")

  telar_managed_build(NAME "Neovim tree-sitter parsers" RECIPE "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/managed"
    ROOT "${TELAR_DEPENDENCIES_DIR}/nvim-parsers" TARGET telar-nvim-parsers JOBS "${TELAR_DEPENDENCIES_JOBS}"
    FILES CMakeLists.txt grammars.cmake RESULT TELAR_NVIM_PARSERS_PREFIX)

  set(stamp "${CMAKE_CURRENT_BINARY_DIR}/nvim-parsers.stamp")
  add_custom_command(
    OUTPUT "${stamp}"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${arg_DIRECTORY}"
    COMMAND "${CMAKE_COMMAND}" -E copy_directory "${TELAR_NVIM_PARSERS_PREFIX}/share/telar/editor" "${arg_DIRECTORY}"
    COMMAND "${CMAKE_COMMAND}" -E touch "${stamp}"
    COMMENT "Copying cached Neovim tree-sitter parsers and queries"
    VERBATIM)
  add_custom_target(nvim-parsers DEPENDS "${stamp}")

  install(DIRECTORY "${TELAR_NVIM_PARSERS_PREFIX}/share/telar/editor/parser" DESTINATION share/telar/editor)
  install(DIRECTORY "${TELAR_NVIM_PARSERS_PREFIX}/share/telar/editor/queries" DESTINATION share/telar/editor)
  install(DIRECTORY "${TELAR_NVIM_PARSERS_PREFIX}/share/telar/licenses/editor" DESTINATION share/telar/licenses)
endfunction()
