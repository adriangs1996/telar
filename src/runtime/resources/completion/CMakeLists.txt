telar_add_domain(runtime resources/completion
  EXCLUDE words shell_words suggestions
  DEPS dispatch)
telar_add_entry(completion complete_words)
telar_add_entry(completion suggest_command)
