# The test programs, probes and test libraries of the GUI. The tests of the domains and of
# the libraries below Qt build without Qt's code generators, which qt_standard_project_setup
# turns on for the GUI. The probes and tools under tools/ are also checked for lifetimes.
set(CMAKE_AUTOMOC OFF)
set(CMAKE_AUTOUIC OFF)

# Shared test fixtures are module interfaces. They link the domains they import, whose
# -ffp-contract=off they inherit like every other GUI importer.
telar_add_test(gui-test-assertions STATIC SOURCES assertions/assertions.cppm assertions/assertions.cpp LIBRARIES telar::base)

set(gui_test_fixtures
  activity_fixture/activity_fixture.cppm
  agent_fixture/agent_fixture.cppm
  allocation_gate/allocation_gate.cppm
  erasure_allocator/erasure_allocator.cppm
  json_fixture/json_fixture.cppm
  metrics_fixture/metrics_fixture.cppm
  plugin_catalog_cases/plugin_catalog_cases.cppm
  plugin_effect_cases/plugin_effect_cases.cppm)
telar_add_test(gui-test-fixtures STATIC SOURCES ${gui_test_fixtures} LIBRARIES gui-foundation-actions gui-foundation-core gui-foundation-system gui-foundation-fonts gui-platform gui-application gui-features-plugins)

telar_add_test(gui-display-metrics-test SOURCES display_metrics_test.cpp LIBRARIES gui-test-assertions gui-foundation-core gui-features-activity gui-features-workbench gui-features-window
  TEST gui-display-metrics LABELS gui.features.window)
target_compile_options(gui-display-metrics-test PRIVATE -ffp-contract=off)

telar_add_test(gui-glyph-ink-probe PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/glyph_ink_probe.cpp LIBRARIES gui-foundation-core gui-foundation-fonts)
# What a key and a page drawn cost the explorer, without a window or a runtime.
telar_add_test(gui-explorer-bench PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/explorer_bench.cpp LIBRARIES gui-features-explorer)

telar_add_test(gui-suggestion-state-test SOURCES suggestion_state_test.cpp LIBRARIES gui-test-assertions gui-foundation-keys gui-foundation-model gui-foundation-forms gui-foundation-core gui-foundation-terminal gui-features-palette deps::ghostty_vt
  TEST gui-suggestion-state LABELS gui.features.palette)

telar_add_test(gui-machine-runtime-location-test SOURCES machine_runtime_location_test.cpp LIBRARIES gui-test-assertions gui-platform gui-features-machines gui-foundation-system
  TEST gui-machine-runtime-location LABELS gui.features.machines)

telar_add_test(gui-machine-profile-file-test SOURCES machine_profile_file_test.cpp LIBRARIES gui-test-assertions gui-posix Threads::Threads gui-platform gui-features-machines gui-foundation-system
  TEST gui-machine-profile-file LABELS gui.features.machines TIMEOUT 30)

telar_add_test(gui-bindings-test SOURCES input_test.cpp LIBRARIES gui-foundation-actions gui-foundation-keys gui-features-history gui-features-bindings gui-features-machines
  TEST gui-bindings LABELS gui.features.bindings TIMEOUT 30)

