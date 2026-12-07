telar_add_domain(runtime state/disk
  SOURCES
    saved_session/saved_session.cpp
  DEPS dispatch workers terminal terminal/command_capture agent_observation state/memory resources/editor)

if(BUILD_TESTING)
  telar_add_domain_tests(state/disk LINK telar::base telar::platform telar::wire)
endif()
