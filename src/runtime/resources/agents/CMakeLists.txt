telar_add_domain(runtime resources/agents
  SOURCES
    agents.cpp
  DEPS transport dispatch host workers history agents state/memory resources/limits resources/panes resources/worktrees)
telar_add_entry(agents report)
telar_add_entry(agents interrupt)
telar_add_entry(agents acknowledge)
telar_add_entry(agents list)
telar_add_entry(agents observe_panes)
telar_add_entry(agents send_text)
