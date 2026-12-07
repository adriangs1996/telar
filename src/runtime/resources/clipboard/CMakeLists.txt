telar_add_domain(runtime resources/clipboard
  SOURCES
    attachment_staging/attachment_staging.cpp
    clipboard.cpp
  DEPS transport dispatch workers terminal state/memory)
telar_add_entry(clipboard read)
telar_add_entry(clipboard expire_pending)
telar_add_entry(clipboard stage_attachment)
