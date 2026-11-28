# Builds the pinned FreeType and HarfBuzz the window rasterizes and shapes text with, as static
# libraries in one installation that src/gui/cmake/fonts.cmake imports.
cmake_minimum_required(VERSION 3.24)
project(telar_fonts LANGUAGES C CXX)

include("${TELAR_MANAGED_TOOLCHAIN}")
set(TELAR_DOWNLOAD_DIR "${CMAKE_CURRENT_BINARY_DIR}/downloads" CACHE PATH "Verified source archive cache")
set(CMAKE_INSTALL_PREFIX "${CMAKE_CURRENT_BINARY_DIR}/install" CACHE PATH "Private installation" FORCE)
set(CMAKE_BUILD_TYPE Release)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

file(MAKE_DIRECTORY "${TELAR_DOWNLOAD_DIR}")

set(FREETYPE_URL "https://github.com/freetype/freetype/archive/refs/tags/VER-2-13-2.tar.gz")
set(FREETYPE_SHA256 "427201f5d5151670d05c1f5b45bef5dda1f2e7dd971ef54f0feaaa7ffd2ab90c")
set(FREETYPE_ARCHIVE "${TELAR_DOWNLOAD_DIR}/VER-2-13-2.tar.gz")
set(FREETYPE_EXTRACT "${CMAKE_CURRENT_BINARY_DIR}/src/freetype")

file(DOWNLOAD "${FREETYPE_URL}" "${FREETYPE_ARCHIVE}"
  EXPECTED_HASH "SHA256=${FREETYPE_SHA256}"
  TLS_VERIFY ON)
if(NOT EXISTS "${FREETYPE_EXTRACT}/.extracted")
  file(REMOVE_RECURSE "${FREETYPE_EXTRACT}")
  file(MAKE_DIRECTORY "${FREETYPE_EXTRACT}")
  file(ARCHIVE_EXTRACT INPUT "${FREETYPE_ARCHIVE}" DESTINATION "${FREETYPE_EXTRACT}")
  file(TOUCH "${FREETYPE_EXTRACT}/.extracted")
endif()
file(GLOB FREETYPE_SUBDIRS LIST_DIRECTORIES true "${FREETYPE_EXTRACT}/freetype-*")
list(GET FREETYPE_SUBDIRS 0 FREETYPE_SRC)

set(freetype_source_names
  src/autofit/autofit.c
  src/base/ftbase.c
  src/base/ftbbox.c
  src/base/ftbdf.c
  src/base/ftbitmap.c
  src/base/ftcid.c
  src/base/ftfstype.c
  src/base/ftgasp.c
  src/base/ftglyph.c
  src/base/ftgxval.c
  src/base/ftinit.c
  src/base/ftmm.c
  src/base/ftotval.c
  src/base/ftpatent.c
  src/base/ftpfr.c
  src/base/ftstroke.c
  src/base/ftsynth.c
  src/base/fttype1.c
  src/base/ftwinfnt.c
  src/bdf/bdf.c
  src/bzip2/ftbzip2.c
  src/cache/ftcache.c
  src/cff/cff.c
  src/cid/type1cid.c
  src/gzip/ftgzip.c
  src/lzw/ftlzw.c
  src/pcf/pcf.c
  src/pfr/pfr.c
  src/psaux/psaux.c
  src/pshinter/pshinter.c
  src/psnames/psnames.c
  src/raster/raster.c
  src/sdf/sdf.c
  src/sfnt/sfnt.c
  src/smooth/smooth.c
  src/svg/svg.c
  src/truetype/truetype.c
  src/type1/type1.c
  src/type42/type42.c
  src/winfonts/winfnt.c)
list(TRANSFORM freetype_source_names PREPEND "${FREETYPE_SRC}/" OUTPUT_VARIABLE freetype_sources)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  list(APPEND freetype_sources "${FREETYPE_SRC}/builds/unix/ftsystem.c")
else()
  list(APPEND freetype_sources "${FREETYPE_SRC}/src/base/ftsystem.c")
endif()
list(APPEND freetype_sources "${FREETYPE_SRC}/src/base/ftdebug.c")

