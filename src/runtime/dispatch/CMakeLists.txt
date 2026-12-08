telar_add_domain(runtime dispatch
  EXCLUDE entry_table
  SOURCES
    dispatch.cpp)

if(BUILD_TESTING)
  telar_add_domain_tests(dispatch LINK telar::base telar::wire)
endif()
