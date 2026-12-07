telar_add_domain(runtime state/memory
  SOURCES
    client_layouts/client_layouts-launch_record.cpp
    client_layouts/client_layouts.cpp
    clients/clients.cpp
    slot_store/slot_store.cpp
  DEPS diagnostics transport dispatch host terminal/shell_integration nvim terminal history terminal/command_capture terminal/graphics agents
       agents/observation)

if(BUILD_TESTING)
  telar_add_domain_tests(state/memory LINK telar::base telar::platform telar::wire)
endif()
