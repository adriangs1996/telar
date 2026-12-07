telar_add_domain(runtime resources/monitor
  DEPS diagnostics dispatch host workers metrics terminal agents state/memory)
telar_add_entry(monitor query)
telar_add_entry(monitor control_process)
telar_add_entry(monitor collect_metrics)
telar_add_entry(monitor read_metrics)
