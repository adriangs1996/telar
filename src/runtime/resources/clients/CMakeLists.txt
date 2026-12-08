telar_add_domain(runtime resources/clients
  SOURCES
    clients.cpp
    delivery/delivery.cpp
  DEPS diagnostics transport dispatch host nvim terminal state/memory resources/limits resources/monitor resources/clipboard)
telar_add_entry(clients accept)
telar_add_entry(clients admit)
telar_add_entry(clients serve)
telar_add_entry(clients attach)
telar_add_entry(clients list)
telar_add_entry(clients detach)
telar_add_entry(clients run_command)
telar_add_entry(clients notify)
telar_add_entry(clients drop_unreachable)
telar_add_entry(clients deliver_clipboard)
telar_add_entry(clients deliver_processes)
telar_add_entry(clients expire_handshakes)
telar_add_entry(clients deliver_limits)
telar_add_entry(clients deliver_replies)
telar_add_entry(clients follow_answered)
