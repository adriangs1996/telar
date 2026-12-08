telar_add_domain(runtime resources/completion/words
  SOURCES
    words.cpp
  DEPS workers)
# words.cpp includes the completion specs the build generates.
add_dependencies(runtime-resources-completion-words command-specs)
# A spec is one string literal of up to ~115 KB, past the 64 KB the standard asks every compiler to
# accept; clang, the only compiler of this tree, takes it whole.
set_source_files_properties(words.cpp PROPERTIES COMPILE_OPTIONS "-Wno-overlength-strings")

if(BUILD_TESTING)
  telar_add_domain_tests(resources/completion/words LINK telar::base telar::platform telar::wire)
endif()
