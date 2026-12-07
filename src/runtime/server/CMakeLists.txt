telar_add_domain(runtime server
  EXCLUDE config
  SOURCES
    runtime/runtime.cpp
    server/server.cpp
    telemetry/telemetry.cpp
    workers/workers.cpp
  DEPS diagnostics transport dispatch server/config host traffic/proxy/client_configuration workers resources/completion/suggestions terminal/shell_integration resources/completion/shell_words workspaces nvim terminal history agents traffic/tap agents/observation state/memory resources/monitor resources/limits resources/clipboard resources/clients resources/history resources/panes resources/files resources/worktrees resources/completion resources/search resources/editor resources/agents resources/workspaces resources/review dispatch/entry_table traffic/exchange_capture traffic/redirect state/disk
       traffic traffic/proxy plugins)

if(BUILD_TESTING)
  # A case that drives a runtime host ends within the timeout even if a process it started hangs.
  telar_add_domain_tests(server TIMEOUT 300 LINK telar::base telar::client telar::config telar::git telar::lua telar::msgpack telar::platform telar::render telar::vocabulary telar::wire ebnf::ebnf)
  # The native clipboard tests reach the system pasteboard through the GUI tests' private one.
  if(APPLE AND TELAR_CLIPBOARD_NATIVE)
    target_sources(runtime-server-tests PRIVATE tests/runtime_clipboard_native.cpp
      "${TELAR_PROCESS_SOURCE_DIR}/../gui/tests/platform/macos/private_clipboard.mm")
    target_include_directories(runtime-server-tests PRIVATE "${TELAR_PROCESS_SOURCE_DIR}/../gui/tests")
    set_target_properties(runtime-server-tests PROPERTIES OBJCXX_STANDARD 23 OBJCXX_STANDARD_REQUIRED YES)
    target_compile_options(runtime-server-tests PRIVATE "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>")
    target_compile_definitions(runtime-server-tests PRIVATE TELAR_TEST_NATIVE_CLIPBOARD=1)
  endif()
endif()
