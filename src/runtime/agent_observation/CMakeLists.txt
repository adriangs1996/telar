telar_add_domain(runtime agent_observation
  EXCLUDE pane_observer
  SOURCES
    description_generator/description_generator.cpp
    screen_inference/screen_inference.cpp
    snapshot/snapshot.cpp
  DEPS host sqlite terminal)

if(BUILD_TESTING)
  telar_add_domain_tests(agent_observation LINK telar::base telar::config telar::platform telar::wire)
endif()
