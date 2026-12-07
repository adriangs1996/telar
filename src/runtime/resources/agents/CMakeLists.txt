telar_add_domain(runtime resources/agents
  SOURCES
    agents.cpp
  DEPS transport dispatch host history agents agents/observation state/memory)
telar_add_entry(agents report)
telar_add_entry(agents interrupt)
telar_add_entry(agents acknowledge)
telar_add_entry(agents list)
telar_add_entry(agents observe_panes)