if(TELAR_GUI_NATIVE)
  telar_add_test(gui-font-coverage-probe PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/font_coverage_probe.cpp LIBRARIES gui-foundation-core gui-foundation-fonts gui-fonts-native)

  find_package(Qt6 ${TELAR_QT_VERSION} EXACT REQUIRED COMPONENTS Test
    PATHS "${TELAR_GUI_QT_PREFIX}/lib/cmake/Qt6" NO_DEFAULT_PATH)

  if(APPLE)
    telar_add_test(gui-test-window-activation STATIC SOURCES platform/macos/window_activation.mm platform/window_hiding.cpp
      LIBRARIES Qt6::Gui PRIVATE Qt6::GuiPrivate "-framework AppKit" telar::build_flags)
    if(TELAR_GUI_HAS_OBJC_CLASS_STUB_CONTROL)
      target_compile_options(gui-test-window-activation PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fno-objc-msgsend-class-selector-stubs>")
    endif()
  else()
    telar_add_test(gui-test-window-activation STATIC SOURCES platform/window_activation.cpp platform/window_hiding.cpp
      LIBRARIES Qt6::Gui PRIVATE Qt6::GuiPrivate telar::build_flags)
  endif()

  # Shared Qt test fixtures as C++23 modules (used only by native GUI tests).
  set(gui_qt_test_fixtures
    agent_report_fixture/agent_report_fixture.cppm
    agent_report_fixture/agent_report_fixture.cpp
    appearance_fixture/appearance_fixture.cppm
    clipboard_fixture/clipboard_fixture.cppm
    frame_fixture/frame_fixture.cppm
    frame_pacing_fixture/frame_pacing_fixture.cppm
    gui_wait/gui_wait.cppm
    history_card_wait_trace/history_card_wait_trace.cppm
    history_presentation_fixture/history_presentation_fixture.cppm
    qml_fixture/qml_fixture.cppm
    qt_case/qt_case.cppm
    screen_fixture/screen_fixture.cppm
    shape_atlas/shape_atlas.cppm
    shots_fixture/shots_fixture.cppm
    terminal_cursor_fixture/terminal_cursor_fixture.cppm
    wire_runtime/wire_runtime.cppm)
  if(APPLE)
    list(APPEND gui_qt_test_fixtures promised_file/promised_file.cppm promised_file/promised_file.cpp)
  endif()
  telar_add_test(gui-qt-test-fixtures STATIC SOURCES ${gui_qt_test_fixtures}
    LIBRARIES gui-qt gui-qt-testing gui-quick-modules gui-test-window-activation telar::testing telar::client gui-foundation-terminal gui-foundation-system gui-foundation-model gui-features-window gui-application)
  target_include_directories(gui-qt-test-fixtures PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

  # Controlled awake clock overrides AwakeClock::nowNanoseconds(); link only into tests that step time.
  telar_add_test(gui-controlled-awake-clock STATIC SOURCES controlled_awake_clock/controlled_awake_clock.cppm controlled_awake_clock/controlled_awake_clock.cpp
    LIBRARIES gui-foundation-system)

  if(APPLE)
    telar_add_test(gui-native-window-update-test SOURCES native_window_update_test.cpp LIBRARIES gui-test-assertions gui-foundation-core gui-foundation-system gui-platform-native gui-qt-test-fixtures Qt6::Quick Qt6::GuiPrivate gui-platform gui-application
      TEST gui-native-window-update LABELS gui.platform ENVIRONMENT QT_QPA_PLATFORM=cocoa TIMEOUT 30)
  elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    telar_add_test(gui-clipboard-wayland-provider QT NO_TEST SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/clipboard_wayland_provider.cpp LIBRARIES Qt6::Quick)
    telar_add_test(gui-clipboard-wayland-probe QT NO_TEST SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/clipboard_wayland_probe.cpp LIBRARIES gui-foundation-core gui-platform gui-application gui-clipboard-images Qt6::Quick gui-features-machines)
    target_include_directories(gui-clipboard-wayland-probe PRIVATE "${TELAR_PROCESS_SOURCE_DIR}")
    set_target_properties(gui-clipboard-wayland-provider gui-clipboard-wayland-probe PROPERTIES QT_QML_MODULE_NO_IMPORT_SCAN TRUE)
  endif()
  telar_add_test(gui-attachment-preview-test SOURCES attachment_preview_test.cpp LIBRARIES gui-test-assertions gui-clipboard-images gui-foundation-core gui-features-terminal-attachments gui-features-terminal-graphics gui-application telar::base Qt6::Gui
    TEST gui-attachment-preview LABELS gui.ui TIMEOUT 30)
  target_include_directories(gui-attachment-preview-test PRIVATE "${TELAR_PROCESS_SOURCE_DIR}")
  telar_add_test(gui-qt-dependency COMMAND Python3::Interpreter "${TELAR_PROCESS_SOURCE_DIR}/tools/test_qt_dependency.py"
    LABELS gui.platform ENVIRONMENT "TELAR_GUI_QT_CACHE=${CMAKE_BINARY_DIR}/CMakeCache.txt" TIMEOUT 30)
  # The main of the Qt programs telar_add_tests(... QT MAIN gui-testing-main) builds: their
  # cases run inside one QGuiApplication.
  add_library(gui-testing-main STATIC testing_main.cpp)
  target_link_libraries(gui-testing-main PUBLIC telar::testing Qt6::Gui)

  # The tests of src/gui/platform, declared here where Qt is found: its macOS cases drive
  # AppKit and Qt windows, on the window server and one at a time. The Objective-C++ cases
  # register through objc_case.hpp, as an Objective-C++ unit cannot import telar.testing.
  set(gui_platform_native "")
  if(APPLE)
    set(gui_platform_native ENVIRONMENT QT_QPA_PLATFORM=cocoa RUN_SERIAL)
  endif()
  telar_add_tests(gui-platform-tests LABEL gui.platform DIRECTORY ../platform/tests QT MAIN gui-testing-main
    LINK telar::gui::platform gui-platform-native gui-posix gui-test-fixtures Qt6::Quick
    SOURCES ../platform/tests/clipboard_pipe_status/clipboard_pipe_status.c
    MACOS_SOURCES objc_case.cpp ../qt/platform/tests/macos/file_drag_test.cpp platform/macos/native_scroll_input_test.cpp ../platform/tests/macos/scroll_fixture.mm ../platform/tests/macos/pasteboard_fixture.mm ../platform/tests/macos/file_drag_verifier.mm
    ${gui_platform_native} TIMEOUT 30)
  target_include_directories(gui-platform-tests PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  if(TELAR_GUI_HAS_OBJC_CLASS_STUB_CONTROL)
    target_compile_options(gui-platform-tests PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fno-objc-msgsend-class-selector-stubs>")
  endif()
  if(TELAR_SANITIZERS)
    target_compile_options(gui-platform-tests PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fsanitize=address,undefined;-fno-omit-frame-pointer>")
  endif()

  # The tests of src/gui/ui live beside the folders they check, one program per tree. They
  # are declared here, where Qt is found, and see the shared fixtures of this folder.
  telar_add_tests(gui-ui-design-tests LABEL gui.ui.design DIRECTORY ../ui/design RECURSE QT MAIN gui-testing-main
    LINK gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation TIMEOUT 30)
  telar_add_qt_test_moc(gui-ui-design-tests)
  target_include_directories(gui-ui-design-tests PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  qt_add_resources(gui-ui-design-tests gui-icon-fixtures
    PREFIX "/telar/test-icons"
    BASE "${TELAR_PROCESS_SOURCE_DIR}/ui/design/controls/tests/fixtures/icons"
    FILES "${TELAR_PROCESS_SOURCE_DIR}/ui/design/controls/tests/fixtures/icons/folder-small.png"
          "${TELAR_PROCESS_SOURCE_DIR}/ui/design/controls/tests/fixtures/icons/unknown-status.png")
  qt_add_resources(gui-ui-design-tests gui-shape-fixtures
    PREFIX "/telar/test-shapes"
    BASE "${TELAR_PROCESS_SOURCE_DIR}/ui/design/controls/tests/fixtures/shapes"
    FILES "${TELAR_PROCESS_SOURCE_DIR}/ui/design/controls/tests/fixtures/shapes/cases.json"
          "${TELAR_PROCESS_SOURCE_DIR}/ui/design/controls/tests/fixtures/shapes/rounded-rectangles.png")
  telar_add_tests(gui-ui-app-tests LABEL gui.ui.app DIRECTORY ../ui/app RECURSE QT MAIN gui-testing-main
    LINK gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation gui-test-fixtures TIMEOUT 30)
  telar_add_qt_test_moc(gui-ui-app-tests)
  target_include_directories(gui-ui-app-tests PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  # native_pointer_events observes Qt's private window system interface, and on macOS
  # optical_text compares against the CoreText rasterizer of platform/macos.
  # surface_command drives gui-surface-command, whose telar-gui-command lands beside the program.
  telar_add_tests(gui-ui-kit-tests LABEL gui.ui.kit DIRECTORY ../ui/kit RECURSE QT MAIN gui-testing-main
    LINK gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing Qt6::GuiPrivate gui-surface-command TIMEOUT 30)
  telar_add_qt_test_moc(gui-ui-kit-tests)
  target_include_directories(gui-ui-kit-tests PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  if(APPLE)
    target_include_directories(gui-ui-kit-tests PRIVATE "${TELAR_PROCESS_SOURCE_DIR}/platform/macos")
  endif()
  qt_add_resources(gui-ui-kit-tests gui-font-fixtures
    PREFIX "/telar/test-fonts"
    BASE "${TELAR_PROCESS_SOURCE_DIR}/ui/kit/fonts/tests/fixtures"
    FILES "${TELAR_PROCESS_SOURCE_DIR}/ui/kit/fonts/tests/fixtures/metrics-variable.ttf"
          "${TELAR_PROCESS_SOURCE_DIR}/ui/kit/fonts/tests/fixtures/metrics-collection.ttc"
          "${TELAR_PROCESS_SOURCE_DIR}/ui/kit/fonts/tests/fixtures/metrics-wide-glyph.ttf")
  # Package inspection hashes contents with OpenSSL; the GUI itself does not link it.
  include("${TELAR_ROOT}/cmake/openssl.cmake")
  telar_add_test(gui-plugin-packages-test SOURCES plugin_packages_test.cpp LIBRARIES gui-quick-modules gui-posix Qt6::Core OpenSSL::Crypto gui-test-fixtures
    TEST gui-plugin-packages LABELS gui.ui TIMEOUT 30)
  telar_add_test(gui-gateway-runtime-fixture NO_TEST SOURCES gateway_runtime_fixture.cpp LIBRARIES gui-foundation-core)
  telar_add_test(gui-remote-connection-test QT SOURCES remote_connection_test.cpp LIBRARIES gui-quick gui-quickplugin gui-foundation-system gui-posix Qt6::Concurrent Qt6::Network telar::gui::qt::testing gui-platform gui-features-machines gui-application
    TEST gui-remote-connection LABELS gui.ui TIMEOUT 30)
  telar_add_qt_test_moc(gui-remote-connection-test)
  target_include_directories(gui-remote-connection-test PRIVATE "${TELAR_PROCESS_SOURCE_DIR}")
  add_dependencies(gui-remote-connection-test gui-gateway-runtime-fixture)
  telar_add_test(gui-remote-bridge-test QT SOURCES remote_bridge_test.cpp LIBRARIES gui-quick gui-quickplugin gui-foundation-system gui-posix Qt6::Concurrent Qt6::Network telar::gui::qt::testing gui-platform gui-features-machines gui-application
    TEST gui-remote-bridge LABELS gui.ui TIMEOUT 30)
  telar_add_qt_test_moc(gui-remote-bridge-test)
  target_include_directories(gui-remote-bridge-test PRIVATE "${TELAR_PROCESS_SOURCE_DIR}")
  telar_add_test(gui-machine-profile-window-test QT SOURCES machine_profile_window_test.cpp LIBRARIES gui-test-assertions gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing
    TEST gui-machine-profile-window LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-machine-profile-window-test)
  add_dependencies(gui-machine-profile-window-test gui-gateway-runtime-fixture)
  telar_add_test(gui-machine-window-test QT SOURCES machine_window_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-fixtures
    TEST gui-machine-window LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-machine-window-test)
  if(APPLE)
    target_sources(gui-machine-window-test PRIVATE platform/macos/private_clipboard.mm platform/macos/promised_file.mm)
    target_include_directories(gui-machine-window-test PRIVATE "${TELAR_PROCESS_SOURCE_DIR}")
    target_include_directories(gui-machine-window-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_options(gui-machine-window-test PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
    if(TELAR_GUI_HAS_OBJC_CLASS_STUB_CONTROL)
      target_compile_options(gui-machine-window-test PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fno-objc-msgsend-class-selector-stubs>")
    endif()
    if(TELAR_SANITIZERS)
      target_compile_options(gui-machine-window-test PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fsanitize=address,undefined;-fno-omit-frame-pointer>")
    endif()
  endif()

  telar_add_test(gui-prompt-window-test QT SOURCES prompt_window_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-fixtures
    TEST gui-prompt-window LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-prompt-window-test)
  target_include_directories(gui-prompt-window-test PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  telar_add_test(gui-machine-profiles-source-test QT SOURCES machine_profiles_source_test.cpp LIBRARIES gui-test-assertions gui-foundation-system gui-machine-profiles telar::gui::qt::testing gui-platform gui-features-machines
    TEST gui-machine-profiles-source LABELS gui.ui TIMEOUT 30)
  telar_add_qt_test_moc(gui-machine-profiles-source-test)
  add_dependencies(gui-machine-profiles-source-test gui-gateway-runtime-fixture)
  telar_add_test(gui-window-frame-pacer-test QT SOURCES window_frame_pacer_test.cpp LIBRARIES gui-foundation-core gui-foundation-system gui-platform gui-application gui-qt-test-fixtures Qt6::Quick telar::gui::qt::testing
    TEST gui-window-frame-pacer LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-window-frame-pacer-test)

  telar_add_test(gui-text-scene-probe QT PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/text_scene_probe.cpp LIBRARIES gui-quick gui-quickplugin)
  telar_add_test(gui-terminal-scene-probe QT PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/terminal_scene_probe.cpp LIBRARIES gui-quick gui-quickplugin)
  telar_add_test(gui-status-bar-test QT SOURCES status_bar_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-fixtures
    TEST gui-status-bar LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-status-bar-test)
  telar_add_test(gui-mode-bar-test QT SOURCES mode_bar_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing
    TEST gui-mode-bar LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-mode-bar-test)
  telar_add_test(gui-tab-activity-scene-test QT SOURCES tab_activity_scene_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing
    TEST gui-tab-activity-scene LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-tab-activity-scene-test)
  qt_add_resources(gui-tab-activity-scene-test gui-progress-fixtures
    PREFIX "/telar/test-tab-activity"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/fixtures/tab-activity"
    FILES fixtures/tab-activity/cases.json fixtures/tab-activity/atlas.png)
  target_compile_options(gui-tab-activity-scene-test PRIVATE -ffp-contract=off)
  telar_add_test(gui-graphics-retention-scene-test QT SOURCES graphics_retention_scene_test.cpp LIBRARIES gui-test-assertions gui-quick gui-quickplugin telar::gui::qt::testing
    TEST gui-graphics-retention-scene LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-graphics-retention-scene-test)
  telar_add_test(gui-graphics-recovery-scene-test QT SOURCES graphics_recovery_scene_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures gui-controlled-awake-clock telar::gui::qt::testing
    TEST gui-graphics-recovery-scene LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-graphics-recovery-scene-test)
  telar_add_test(gui-pane-attention-test QT SOURCES pane_attention_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures gui-controlled-awake-clock telar::gui::qt::testing
    TEST gui-pane-attention LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-pane-attention-test)
  qt_add_resources(gui-pane-attention-test gui-pane-attention-fixtures
    PREFIX "/telar/test-pane-attention"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/fixtures/pane-attention"
    FILES fixtures/pane-attention/cases.json fixtures/pane-attention/alpha-0.png fixtures/pane-attention/alpha-90000000.png fixtures/pane-attention/alpha-180000000.png fixtures/pane-attention/alpha-360000000.png)
  target_compile_options(gui-pane-attention-test PRIVATE -ffp-contract=off)
  telar_add_test(gui-notification-overlay-test QT SOURCES notification_overlay_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation
    TEST gui-notification-overlay LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-notification-overlay-test)
  telar_add_test(gui-chrome-test QT SOURCES chrome_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing
    TEST gui-chrome LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-chrome-test)
  telar_add_test(gui-pane-header-test QT SOURCES pane_header_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing
    TEST gui-pane-header LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-pane-header-test)
  telar_add_test(gui-agent-timeline-test QT SOURCES agent_timeline_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-fixtures
    TEST gui-agent-timeline LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-agent-timeline-test)
  telar_add_test(gui-agent-card-test QT SOURCES agent_card_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing
    TEST gui-agent-card LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-agent-card-test)
  telar_add_test(gui-task-card-test QT SOURCES task_card_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-fixtures
    TEST gui-task-card LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-task-card-test)
  telar_add_test(gui-configuration-source-test QT SOURCES configuration_source_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-fixtures
    TEST gui-configuration-source LABELS gui.ui ENVIRONMENT QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-configuration-source-test)
  telar_add_test(gui-separators-probe QT PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/separators_probe.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures gui-test-fixtures)
  telar_add_test(gui-plugin-worker-test QT SOURCES plugin_worker_test.cpp LIBRARIES gui-quick gui-quickplugin gui-foundation-actions gui-posix Qt6::Concurrent telar::gui::qt::testing gui-features-plugins gui-application
    TEST gui-plugin-worker LABELS gui.ui TIMEOUT 30)
  telar_add_qt_test_moc(gui-plugin-worker-test)
  target_include_directories(gui-plugin-worker-test PRIVATE "${TELAR_PROCESS_SOURCE_DIR}")
  telar_add_test(gui-pick-controller-test SOURCES pick_controller_test.cpp LIBRARIES gui-quick gui-features-machines gui-features-components gui-surface-command gui-application
    TEST gui-pick-controller LABELS gui.ui TIMEOUT 30)
  telar_add_test(gui-scene-test QT SOURCES scene_test.cpp LIBRARIES gui-quick gui-quickplugin telar::gui::qt::testing
    TEST gui-scene LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 60)
  telar_add_qt_test_moc(gui-scene-test)
  telar_add_test(gui-history-controls-test QT SOURCES history_controls_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation
    TEST gui-history-controls LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-history-controls-test)
  telar_add_test(gui-pane-motion-test QT SOURCES pane_motion_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation
    TEST gui-pane-motion LABELS gui.ui ENVIRONMENT QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 30)
  telar_add_qt_test_moc(gui-pane-motion-test)
  target_compile_options(gui-pane-motion-test PRIVATE -ffp-contract=off)
  telar_add_test(gui-animation-cadence-tools COMMAND Python3::Interpreter "${TELAR_PROCESS_SOURCE_DIR}/tools/test_animation_cadence.py"
    LABELS gui.ui TIMEOUT 10)
  telar_add_test(gui-startup-tools COMMAND Python3::Interpreter "${TELAR_PROCESS_SOURCE_DIR}/tools/test_measure_startup.py"
    LABELS gui.ui TIMEOUT 30)
  if(APPLE)
    telar_add_test(gui-animation-probe QT PROBE SOURCES ${TELAR_PROCESS_SOURCE_DIR}/tools/animation_probe.cpp ${TELAR_PROCESS_SOURCE_DIR}/tools/animation_presentation.mm LIBRARIES gui-quick gui-quickplugin gui-test-window-activation "-framework Metal" "-framework QuartzCore")
    target_include_directories(gui-animation-probe PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_options(gui-animation-probe PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
    if(TELAR_GUI_HAS_OBJC_CLASS_STUB_CONTROL)
      target_compile_options(gui-animation-probe PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fno-objc-msgsend-class-selector-stubs>")
    endif()
  endif()
  telar_add_test(gui-quick-test QT NO_TEST SOURCES quick_test.cpp LIBRARIES gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation gui-test-fixtures)
  telar_add_qt_test_moc(gui-quick-test)
  target_compile_definitions(gui-quick-test PRIVATE TELAR_REVIEW_FIXTURE="${CMAKE_SOURCE_DIR}/src/runtime/resources/review/tools/review-fixture.sh")
  qt_add_resources(gui-quick-test gui-machine-wizard-fixtures
    PREFIX "/telar/machine-wizard"
    BASE "${CMAKE_CURRENT_SOURCE_DIR}/fixtures/machine-wizard"
    FILES "${CMAKE_CURRENT_SOURCE_DIR}/fixtures/machine-wizard/telar")
  set(TELAR_GUI_TEST_RUNTIME "" CACHE FILEPATH "Runtime executable for native GUI integration tests")
  # The cases of ui/app that drive a real runtime: the program always builds, and its
  # cases register when TELAR_GUI_TEST_RUNTIME names the runtime.
  set(gui_runtime_tests NO_TEST)
  if(TELAR_GUI_TEST_RUNTIME)
    set(gui_runtime_tests ENVIRONMENT "TELAR_GUI_TEST_RUNTIME=${TELAR_GUI_TEST_RUNTIME}")
  endif()
  telar_add_tests(gui-ui-app-runtime-tests LABEL gui.ui.app DIRECTORY ../ui/app/tests/runtime QT MAIN gui-testing-main
    LINK gui-quick gui-quickplugin gui-qt-test-fixtures telar::gui::qt::testing gui-test-window-activation
    ${gui_runtime_tests} TIMEOUT 90)
  telar_add_qt_test_moc(gui-ui-app-runtime-tests)
  target_include_directories(gui-ui-app-runtime-tests PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
  target_compile_definitions(gui-ui-app-runtime-tests PRIVATE
    TELAR_GUI_TEST_PYTHON="${Python3_EXECUTABLE}"
    TELAR_GUI_SUGGESTION_FIXTURE="${TELAR_PROCESS_SOURCE_DIR}/ui/app/tests/runtime/suggestion_engine_fixture.py")
  if(TELAR_GUI_TEST_RUNTIME)
    get_filename_component(gui_test_runtime_directory "${TELAR_GUI_TEST_RUNTIME}" DIRECTORY)
    telar_add_test(gui-prompt-typing COMMAND gui-prompt-window-test ARGS typesMultilineLoop
      LABELS gui.ui ENVIRONMENT "TELAR_GUI_TEST_RUNTIME=${TELAR_GUI_TEST_RUNTIME}" "PATH=${gui_test_runtime_directory}:$ENV{PATH}" QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 60)
    # The whole program takes about 130 s on a busy laptop: twice that before it counts as hung.
    telar_add_test(gui-quick COMMAND gui-quick-test
      LABELS gui.ui ENVIRONMENT "TELAR_GUI_TEST_RUNTIME=${TELAR_GUI_TEST_RUNTIME}" "PATH=${gui_test_runtime_directory}:$ENV{PATH}" QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 260)
    # The cases of the explorer, which the program skips unless they are named: the whole
    # program runs close to its time, so they have a test of their own. The one with an editor
    # needs a Neovim.
    telar_add_test(gui-quick-explorer COMMAND gui-quick-test ARGS explorerListsAndChangesFiles editorAndExplorerKnowOfEachOther reviewCardMarkdown reviewFromAgentCard
      LABELS gui.ui ENVIRONMENT "TELAR_GUI_TEST_RUNTIME=${TELAR_GUI_TEST_RUNTIME}" "PATH=${gui_test_runtime_directory}:$ENV{PATH}" QT_QUICK_BACKEND=software QT_QPA_PLATFORM=offscreen TIMEOUT 90)
  endif()
endif()
