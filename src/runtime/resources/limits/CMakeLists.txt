telar_add_domain(runtime resources/limits
  SOURCES
    limits.cpp
  DEPS dispatch host terminal state/memory)
telar_add_entry(limits query)
telar_add_entry(limits report)
