telar_add_domain(runtime traffic/proxy/runtime/tls
  SOURCES
    system_root_bundle/system_root_bundle.cpp)

if(BUILD_TESTING)
  telar_add_domain_tests(traffic/proxy/runtime/tls LINK telar::base telar::platform telar::tls telar-tls-tests-support)
endif()