add_library(telar-freetype STATIC ${freetype_sources})
target_include_directories(telar-freetype SYSTEM PUBLIC "${FREETYPE_SRC}/include")
target_compile_definitions(telar-freetype PRIVATE FT2_BUILD_LIBRARY HAVE_UNISTD_H HAVE_FCNTL_H)
target_compile_options(telar-freetype PRIVATE -O2 -w)
set_target_properties(telar-freetype PROPERTIES POSITION_INDEPENDENT_CODE ON)

set(HARFBUZZ_URL "https://github.com/harfbuzz/harfbuzz/releases/download/11.0.0/harfbuzz-11.0.0.tar.xz")
set(HARFBUZZ_SHA256 "f16351bafe214725fe2c1d5b59f0d93e49905a4b247899fb90d70cff953a2b9b")
set(HARFBUZZ_ARCHIVE "${TELAR_DOWNLOAD_DIR}/harfbuzz-11.0.0.tar.xz")
set(HARFBUZZ_EXTRACT "${CMAKE_CURRENT_BINARY_DIR}/src/harfbuzz")

file(DOWNLOAD "${HARFBUZZ_URL}" "${HARFBUZZ_ARCHIVE}"
  EXPECTED_HASH "SHA256=${HARFBUZZ_SHA256}"
  TLS_VERIFY ON)
if(NOT EXISTS "${HARFBUZZ_EXTRACT}/.extracted")
  file(REMOVE_RECURSE "${HARFBUZZ_EXTRACT}")
  file(MAKE_DIRECTORY "${HARFBUZZ_EXTRACT}")
  file(ARCHIVE_EXTRACT INPUT "${HARFBUZZ_ARCHIVE}" DESTINATION "${HARFBUZZ_EXTRACT}")
  file(TOUCH "${HARFBUZZ_EXTRACT}/.extracted")
endif()
file(GLOB HARFBUZZ_SUBDIRS LIST_DIRECTORIES true "${HARFBUZZ_EXTRACT}/harfbuzz-*")
list(GET HARFBUZZ_SUBDIRS 0 HARFBUZZ_SRC)

add_library(telar-harfbuzz STATIC "${HARFBUZZ_SRC}/src/harfbuzz.cc")
find_package(Threads REQUIRED)
target_include_directories(telar-harfbuzz SYSTEM PUBLIC "${HARFBUZZ_SRC}/src")
target_link_libraries(telar-harfbuzz PUBLIC telar-freetype Threads::Threads)
target_compile_definitions(telar-harfbuzz PRIVATE
  HAVE_STDBOOL_H HAVE_UNISTD_H HAVE_SYS_MMAN_H HAVE_PTHREAD=1 HAVE_FREETYPE=1
  HAVE_FT_GET_VAR_BLEND_COORDINATES=1 HAVE_FT_SET_VAR_BLEND_COORDINATES=1
  HAVE_FT_DONE_MM_VAR=1 HAVE_FT_GET_TRANSFORM=1)
target_compile_options(telar-harfbuzz PRIVATE -O2 -w)
set_target_properties(telar-harfbuzz PROPERTIES POSITION_INDEPENDENT_CODE ON)

install(TARGETS telar-freetype telar-harfbuzz ARCHIVE DESTINATION lib)
install(DIRECTORY "${FREETYPE_SRC}/include/" DESTINATION include/freetype)
install(DIRECTORY "${HARFBUZZ_SRC}/src/" DESTINATION include/harfbuzz FILES_MATCHING PATTERN "*.h" PATTERN "*.hh")
install(FILES "${FREETYPE_SRC}/docs/FTL.TXT" DESTINATION share/licenses RENAME freetype.txt)
install(FILES "${HARFBUZZ_SRC}/COPYING" DESTINATION share/licenses RENAME harfbuzz.txt)

add_custom_target(telar-fonts
  COMMAND "${CMAKE_COMMAND}" --install "${CMAKE_CURRENT_BINARY_DIR}" --prefix "${CMAKE_INSTALL_PREFIX}"
  DEPENDS telar-freetype telar-harfbuzz
  VERBATIM)
