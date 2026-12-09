cmake_minimum_required(VERSION 3.24)
project(telar_qt LANGUAGES C CXX)

include(ExternalProject)
include(manifest.cmake)
include("${TELAR_MANAGED_TOOLCHAIN}")
find_program(TELAR_QT_PATCH patch REQUIRED)
set(TELAR_DOWNLOAD_DIR "${CMAKE_CURRENT_BINARY_DIR}/downloads" CACHE PATH "Verified Qt source archive cache")
set(CMAKE_INSTALL_PREFIX "${CMAKE_CURRENT_BINARY_DIR}/install" CACHE PATH "Private Qt installation" FORCE)

if(APPLE)
  set(CMAKE_OBJC_COMPILER "${CMAKE_C_COMPILER}")
  set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
  enable_language(OBJC OBJCXX)
  include(CheckOBJCXXCompilerFlag)
  check_objcxx_compiler_flag(-fno-objc-msgsend-class-selector-stubs TELAR_QT_HAS_OBJC_CLASS_STUB_CONTROL)
  if(TELAR_QT_HAS_OBJC_CLASS_STUB_CONTROL)
    string(APPEND CMAKE_OBJC_FLAGS " -fno-objc-msgsend-class-selector-stubs")
    string(APPEND CMAKE_OBJCXX_FLAGS " -fno-objc-msgsend-class-selector-stubs")
  endif()
endif()

telar_forwarded_toolchain(toolchain)
set(qt_arguments
  ${toolchain}
  "-DCMAKE_INSTALL_PREFIX:PATH=${CMAKE_INSTALL_PREFIX}"
  "-DCMAKE_BUILD_TYPE:STRING=Release"
  "-DBUILD_SHARED_LIBS:BOOL=ON"
  "-DQT_BUILD_TESTS:BOOL=OFF"
  "-DQT_BUILD_EXAMPLES:BOOL=OFF"
  "-DQT_BUILD_BENCHMARKS:BOOL=OFF"
  "-DQT_HOST_PATH:PATH="
  "-DCMAKE_PREFIX_PATH:PATH=${CMAKE_INSTALL_PREFIX}"
  "-DQT_ADDITIONAL_PACKAGES_PREFIX_PATH:PATH=${CMAKE_INSTALL_PREFIX}")

set(base_arguments
  -DFEATURE_widgets:BOOL=OFF
  -DFEATURE_printsupport:BOOL=OFF
  -DFEATURE_sql:BOOL=OFF
  -DFEATURE_system_zlib:BOOL=OFF
  -DFEATURE_system_pcre2:BOOL=OFF
  -DFEATURE_system_doubleconversion:BOOL=OFF
  -DFEATURE_system_libb2:BOOL=OFF
  -DFEATURE_system_freetype:BOOL=OFF
  -DFEATURE_system_harfbuzz:BOOL=OFF
  -DFEATURE_system_jpeg:BOOL=OFF
  -DFEATURE_system_png:BOOL=OFF
  -DFEATURE_system_textmarkdownreader:BOOL=OFF
  -DFEATURE_icu:BOOL=OFF
  # The client reaches its runtime over local sockets only; Qt's TLS would
  # load whichever OpenSSL the system has.
  -DFEATURE_openssl:BOOL=OFF
  -DFEATURE_brotli:BOOL=OFF
  -DFEATURE_zstd:BOOL=OFF)
if(APPLE)
  list(APPEND base_arguments -DFEATURE_vulkan:BOOL=OFF)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # Qt WebEngine compiles Chromium against libc++ only when qtbase records that Qt uses it.
  list(APPEND base_arguments -DFEATURE_fontconfig:BOOL=ON -DFEATURE_xcb:BOOL=ON -DFEATURE_vulkan:BOOL=ON
    -DFEATURE_stdlib_libcpp:BOOL=ON)
else()
  message(FATAL_ERROR "The managed Qt build supports native macOS and Linux builds")
endif()

# URL and SHA256 default to the module's archive of this Qt release; an empty BUILD_COMMAND
# keeps ExternalProject's own.
function(telar_qt_module module)
  cmake_parse_arguments(MODULE "" "URL;SHA256;BINARY_DIR" "DEPENDS;ARGUMENTS;PATCH_COMMAND;BUILD_COMMAND" ${ARGN})
  if(NOT MODULE_URL)
    set(MODULE_URL "${TELAR_QT_SOURCE_URL}/${module}-everywhere-src-${TELAR_QT_VERSION}.tar.xz")
    set(MODULE_SHA256 "${TELAR_QT_SHA256_${module}}")
  endif()
  if(MODULE_BUILD_COMMAND)
    set(MODULE_BUILD_COMMAND BUILD_COMMAND ${MODULE_BUILD_COMMAND})
  endif()
  if(MODULE_BINARY_DIR)
    set(MODULE_BINARY_DIR BINARY_DIR "${MODULE_BINARY_DIR}")
  endif()
  ExternalProject_Add(${module}
    URL "${MODULE_URL}"
    URL_HASH "SHA256=${MODULE_SHA256}"
    TLS_VERIFY TRUE
    DOWNLOAD_DIR "${TELAR_DOWNLOAD_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    UPDATE_COMMAND ""
    PATCH_COMMAND ${MODULE_PATCH_COMMAND}
    CMAKE_GENERATOR Ninja
    LIST_SEPARATOR "|"
    CMAKE_ARGS ${qt_arguments} ${MODULE_ARGUMENTS}
    ${MODULE_BUILD_COMMAND}
    ${MODULE_BINARY_DIR}
    DEPENDS ${MODULE_DEPENDS}
    INSTALL_COMMAND "${CMAKE_COMMAND}" --install <BINARY_DIR>
      COMMAND "${CMAKE_COMMAND}" -E copy_directory <SOURCE_DIR>/LICENSES "${CMAKE_INSTALL_PREFIX}/share/licenses/qt/${module}"
    USES_TERMINAL_DOWNLOAD TRUE
    USES_TERMINAL_CONFIGURE TRUE
    USES_TERMINAL_BUILD TRUE
    USES_TERMINAL_INSTALL TRUE)
