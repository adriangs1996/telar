include_guard(GLOBAL)

# Pinned FreeType and HarfBuzz built once into .dependencies-cache/fonts via telar_managed_build,
# matching the managed OpenSSL and native libraries so cold builds do not recompile them.
include("${TELAR_ROOT}/cmake/dependencies.cmake")
find_package(Threads REQUIRED)

telar_managed_build(NAME "fonts (FreeType and HarfBuzz)" RECIPE "${TELAR_ROOT}/cmake/fonts"
  ROOT "${TELAR_DEPENDENCIES_DIR}/fonts" TARGET telar-fonts JOBS "${TELAR_DEPENDENCIES_JOBS}"
  FILES CMakeLists.txt RESULT TELAR_FONTS_PREFIX)

add_library(gui-freetype STATIC IMPORTED GLOBAL)
set_target_properties(gui-freetype PROPERTIES
  IMPORTED_LOCATION "${TELAR_FONTS_PREFIX}/lib/libtelar-freetype.a"
  INTERFACE_SYSTEM_INCLUDE_DIRECTORIES "${TELAR_FONTS_PREFIX}/include/freetype"
  INTERFACE_INCLUDE_DIRECTORIES "${TELAR_FONTS_PREFIX}/include/freetype")
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_link_options(gui-freetype INTERFACE "LINKER:--exclude-libs,libtelar-freetype.a")
endif()

add_library(gui-harfbuzz STATIC IMPORTED GLOBAL)
set_target_properties(gui-harfbuzz PROPERTIES
  IMPORTED_LOCATION "${TELAR_FONTS_PREFIX}/lib/libtelar-harfbuzz.a"
  INTERFACE_SYSTEM_INCLUDE_DIRECTORIES "${TELAR_FONTS_PREFIX}/include/harfbuzz"
  INTERFACE_INCLUDE_DIRECTORIES "${TELAR_FONTS_PREFIX}/include/harfbuzz")
target_link_libraries(gui-harfbuzz INTERFACE gui-freetype Threads::Threads)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_link_options(gui-harfbuzz INTERFACE "LINKER:--exclude-libs,libtelar-harfbuzz.a")
endif()

install(FILES "${TELAR_FONTS_PREFIX}/share/licenses/freetype.txt" DESTINATION share/licenses/telar-gui)
install(FILES "${TELAR_FONTS_PREFIX}/share/licenses/harfbuzz.txt" DESTINATION share/licenses/telar-gui)
