telar_add_domain(runtime resources/completion/shell_words
  SOURCES
    remote/remote.cpp
    shell_words.cpp
  DEPS workers resources/completion/words)
# The commands a host `ssh` reached runs are encoded at compile time, which takes more steps than
# the compiler allows by default.
set_source_files_properties(remote/remote.cpp PROPERTIES COMPILE_OPTIONS "-fconstexpr-steps=16777216")

if(BUILD_TESTING)
  telar_add_domain_tests(resources/completion/shell_words LINK telar::base telar::platform telar::wire)
endif()