endfunction()

telar_qt_module(qtbase ARGUMENTS ${base_arguments}
  PATCH_COMMAND "${CMAKE_COMMAND}"
    "-DSOURCE_DIR=<SOURCE_DIR>"
    "-DDOWNLOAD_DIR=${TELAR_DOWNLOAD_DIR}"
    "-DPATCH_EXECUTABLE=${TELAR_QT_PATCH}"
    -P "${CMAKE_CURRENT_SOURCE_DIR}/patch.cmake")
# The GUI loads Qt Quick Controls with the Basic style only and imports no
# Labs, Dialogs, Particles or design-tool module, so none of them is built.
set(declarative_arguments
  -DFEATURE_quickcontrols2_fusion:BOOL=OFF
  -DFEATURE_quickcontrols2_imagine:BOOL=OFF
  -DFEATURE_quickcontrols2_material:BOOL=OFF
  -DFEATURE_quickcontrols2_universal:BOOL=OFF
  -DFEATURE_quickcontrols2_fluentwinui3:BOOL=OFF
  -DFEATURE_quickcontrols2_stylekit:BOOL=OFF
  -DFEATURE_quickcontrols2_macos:BOOL=OFF
  -DFEATURE_quickcontrols2_ios:BOOL=OFF
  -DFEATURE_quickcontrols2_windows:BOOL=OFF
  -DFEATURE_quick_designer:BOOL=OFF
  -DFEATURE_quick_dialogs:BOOL=OFF
  -DFEATURE_quick_particles:BOOL=OFF
  -DFEATURE_quickshapes_designhelpers:BOOL=OFF
  -DFEATURE_qml_designsupport:BOOL=OFF
  -DFEATURE_qml_labs:BOOL=OFF
  -DFEATURE_qml_xmllistmodel:BOOL=OFF)

telar_qt_module(qtshadertools DEPENDS qtbase)
telar_qt_module(qtdeclarative DEPENDS qtshadertools ARGUMENTS ${declarative_arguments})
telar_qt_module(qtsvg DEPENDS qtbase)
telar_qt_module(qtwebchannel DEPENDS qtdeclarative)
telar_qt_module(qtpositioning DEPENDS qtdeclarative)

if(APPLE)
  # The archive holds the prefix's own layout (lib/, libexec/, qml/, resources/...): it is copied
  # in once the modules its libraries link are installed. `cp -a` keeps the frameworks' links, which
  # `cmake -E copy_directory` follows: the helper process finds QtWebEngineCore only from
  # Versions/A, where its rpath leads back to lib/.
  ExternalProject_Add(qtwebengine
    URL "${TELAR_QT_WEBENGINE_REPOSITORY}/${TELAR_QT_WEBENGINE_PATH_macos}/${TELAR_QT_WEBENGINE_BUILD}${TELAR_QT_WEBENGINE_ARCHIVE_macos}"
    URL_HASH "SHA256=${TELAR_QT_WEBENGINE_SHA256_macos}"
    TLS_VERIFY TRUE
    DOWNLOAD_DIR "${TELAR_DOWNLOAD_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    UPDATE_COMMAND ""
    CONFIGURE_COMMAND ""
    BUILD_COMMAND ""
    INSTALL_COMMAND cp -a <SOURCE_DIR>/. "${CMAKE_INSTALL_PREFIX}"
    DEPENDS qtdeclarative qtwebchannel qtpositioning
    USES_TERMINAL_DOWNLOAD TRUE)
