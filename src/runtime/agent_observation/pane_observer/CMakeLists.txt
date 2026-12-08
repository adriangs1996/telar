telar_add_domain(runtime agent_observation/pane_observer
  SOURCES
    processor/processor.cpp
  DEPS diagnostics host workers terminal/shell_integration terminal shell_events terminal/command_capture agent_observation)

if(BUILD_TESTING)
  telar_add_domain_tests(agent_observation/pane_observer LINK telar::base telar::config telar::platform telar::wire)
endif()
