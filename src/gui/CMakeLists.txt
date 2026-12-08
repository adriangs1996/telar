# Qt built with -reduce-relocations hands -fPIC to every target that links it on Linux. Every
# domain compiles with it there, so the importers of a module agree on its flags and CMake
# synthesizes one set of BMIs for them, not one for Qt's importers and one for the others.
set(gui_position_independent)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(gui_position_independent -fPIC)
endif()
telar_process(gui OPTIONS ${TELAR_WARNINGS} ${gui_position_independent} QML ui)

option(TELAR_GUI_NATIVE "Build the native window" ON)

get_filename_component(TELAR_ROOT "../.." ABSOLUTE)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
find_package(Threads REQUIRED)

file(MAKE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(READ "${TELAR_ROOT}/lib/config/bootstrap.lua" TELAR_CONFIG_BOOTSTRAP)
configure_file(application/bootstrap.inc.in "${CMAKE_CURRENT_BINARY_DIR}/generated/gui_config_bootstrap.inc" @ONLY)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${TELAR_ROOT}/lib/config/bootstrap.lua")

include(cmake/fonts.cmake)

# What every domain of the GUI compiles and links with.
target_link_libraries(gui-settings INTERFACE tbc::tbc telar::shell telar::render ebnf::ebnf)
target_include_directories(gui-settings INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/generated")
target_link_libraries(gui-settings INTERFACE telar::config telar::machines gui-harfbuzz deps::ghostty_vt)

# The folders of the module domains; tools/check-cpp-modules.py orders them by what they import.
foreach(domain IN ITEMS foundation features
    platform
    application)
  add_subdirectory(${domain})
endforeach()

add_library(gui-posix STATIC platform/clipboard_image_file.c foundation/system/system-peer_identity.cpp foundation/system/system-window_lease.cpp foundation/system/system-profile_file.cpp foundation/system/system-stdio_socket.cpp foundation/system/system-managed_directory.cpp foundation/system/system-process_group.cpp
  foundation/system/system-runtime_endpoint.cpp foundation/system/system-login_shell.cpp)
target_sources(gui-posix PRIVATE platform/platform-clipboard_image_pipe.cpp)
target_link_libraries(gui-posix PUBLIC gui-foundation-core gui-foundation-system gui-platform Threads::Threads)
set_target_properties(gui-posix PROPERTIES POSITION_INDEPENDENT_CODE ON)
add_executable(telar-gui-command platform/surface_command_main.c)
target_compile_definitions(telar-gui-command PRIVATE "$<$<PLATFORM_ID:Linux>:_GNU_SOURCE>")
target_compile_options(telar-gui-command PRIVATE ${TELAR_WARNINGS})
target_link_libraries(telar-gui-command PRIVATE telar::build_flags)

add_library(gui-editor-config INTERFACE)
target_link_libraries(gui-editor-config INTERFACE gui-settings deps::ghostty_vt)
target_include_directories(gui-editor-config INTERFACE "${CMAKE_CURRENT_BINARY_DIR}/generated")

file(GENERATE
  OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/clangd/config/compile_flags.txt"
  CONTENT "-xc++\n-std=c++${CMAKE_CXX_STANDARD}\n-I$<JOIN:$<REMOVE_DUPLICATES:$<TARGET_PROPERTY:gui-editor-config,INTERFACE_INCLUDE_DIRECTORIES>>,\n-I>\n-D$<JOIN:$<TARGET_PROPERTY:gui-editor-config,INTERFACE_COMPILE_DEFINITIONS>,\n-D>\n")

add_custom_target(gui-editor)
add_library(gui-editor-context INTERFACE)
target_link_libraries(gui-editor-context INTERFACE gui-editor-config)
file(GENERATE
  OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/clangd/domain/compile_flags.txt"
  CONTENT "-xc++\n-std=c++${CMAKE_CXX_STANDARD}\n-I$<JOIN:$<REMOVE_DUPLICATES:$<TARGET_PROPERTY:gui-editor-context,INTERFACE_INCLUDE_DIRECTORIES>>,\n-I>\n-D$<JOIN:$<TARGET_PROPERTY:gui-editor-context,INTERFACE_COMPILE_DEFINITIONS>,\n-D>\n")

if(TELAR_GUI_NATIVE)
  # The fonts domain's faces and shaping, which only the native window uses.
  add_library(gui-fonts-native STATIC foundation/fonts/fonts-face.cpp foundation/fonts/fonts-ligature_coverage.cpp foundation/fonts/fonts-font_requests.cpp foundation/fonts/fonts-row_text_layout.cpp)
  target_link_libraries(gui-fonts-native PUBLIC gui-foundation-core gui-foundation-terminal gui-foundation-fonts gui-harfbuzz)
  target_link_libraries(gui-editor-context INTERFACE gui-fonts-native)
  target_compile_options(gui-fonts-native PRIVATE -ffp-contract=off)
  set_target_properties(gui-fonts-native PROPERTIES POSITION_INDEPENDENT_CODE ON)

  include(cmake/qt.cmake)
  find_package(Qt6 ${TELAR_QT_VERSION} EXACT REQUIRED COMPONENTS Gui Qml Quick QuickControls2 Network Concurrent ShaderTools Svg
    WebEngineCore WebEngineQuick WebChannel WebChannelQuick
    PATHS "${TELAR_GUI_QT_PREFIX}/lib/cmake/Qt6" NO_DEFAULT_PATH)
  find_package(Qt6GuiPrivate ${TELAR_QT_VERSION} EXACT REQUIRED CONFIG
    PATHS "${TELAR_GUI_QT_PREFIX}/lib/cmake/Qt6GuiPrivate" NO_DEFAULT_PATH)
  qt_standard_project_setup(REQUIRES 6.7)
  set(CMAKE_AUTOMOC OFF)
  set(CMAKE_AUTOUIC OFF)
  include(cmake/qt_modules.cmake)
  add_subdirectory(qt)

  add_library(gui-surface-command STATIC ui/kit/process/surface_command/surface_command.cpp)
  target_sources(gui-surface-command PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/ui"
    FILES ui/kit/process/surface_command/surface_command.cppm)
  target_link_libraries(gui-surface-command PUBLIC gui-foundation-core gui-foundation-system gui-posix gui-platform gui-qt telar::base Qt6::Core)
  set_target_properties(gui-surface-command PROPERTIES POSITION_INDEPENDENT_CODE ON)
  add_dependencies(gui-surface-command telar-gui-command)

  add_library(gui-machine-profiles-modules STATIC)
  target_sources(gui-machine-profiles-modules PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/ui"
    FILES ui/app/overlays/machine_prompt/machine_profiles_source/machine_profiles_source.cppm)
  target_link_libraries(gui-machine-profiles-modules PUBLIC gui-foundation-core gui-foundation-system gui-posix gui-platform gui-application gui-qt telar::base Qt6::Concurrent)
  set_target_properties(gui-machine-profiles-modules PROPERTIES POSITION_INDEPENDENT_CODE ON)

  add_library(gui-machine-profiles STATIC ui/app/overlays/machine_prompt/machine_profiles_source/machine_profiles_source.cpp)
  target_link_libraries(gui-machine-profiles PUBLIC gui-machine-profiles-modules)
  telar_add_qt_moc(gui-machine-profiles MODULES_TARGET gui-machine-profiles-modules
    SOURCES ui/app/overlays/machine_prompt/machine_profiles_source/machine_profiles_source.cppm)
  set_target_properties(gui-machine-profiles PROPERTIES POSITION_INDEPENDENT_CODE ON)
  if(Qt6_VERSION VERSION_GREATER_EQUAL 6.8)
    qt_policy(SET QTP0004 NEW)
  endif()

  # The platform domain's native window, fonts and clipboard images, on Qt.
  add_library(gui-platform-native STATIC foundation/system/system-host_name.cpp)
  target_sources(gui-platform-native PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/ui"
    FILES ui/kit/scene/optical_text/optical_text.cppm)
  target_link_libraries(gui-platform-native PUBLIC gui-foundation-core gui-foundation-system gui-foundation-fonts gui-platform gui-posix gui-qt gui-qt-platform telar::base telar::platform telar::tbc Qt6::Gui PRIVATE Qt6::Quick)
  set_target_properties(gui-platform-native PROPERTIES POSITION_INDEPENDENT_CODE ON)
  if(APPLE)
    if(NOT DEFINED CMAKE_OBJCXX_COMPILER AND "$ENV{OBJCXX}" STREQUAL "" AND CMAKE_CXX_COMPILER_ID MATCHES "Clang")
      set(CMAKE_OBJCXX_COMPILER "${CMAKE_CXX_COMPILER}")
    endif()

    enable_language(OBJCXX)
    if(NOT DEFINED CMAKE_OBJC_COMPILER AND "$ENV{OBJC}" STREQUAL "" AND CMAKE_CXX_COMPILER_ID MATCHES "Clang")
      set(CMAKE_OBJC_COMPILER "${CMAKE_CXX_COMPILER}")
    endif()

    enable_language(OBJC)
    set(CMAKE_OBJCXX_STANDARD 23)
    set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
    include(CheckOBJCXXCompilerFlag)
    check_objcxx_compiler_flag(-fno-objc-msgsend-class-selector-stubs TELAR_GUI_HAS_OBJC_CLASS_STUB_CONTROL)
    target_sources(gui-platform-native PRIVATE platform/macos/window.mm platform/macos/blur_symbols.m platform/macos/text_input.mm platform/macos/scroll_event.mm qt/platform/macos/scroll_event.cpp platform/macos/clipboard_image_source.mm platform/macos/clipboard_image_source.cpp)
    target_sources(gui-platform-native PRIVATE platform/macos/font.mm platform/macos/glyph_rasterizer.mm foundation/fonts/fonts-glyph_rasterizer.cpp)
    target_sources(gui-platform-native PRIVATE ui/kit/scene/optical_text/macos/optical_text.cpp)
    target_sources(gui-platform-native PRIVATE platform/macos/file_drag.mm qt/platform/macos/file_drag.cpp)
    target_link_libraries(gui-platform-native PRIVATE Qt6::GuiPrivate)
    target_compile_options(gui-platform-native PRIVATE "$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fobjc-arc>")
    if(TELAR_GUI_HAS_OBJC_CLASS_STUB_CONTROL)
      target_compile_options(gui-platform-native PRIVATE "$<$<COMPILE_LANGUAGE:OBJC,OBJCXX>:-fno-objc-msgsend-class-selector-stubs>")
    endif()

    target_link_libraries(gui-platform-native PRIVATE "-framework AppKit" "-framework Carbon" "-framework CoreText" "-framework CoreGraphics" "-framework ImageIO" "-framework UniformTypeIdentifiers")
    # The clipboard image source test checks this source under the sanitizers.
    if(BUILD_TESTING AND TELAR_SANITIZERS)
      set_property(SOURCE platform/macos/clipboard_image_source.mm platform/macos/clipboard_image_source.cpp APPEND PROPERTY COMPILE_OPTIONS -fsanitize=address,undefined -fno-omit-frame-pointer)
    endif()

  elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    find_package(Fontconfig REQUIRED)
    find_package(Qt6 ${TELAR_QT_VERSION} EXACT REQUIRED COMPONENTS WaylandClient
      PATHS "${TELAR_GUI_QT_PREFIX}/lib/cmake/Qt6" NO_DEFAULT_PATH)
    find_package(Qt6WaylandClientPrivate ${TELAR_QT_VERSION} EXACT REQUIRED CONFIG
      PATHS "${TELAR_GUI_QT_PREFIX}/lib/cmake/Qt6WaylandClientPrivate" NO_DEFAULT_PATH)
    find_package(PkgConfig REQUIRED)
    pkg_check_modules(GUI_WAYLAND_CLIENT REQUIRED IMPORTED_TARGET wayland-client)
    pkg_check_modules(GUI_XCB REQUIRED IMPORTED_TARGET xcb)
    find_program(GUI_WAYLAND_SCANNER wayland-scanner REQUIRED)
    set(GUI_BACKGROUND_EFFECT_XML "${CMAKE_CURRENT_SOURCE_DIR}/platform/linux/protocols/ext-background-effect-v1.xml")
    set(GUI_BACKGROUND_EFFECT_DIR "${CMAKE_CURRENT_BINARY_DIR}/gui-wayland")
    set(GUI_BACKGROUND_EFFECT_HEADER "${GUI_BACKGROUND_EFFECT_DIR}/ext-background-effect-v1-client-protocol.h")
    set(GUI_BACKGROUND_EFFECT_SERVER_HEADER "${GUI_BACKGROUND_EFFECT_DIR}/ext-background-effect-v1-server-protocol.h")
    set(GUI_BACKGROUND_EFFECT_CODE "${GUI_BACKGROUND_EFFECT_DIR}/ext-background-effect-v1-protocol.c")
    add_custom_command(OUTPUT "${GUI_BACKGROUND_EFFECT_HEADER}" "${GUI_BACKGROUND_EFFECT_CODE}" "${GUI_BACKGROUND_EFFECT_SERVER_HEADER}"
      COMMAND "${CMAKE_COMMAND}" -E make_directory "${GUI_BACKGROUND_EFFECT_DIR}"
      COMMAND "${GUI_WAYLAND_SCANNER}" client-header "${GUI_BACKGROUND_EFFECT_XML}" "${GUI_BACKGROUND_EFFECT_HEADER}"
      COMMAND "${GUI_WAYLAND_SCANNER}" server-header "${GUI_BACKGROUND_EFFECT_XML}" "${GUI_BACKGROUND_EFFECT_SERVER_HEADER}"
      COMMAND "${GUI_WAYLAND_SCANNER}" private-code "${GUI_BACKGROUND_EFFECT_XML}" "${GUI_BACKGROUND_EFFECT_CODE}"
      DEPENDS "${GUI_BACKGROUND_EFFECT_XML}" VERBATIM)
    target_sources(gui-platform-native PRIVATE foundation/system/system-background_effect.cpp
      platform/linux/background_effect.c "${GUI_BACKGROUND_EFFECT_HEADER}" "${GUI_BACKGROUND_EFFECT_CODE}")
    target_include_directories(gui-platform-native PRIVATE "${GUI_BACKGROUND_EFFECT_DIR}")
    target_link_libraries(gui-platform-native PRIVATE Qt6::WaylandClientPrivate PkgConfig::GUI_WAYLAND_CLIENT PkgConfig::GUI_XCB)
    target_link_libraries(gui-platform-native PRIVATE Fontconfig::Fontconfig)
    target_sources(gui-platform-native PRIVATE platform/linux/font.c)
    target_sources(gui-platform-native PRIVATE platform/linux/window.cpp platform/linux/clipboard_image_source.cpp qt/platform/linux/clipboard_image_monitor.cpp qt/platform/linux/xcb_clipboard_image_monitor.cpp qt/platform/linux/wayland_clipboard_image_monitor.cpp)
    target_sources(gui-platform-native PRIVATE ui/kit/scene/optical_text/linux/optical_text_fallback.cpp)
  else()
    message(FATAL_ERROR "The GUI supports macOS and Linux")
  endif()

  add_library(gui-keyboard STATIC ui/kit/input/terminal_input/terminal_input.cpp)
  target_sources(gui-keyboard PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/ui"
    FILES ui/kit/input/terminal_input/terminal_input.cppm)
  # It imports no domain; the lowest, gui-foundation-core, gives it the GUI's settings.
  target_link_libraries(gui-keyboard PUBLIC gui-foundation-core gui-qt telar::base telar::wire Qt6::Gui)
  set_target_properties(gui-keyboard PROPERTIES POSITION_INDEPENDENT_CODE ON)

  add_library(gui-clipboard-images-modules STATIC)
  target_sources(gui-clipboard-images-modules PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/ui"
    FILES
      ui/app/panes/attachments/clipboard/clipboard.cppm
      ui/app/panes/attachments/clipboard/clipboard-attachment_preview.cppm
      ui/app/panes/attachments/clipboard/clipboard-clipboard_images.cppm)
  target_link_libraries(gui-clipboard-images-modules PUBLIC gui-foundation-core gui-platform gui-platform-native gui-application gui-qt gui-qt-platform telar::base telar::platform telar::tbc Qt6::Concurrent)
  set_target_properties(gui-clipboard-images-modules PROPERTIES POSITION_INDEPENDENT_CODE ON)

  add_library(gui-clipboard-images STATIC ui/app/panes/attachments/clipboard/attachment_preview.cpp ui/app/panes/attachments/clipboard/clipboard_images.cpp)
  target_link_libraries(gui-clipboard-images PUBLIC gui-clipboard-images-modules)
  telar_add_qt_moc(gui-clipboard-images MODULES_TARGET gui-clipboard-images-modules
    SOURCES ui/app/panes/attachments/clipboard/clipboard-clipboard_images.cppm)
  set_target_properties(gui-clipboard-images PROPERTIES POSITION_INDEPENDENT_CODE ON)

  set(gui_quick_module_targets
    gui-foundation-core gui-foundation-system gui-foundation-text
    gui-foundation-terminal gui-foundation-fonts gui-foundation-actions gui-foundation-keys gui-foundation-model
    gui-foundation-agents gui-foundation-drawing gui-foundation-forms gui-foundation-icons
    gui-platform gui-application gui-qt gui-qt-private gui-qt-platform gui-qt-webengine
    telar::base telar::wire telar::platform telar::tbc)

  file(GLOB_RECURSE gui_quick_interfaces CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/ui/*.cppm")
  list(FILTER gui_quick_interfaces EXCLUDE REGEX "/(tests|tools|surface_command|terminal_input|machine_profiles_source|clipboard|optical_text)/")
  list(SORT gui_quick_interfaces)

  add_library(gui-quick-modules STATIC)
  set_target_properties(gui-quick-modules PROPERTIES POSITION_INDEPENDENT_CODE ON)
  target_sources(gui-quick-modules PUBLIC FILE_SET CXX_MODULES BASE_DIRS "${CMAKE_CURRENT_SOURCE_DIR}/ui" FILES ${gui_quick_interfaces})
  target_link_libraries(gui-quick-modules PUBLIC ${gui_quick_module_targets}
    gui-clipboard-images-modules gui-platform-native gui-keyboard gui-fonts-native gui-machine-profiles-modules gui-surface-command
    Qt6::Quick Qt6::QuickControls2 Qt6::Network Qt6::Concurrent Qt6::Svg
    PRIVATE Qt6::GuiPrivate)

  add_library(gui-quick STATIC)
  set_target_properties(gui-quick PROPERTIES POSITION_INDEPENDENT_CODE ON)
  target_link_libraries(gui-quick PRIVATE Qt6::GuiPrivate)
  target_link_libraries(gui-quick PUBLIC gui-quick-modules gui-clipboard-images gui-machine-profiles)
  # The interfaces' vtables name member functions gui-quick defines, and gui-quick imports the
  # interfaces: two archives that need each other, which CMake repeats on the link line for GNU ld.
  # $<LINK_ONLY:...> keeps the cycle out of the interfaces' compilation.
  target_link_libraries(gui-quick-modules INTERFACE $<LINK_ONLY:gui-quick>)
  set_source_files_properties(ui/app/panes/attachments/clipboard/attachment_preview.cpp PROPERTIES COMPILE_OPTIONS "-ffp-contract=off")

  # Separate static target for generated Qt meta-objects and QML type registrations so gui-quick's
  # hand-written implementation units compile in parallel instead of waiting on moc collection.
  add_library(gui-quick-moc STATIC)
  set_target_properties(gui-quick-moc PROPERTIES POSITION_INDEPENDENT_CODE ON)
  target_link_libraries(gui-quick-moc PUBLIC gui-quick-modules PRIVATE Qt6::GuiPrivate)

  # Separate static target for QML resources, qmlcache AOT units, shaders, fonts and icons:
  # no C++23 module imports, so no clang-scan-deps, no compiler plugins, and generated qmlcache
  # files batch via Unity build (parsing QtQml headers once per batch instead of once per QML file).
  qt_add_library(gui-quick-qml STATIC)
  set_target_properties(gui-quick-qml PROPERTIES
    POSITION_INDEPENDENT_CODE ON
    CXX_SCAN_FOR_MODULES OFF
    UNITY_BUILD ON
    UNITY_BUILD_BATCH_SIZE 16)
  target_link_libraries(gui-quick-qml PRIVATE Qt6::Quick)

  # Qt adapters import C++23 modules that import `std`; Clang does not merge stdlib types
  # such as std::string_view across a precompiled header (-include-pch) and the `std` BMI,
  # so gui-quick compiles without a precompiled header.
  set(TELAR_GUI_LINK_HOST_HEADER "" CACHE FILEPATH "Header selecting a compile-time external link host")
  if(TELAR_GUI_LINK_HOST_HEADER)
    get_filename_component(gui_link_host_header "${TELAR_GUI_LINK_HOST_HEADER}" ABSOLUTE)
    if(NOT EXISTS "${gui_link_host_header}")
      message(FATAL_ERROR "TELAR_GUI_LINK_HOST_HEADER does not exist: ${gui_link_host_header}")
    endif()

    # The header is included where the link host is chosen, not before every source: a module
    # unit must start with its module declaration.
    target_compile_definitions(gui-quick-modules PUBLIC TELAR_GUI_CUSTOM_LINK_HOST=1 "TELAR_GUI_LINK_HOST_HEADER=\"${gui_link_host_header}\"")
  endif()

  add_custom_target(gui-editor-ui
    COMMAND Python3::Interpreter "${CMAKE_CURRENT_SOURCE_DIR}/tools/create_editor_database.py" --build-dir "${CMAKE_BINARY_DIR}"
    DEPENDS tools/create_editor_database.py
    VERBATIM)
  add_dependencies(gui-editor gui-editor-ui)
  # Run by hand by tools/check_notification_desktop.py, so a tree configured without
  # tests builds it too.
  telar_add_test(gui-host-effects-smoke QT PROBE SOURCES tools/host_effects_smoke.cpp
    LIBRARIES gui-foundation-model gui-foundation-agents gui-foundation-core gui-foundation-text
      gui-features-history gui-platform gui-application deps::ghostty_vt
      Qt6::Core Qt6::Gui)

  # The targets Qt's helpers add for shaders, QML and resources compile generated C++ that
  # imports no module, so none of them is scanned. ON after each is the project's default, which
  # cmake/TelarBuild.cmake sets.
  set(CMAKE_CXX_SCAN_FOR_MODULES OFF)
  qt_add_shaders(gui-quick-qml gui-curve-shaders
    PREFIX "/telar/shaders"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/ui/kit/scene/shaders"
    BATCHABLE
    FILES ui/kit/scene/shaders/alpha_mask.vert ui/kit/scene/shaders/alpha_mask.frag ui/kit/scene/shaders/nearest_alpha_mask.frag ui/kit/scene/shaders/filtered_alpha_mask.frag ui/kit/scene/shaders/tab_caption.frag)

  qt_add_shaders(gui-quick-qml gui-shape-shaders
    PREFIX "/telar/shaders"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/ui/kit/scene/shaders"
    BATCHABLE
    PERTARGETCOMPILE
    FILES ui/kit/scene/shaders/rounded_rectangle.vert ui/kit/scene/shaders/rounded_rectangle.frag)

  qt_add_shaders(gui-quick-qml gui-straight-mask-shaders
    PREFIX "/telar/shaders"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/ui/kit/scene/shaders"
    BATCHABLE
    DEFINES TELAR_STRAIGHT_ALPHA=1
    OUTPUTS straight/alpha_mask.frag.qsb straight/nearest_alpha_mask.frag.qsb straight/filtered_alpha_mask.frag.qsb
    FILES ui/kit/scene/shaders/alpha_mask.frag ui/kit/scene/shaders/nearest_alpha_mask.frag ui/kit/scene/shaders/filtered_alpha_mask.frag)
  set(CMAKE_CXX_SCAN_FOR_MODULES ON)

  # Each folder of ui/ adds its sources and hands its QML files up (telar_add_qml_sources).
  add_subdirectory(ui)
  get_target_property(gui_quick_qml_files gui-quick TELAR_QML_FILES)
  # Debug builds skip QML AOT compilation (qmlcachegen) and load the bundled QML directly from
  # resources; Release and RelWithDebInfo keep full AOT compilation, batched via gui-quick-qml's
  # unity build.
  set(gui_quick_qml_cachegen)
  if(CMAKE_BUILD_TYPE STREQUAL "Debug")
    set(gui_quick_qml_cachegen NO_CACHEGEN)
  endif()
  set(CMAKE_CXX_SCAN_FOR_MODULES OFF)
  qt_add_qml_module(gui-quick-qml
    URI Telar.Gui
    VERSION 1.0
    OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/Telar/Gui"
    NO_GENERATE_QMLTYPES
    NO_PLUGIN
    ${gui_quick_qml_cachegen}
    TYPEINFO gui-quick.qmltypes
    QML_FILES ${gui_quick_qml_files})
  set(CMAKE_CXX_SCAN_FOR_MODULES ON)

  set_target_properties(gui-quick-qml PROPERTIES
    QT_QML_IMPORT_SCANNER_EXTRA_ROOT_PATHS "${TELAR_PROCESS_QML_DIR}"
    QT_QML_IMPORT_PATH "${TELAR_PROCESS_BINARY_DIR}")
  qt_import_qml_plugins(gui-quick-qml)

  telar_add_qt_moc(gui-quick-moc
    MODULES_TARGET gui-quick-modules
    SOURCES ${gui_quick_interfaces}
    QML_URI Telar.Gui
    QML_MAJOR 1
    QML_MINOR 0
    QML_OUTPUT_DIR "${CMAKE_CURRENT_BINARY_DIR}/Telar/Gui"
    QML_TYPEINFO gui-quick.qmltypes)
  # Only Release/RelWithDebInfo run qmlcachegen, which reads gui-quick.qmltypes; in Debug
  # (NO_CACHEGEN), gui-quick-qml compiles shaders, fonts, icons and raw QML at t=0.
  if(NOT CMAKE_BUILD_TYPE STREQUAL "Debug")
    add_dependencies(gui-quick-qml gui-quick-moc_telar_qmltypes)
  endif()

  add_library(gui-quick-init OBJECT qt/gui_quick_init.cpp)
  target_link_libraries(gui-quick-init PRIVATE Qt6::Core)
  if(CMAKE_BUILD_TYPE STREQUAL "Debug")
    target_compile_definitions(gui-quick-init PRIVATE TELAR_QML_NO_CACHEGEN=1)
  endif()
  set_target_properties(gui-quick-init PROPERTIES POSITION_INDEPENDENT_CODE ON CXX_SCAN_FOR_MODULES OFF)
  add_library(gui-quickplugin INTERFACE)
  target_sources(gui-quickplugin INTERFACE $<TARGET_OBJECTS:gui-quick-init>)
  target_link_libraries(gui-quickplugin INTERFACE gui-quick gui-quick-moc gui-quick-qml)

  qt_add_executable(telar-gui main.cpp)
  set_target_properties(telar-gui PROPERTIES
    POSITION_INDEPENDENT_CODE ON
    QT_QML_MODULE_NO_IMPORT_SCAN TRUE)
  if(APPLE)
    target_link_options(telar-gui PRIVATE -Wl,-headerpad_max_install_names)
    add_executable(telar-gui-launcher tools/macos_launcher.cpp foundation/system/system-login_shell.cpp)
    target_link_libraries(telar-gui-launcher PRIVATE gui-foundation-system)
    target_compile_options(telar-gui-launcher PRIVATE -Wall -Wextra -Werror)
    target_link_options(telar-gui-launcher PRIVATE -Wl,-headerpad_max_install_names)
    set_target_properties(telar-gui-launcher PROPERTIES AUTOMOC OFF AUTOUIC OFF AUTORCC OFF)
    add_dependencies(telar-gui telar-gui-launcher)
  endif()
  target_link_libraries(telar-gui PRIVATE ${gui_quick_module_targets} gui-quick gui-quickplugin)
  add_dependencies(telar-gui telar-gui-command)
  # Run by hand by tools/measure_startup.py, in Release too, so a tree configured
  # without tests builds it.
  telar_add_test(gui-startup-probe QT PROBE SOURCES tools/startup_probe.cpp LIBRARIES ${gui_quick_module_targets} gui-quick gui-quickplugin)
  # Shows a QML file of the ignored playground/ and shows it again when it changes.
  telar_add_test(gui-playground QT PROBE SOURCES tools/playground.cpp LIBRARIES ${gui_quick_module_targets} gui-quick gui-quickplugin)

  set(CMAKE_CXX_SCAN_FOR_MODULES OFF)
  set(gui_font_directory "${TELAR_ROOT}/assets")
  qt_add_resources(gui-quick-qml gui-fonts
    PREFIX "/telar/fonts"
    BASE "${gui_font_directory}"
    FILES "${gui_font_directory}/JetBrainsMono-Regular.ttf" "${gui_font_directory}/SymbolsNerdFontMono-Regular.ttf" "${gui_font_directory}/IBMPlexSans-Regular.ttf" "${gui_font_directory}/IBMPlexSans-SemiBold.ttf" "${gui_font_directory}/TelarForma-Regular.ttf" "${gui_font_directory}/provider-symbols-384x64.rgba" "${gui_font_directory}/telar-mark-mono.svg" "${gui_font_directory}/telar-mark.svg" "${gui_font_directory}/telar-mark-shade.svg" "${gui_font_directory}/telar-mark-vesper.svg" "${gui_font_directory}/telar-mark-catppuccin.svg" "${gui_font_directory}/telar-mark-tokyo-night.svg" "${gui_font_directory}/telar-mark-pierre-dark.svg" "${gui_font_directory}/telar-mark-pierre-dark-soft.svg" "${gui_font_directory}/telar-mark-kanagawa.svg" "${gui_font_directory}/telar-mark-kanagawa-dragon.svg" "${gui_font_directory}/telar-mark-terminal.svg" "${gui_font_directory}/telar-mark-cybervenom.svg" "${gui_font_directory}/telar-mark-zenburn.svg" "${gui_font_directory}/telar-mark-gruvbox.svg" "${gui_font_directory}/telar-mark-gruvbox-hard.svg" "${gui_font_directory}/telar-mark-dracula.svg" "${gui_font_directory}/telar-mark-transylvania.svg" "${gui_font_directory}/telar-mark-transylvania-vela.svg" "${gui_font_directory}/telar-mark-transylvania-sangre.svg" "${gui_font_directory}/telar-mark-transylvania-conde.svg" "${gui_font_directory}/telar-mark-transylvania-frank.svg")

  # Lucide line icons (ISC), which the mark item tints.
  set(gui_icon_directory "${TELAR_ROOT}/assets/icons")
  qt_add_resources(gui-quick-qml gui-icons
    PREFIX "/telar/icons"
    BASE "${gui_icon_directory}"
    FILES "${gui_icon_directory}/bot.svg" "${gui_icon_directory}/check.svg" "${gui_icon_directory}/chevron-down.svg" "${gui_icon_directory}/chevron-right.svg" "${gui_icon_directory}/git-branch.svg" "${gui_icon_directory}/plus.svg" "${gui_icon_directory}/search.svg" "${gui_icon_directory}/server.svg" "${gui_icon_directory}/square-terminal.svg")
  set(CMAKE_CXX_SCAN_FOR_MODULES ON)

  add_dependencies(gui-editor gui-quick gui-quick-moc gui-quick-qml)

  telar_verify_qt_packages()
  install(TARGETS telar-gui BUNDLE DESTINATION . RUNTIME DESTINATION bin)
  install(TARGETS telar-gui-command RUNTIME DESTINATION bin)
  install(FILES licenses/cell-glyphs.txt DESTINATION share/licenses/telar-gui)
  install(FILES licenses/ghostty-vt.txt DESTINATION share/licenses/telar-gui)
  install(FILES "${TELAR_ROOT}/assets/icons/LICENSE" DESTINATION share/licenses/telar-gui RENAME lucide.txt)
  install(FILES "${gui_font_directory}/JetBrainsMono-OFL.txt" "${gui_font_directory}/TelarForma-OFL.txt" DESTINATION share/licenses/telar-gui)
endif()

if(BUILD_TESTING)
  add_subdirectory(tests)
endif()

# The quality checks cover the GUI's libraries and programs; the tests register themselves.
telar_register_checks(gui-posix CHECKS ${TELAR_CHECKS})
if(TELAR_GUI_NATIVE)
  telar_register_checks(gui-fonts-native gui-surface-command gui-machine-profiles-modules gui-machine-profiles
    gui-platform-native gui-keyboard gui-clipboard-images-modules gui-clipboard-images
    gui-quick-modules gui-quick telar-gui CHECKS ${TELAR_CHECKS})
  if(APPLE)
    telar_register_checks(telar-gui-launcher CHECKS ${TELAR_CHECKS})
  endif()
endif()

# Probes and smoke tools run by hand or by tools/ scripts, never by CTest: building them on
# every test run costs a full module compile each. `cmake --build out --target gui-probes`
# builds the ones this platform and configuration define.
telar_add_probes(gui-probes)
