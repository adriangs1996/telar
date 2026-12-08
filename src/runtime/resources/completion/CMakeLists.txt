telar_add_domain(runtime resources/completion
  EXCLUDE words shell_words suggestions
  SOURCES
    completion.cpp
  DEPS transport dispatch host workers resources/completion/suggestions resources/completion/words resources/completion/shell_words state/memory resources/clients resources/panes)
telar_add_entry(completion complete_words)
telar_add_entry(completion suggest_command)
telar_add_entry(completion build_prompt)
telar_add_entry(completion deliver_words)
telar_add_entry(completion collect_words)
