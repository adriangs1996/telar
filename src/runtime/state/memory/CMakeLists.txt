telar_add_domain(runtime state/memory
  SOURCES
    client_layouts/client_layouts-launch_record.cpp
    client_layouts/client_layouts.cpp
    clients/clients.cpp
    geometry_lease/geometry_lease.cpp
    slot_store/slot_store.cpp
    workspace_notifications/workspace_notifications.cpp
  DEPS diagnostics transport dispatch host terminal/shell_integration nvim terminal shell_events terminal/command_capture terminal/graphics agent_observation
       agent_observation/pane_observer)

if(BUILD_TESTING)
  telar_add_domain_tests(state/memory LINK telar::base telar::platform telar::wire)
endif()
