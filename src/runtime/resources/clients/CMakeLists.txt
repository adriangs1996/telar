telar_add_domain(runtime resources/clients
  SOURCES
    clients.cpp
  DEPS transport dispatch state/memory)
telar_add_entry(clients attach)
telar_add_entry(clients list)
telar_add_entry(clients detach)
telar_add_entry(clients run_command)
telar_add_entry(clients notify)
telar_add_entry(clients drop_unreachable)
