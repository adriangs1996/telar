telar_add_domain(runtime resources/history
  SOURCES
    database/command_stats.cpp
    database/directory_keys/directory_keys.cpp
    database/index/index.cpp
    database/html_documents/html_documents.cpp
    database/index/match_pool/match_pool.cpp
    database/matcher/matcher.cpp
    database/redaction/redaction.cpp
    database/schema.cpp
    database/database.cpp
    database/writers.cpp
    history.cpp
  DEPS diagnostics transport dispatch host sqlite workers shell_events state/memory resources/clients)
telar_add_entry(history query)
telar_add_entry(history query_workspaces)
telar_add_entry(history query_stats)
telar_add_entry(history read_output)
telar_add_entry(history choose_entry)
telar_add_entry(history import_entries)
telar_add_entry(history delete_entries)
telar_add_entry(history rewrite)
telar_add_entry(history watch)
telar_add_entry(history store_documents)
telar_add_entry(history read_documents)
telar_add_entry(history watch_documents)
telar_add_entry(history publish_documents)
telar_add_entry(history record_agent_command)
telar_add_entry(history record_command)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/history LINK runtime-agent_observation telar::base telar::config telar::platform telar::wire)
endif()
