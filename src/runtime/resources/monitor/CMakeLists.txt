telar_add_domain(runtime resources/monitor
  DEPS dispatch host workers metrics terminal agents state/memory)
telar_add_entry(monitor query)
telar_add_entry(monitor control_process)