else()
  if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
    set(node_platform x86_64)
  elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64)$")
    set(node_platform aarch64)
  else()
    message(FATAL_ERROR "Qt WebEngine ${TELAR_QT_VERSION} builds on x86_64 and aarch64 Linux only")
  endif()
  # Unpacked in the build tree, not installed: only Chromium's build scripts run it.
  ExternalProject_Add(nodejs
    URL "${TELAR_QT_NODEJS_URL}/${TELAR_QT_NODEJS_ARCHIVE_${node_platform}}"
    URL_HASH "SHA256=${TELAR_QT_NODEJS_SHA256_${node_platform}}"
    TLS_VERIFY TRUE
    DOWNLOAD_DIR "${TELAR_DOWNLOAD_DIR}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
    SOURCE_DIR "${CMAKE_CURRENT_BINARY_DIR}/nodejs"
    UPDATE_COMMAND ""
    CONFIGURE_COMMAND ""
    BUILD_COMMAND ""
    INSTALL_COMMAND "")

  # Qt's Linux WebEngine binaries link libstdc++, which this prefix's libc++ Qt cannot resolve, so it is
  # built here for what the pages use: no PDF, printing, spelling, WebRTC, extensions, plugins or sound.
  # Chromium keeps its bundled ICU, RE2 and Snappy, as the system's are C++ built against libstdc++.
  set(webengine_arguments
    -DFEATURE_qtpdf_build:BOOL=OFF
    -DFEATURE_webengine_printing_and_pdf:BOOL=OFF
    -DFEATURE_webengine_spellchecker:BOOL=OFF
    -DFEATURE_webengine_webrtc:BOOL=OFF
    -DFEATURE_webengine_webrtc_pipewire:BOOL=OFF
    -DFEATURE_webengine_proprietary_codecs:BOOL=OFF
    -DFEATURE_webengine_extensions:BOOL=OFF
    -DFEATURE_webengine_pepper_plugins:BOOL=OFF
    -DFEATURE_webengine_kerberos:BOOL=OFF
    -DFEATURE_webengine_geolocation:BOOL=OFF
    -DFEATURE_webengine_vaapi:BOOL=OFF
    -DFEATURE_webenginedriver:BOOL=OFF
    -DFEATURE_webengine_system_alsa:BOOL=OFF
    -DFEATURE_webengine_system_pulseaudio:BOOL=OFF
    -DFEATURE_webengine_system_icu:BOOL=OFF
    -DFEATURE_webengine_system_re2:BOOL=OFF
    -DFEATURE_webengine_system_snappy:BOOL=OFF
    # lld links the library in a fraction of GNU ld's memory; Chromium's own links keep the default.
    -DCMAKE_LINKER_TYPE:STRING=LLD
    "-DNodejs_EXECUTABLE:FILEPATH=${CMAKE_CURRENT_BINARY_DIR}/nodejs/bin/node")
  # Chromium's build tools link the toolchain's shared libc++, which the loader does not search, and
  # its ninja runs as many compilations as NINJAFLAGS says, a few GB of memory each.
  execute_process(COMMAND "${CMAKE_CXX_COMPILER}" -print-file-name=libc++.so
    OUTPUT_VARIABLE libcxx OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
  cmake_path(GET libcxx PARENT_PATH libcxx_directory)
  # Chromium's ninja names files after the whole build path, up to 180 bytes more, and Linux names
  # hold 255: the build sits beside the cache's builds, named by eight digits of this one's key.
  cmake_path(GET TELAR_DOWNLOAD_DIR PARENT_PATH cache_root)
  cmake_path(GET CMAKE_CURRENT_BINARY_DIR FILENAME key)
  string(SUBSTRING "${key}" 0 8 key)
  set(webengine_build "${cache_root}/w${key}")
  string(LENGTH "${webengine_build}" webengine_build_length)
  if(webengine_build_length GREATER 72)
    message(FATAL_ERROR "Qt WebEngine cannot build in ${webengine_build}: Chromium names files after this path, "
      "which must be at most 72 bytes. Point TELAR_GUI_QT_BUILD_DIR at a shorter directory.")
  endif()
  telar_qt_module(qtwebengine URL "${TELAR_QT_WEBENGINE_SOURCE_URL}" SHA256 "${TELAR_QT_WEBENGINE_SOURCE_SHA256}"
    BINARY_DIR "${webengine_build}"
    DEPENDS qtdeclarative qtwebchannel qtpositioning nodejs
    ARGUMENTS ${webengine_arguments}
    BUILD_COMMAND "${CMAKE_COMMAND}" -E env "LD_LIBRARY_PATH=${libcxx_directory}" "NINJAFLAGS=-j${TELAR_MANAGED_JOBS}"
      "${CMAKE_COMMAND}" --build <BINARY_DIR>)
endif()

set(qt_modules qtbase qtshadertools qtdeclarative qtsvg qtwebchannel qtpositioning qtwebengine)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  telar_qt_module(qtwayland DEPENDS qtdeclarative
    ARGUMENTS -DFEATURE_wayland_client:BOOL=ON -DFEATURE_wayland_server:BOOL=ON)
  list(APPEND qt_modules qtwayland)
endif()
add_custom_target(telar-qt DEPENDS ${qt_modules})
file(MAKE_DIRECTORY "${CMAKE_INSTALL_PREFIX}/share/licenses/qt")
configure_file(manifest.cmake "${CMAKE_INSTALL_PREFIX}/share/licenses/qt/manifest.cmake" COPYONLY)
