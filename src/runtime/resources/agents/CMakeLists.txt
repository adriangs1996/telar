telar_add_domain(runtime resources/agents
  SOURCES
    agents.cpp
  DEPS diagnostics transport dispatch host workers terminal shell_events agent_observation agent_observation/pane_observer state/memory resources/monitor resources/limits resources/clients resources/history resources/panes resources/worktrees)
telar_add_entry(agents report)
telar_add_entry(agents interrupt)
telar_add_entry(agents acknowledge)
telar_add_entry(agents list)
telar_add_entry(agents observe_panes)
telar_add_entry(agents send_text)
telar_add_entry(agents cancel_report)
telar_add_entry(agents collect_observations)
telar_add_entry(agents collect_session_files)
telar_add_entry(agents collect_descriptions)
telar_add_entry(agents sample_processes)
telar_add_entry(agents deliver_sounds)
telar_add_entry(agents refresh)
