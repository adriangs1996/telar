# Builds the tree-sitter parsers of grammars.cmake and copies their queries and licenses into one
# installation, which cmake/nvim/parsers.cmake copies beside each build's programs.
cmake_minimum_required(VERSION 3.24)
project(telar_nvim_parsers LANGUAGES C)

include("grammars.cmake")
include("${TELAR_MANAGED_TOOLCHAIN}")
set(TELAR_DOWNLOAD_DIR "${CMAKE_CURRENT_BINARY_DIR}/downloads" CACHE PATH "Verified source archive cache")
set(CMAKE_INSTALL_PREFIX "${CMAKE_CURRENT_BINARY_DIR}/install" CACHE PATH "Private installation" FORCE)
set(CMAKE_BUILD_TYPE Release)

file(MAKE_DIRECTORY "${TELAR_DOWNLOAD_DIR}")

function(telar_extract_archive name url sha256 out_var)
  get_filename_component(filename "${url}" NAME)
  set(archive "${TELAR_DOWNLOAD_DIR}/${name}-${filename}")
  set(extract_dir "${CMAKE_CURRENT_BINARY_DIR}/src/${name}")

  file(DOWNLOAD "${url}" "${archive}"
    EXPECTED_HASH "SHA256=${sha256}"
    TLS_VERIFY ON)
  if(NOT EXISTS "${extract_dir}/.extracted")
    file(REMOVE_RECURSE "${extract_dir}")
    file(MAKE_DIRECTORY "${extract_dir}")
    file(ARCHIVE_EXTRACT INPUT "${archive}" DESTINATION "${extract_dir}")
    file(TOUCH "${extract_dir}/.extracted")
  endif()
  file(GLOB subdirs LIST_DIRECTORIES true "${extract_dir}/*")
  list(FILTER subdirs EXCLUDE REGEX "/\\.extracted$")
  list(GET subdirs 0 root)
  set(${out_var} "${root}" PARENT_SCOPE)
endfunction()

foreach(entry IN LISTS TELAR_NVIM_GRAMMAR_SOURCES)
  string(REPLACE "|" ";" entry "${entry}")
  list(GET entry 0 source)
  list(GET entry 1 url)
  list(GET entry 2 sha256)
  telar_extract_archive("${source}" "${url}" "${sha256}" grammar_${source}_dir)
  install(FILES "${grammar_${source}_dir}/LICENSE" DESTINATION "share/telar/licenses/editor/tree-sitter-${source}")
endforeach()

telar_extract_archive("nvim-treesitter" "${TELAR_NVIM_TREESITTER_URL}" "${TELAR_NVIM_TREESITTER_SHA256}" treesitter_dir)
install(FILES "${treesitter_dir}/LICENSE" DESTINATION share/telar/licenses/editor/nvim-treesitter)

foreach(language IN LISTS TELAR_NVIM_QUERY_LANGUAGES)
  foreach(kind IN LISTS TELAR_NVIM_QUERY_KINDS)
    set(query "${treesitter_dir}/runtime/queries/${language}/${kind}.scm")
    if(EXISTS "${query}")
      install(FILES "${query}" DESTINATION "share/telar/editor/queries/${language}")
    endif()
  endforeach()
endforeach()

set(all_parsers)
foreach(entry IN LISTS TELAR_NVIM_PARSERS)
  string(REPLACE "|" ";" entry "${entry}")
  list(GET entry 0 language)
  list(GET entry 1 source)
  list(GET entry 2 location)
  set(grammar "${grammar_${source}_dir}/${location}/src")
  set(sources "${grammar}/parser.c")
  if(EXISTS "${grammar}/scanner.c")
    list(APPEND sources "${grammar}/scanner.c")
  endif()

  set(target telar-nvim-parser-${language})
  add_library(${target} MODULE ${sources})
  target_include_directories(${target} PRIVATE "${grammar}")
  target_compile_options(${target} PRIVATE -O2 -w)
  set_target_properties(${target} PROPERTIES
    PREFIX ""
    SUFFIX ".so"
    OUTPUT_NAME "${language}"
    C_STANDARD 11
    C_VISIBILITY_PRESET default
    LINKER_LANGUAGE C)
  install(TARGETS ${target} LIBRARY DESTINATION share/telar/editor/parser)
  list(APPEND all_parsers ${target})
endforeach()

add_custom_target(telar-nvim-parsers
  COMMAND "${CMAKE_COMMAND}" --install "${CMAKE_CURRENT_BINARY_DIR}" --prefix "${CMAKE_INSTALL_PREFIX}"
  DEPENDS ${all_parsers}
  VERBATIM)
