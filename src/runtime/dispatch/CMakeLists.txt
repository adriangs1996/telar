telar_add_domain(runtime dispatch
  EXCLUDE entry_table)

if(BUILD_TESTING)
  telar_add_domain_tests(dispatch LINK telar::base telar::wire)
endif()
