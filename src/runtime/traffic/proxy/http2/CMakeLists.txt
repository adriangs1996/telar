telar_add_domain(runtime traffic/proxy/http2
  SOURCES
    frame_reader/frame_reader.cpp)

if(BUILD_TESTING)
  telar_add_domain_tests(traffic/proxy/http2)
endif()
