telar_add_domain(runtime resources/monitor
  SOURCES
    host_metrics/host_sampler/host_sampler.cpp
    sampler/sampler.cpp
  DEPS diagnostics dispatch host workers terminal agent_observation state/memory)
telar_add_entry(monitor query)
telar_add_entry(monitor control_process)
telar_add_entry(monitor collect_metrics)
telar_add_entry(monitor read_metrics)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/monitor LINK telar::base telar::wire)
endif()
