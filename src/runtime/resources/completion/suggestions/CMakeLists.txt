telar_add_domain(runtime resources/completion/suggestions
  SOURCES
    generator/generator.cpp
    suggestions.cpp
  DEPS transport dispatch)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/completion/suggestions LINK telar::base telar::platform telar::wire)
endif()
