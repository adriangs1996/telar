telar_add_domain(gui features/html
  SOURCES
    html.cpp)

if(BUILD_TESTING)
  telar_add_domain_tests(features/html)
endif()
