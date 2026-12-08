telar_add_domain(runtime traffic/proxy
  EXCLUDE authenticate client_configuration http2 runtime/tls
  SOURCES
    direction_observer/direction_observer.cpp
    http2_capture_streams/http2_capture_streams.cpp
    interception/interception.cpp
    runtime/intercepted_relay/intercepted_relay.cpp
    runtime/runtime.cpp
    runtime/system_certificates/system_certificates.cpp
  DEPS host traffic/proxy/authenticate traffic/proxy/client_configuration traffic/tap traffic/http1 traffic/http traffic/exchange_capture traffic/proxy/http2 traffic/proxy/runtime/tls traffic/redirect traffic)

if(BUILD_TESTING)
  telar_add_domain_tests(traffic/proxy LINK telar::base telar::config telar::lua telar::platform telar::plugins telar::tls telar::vocabulary telar::wire telar-tls-tests-support runtime-traffic-proxy-runtime-tls-tests-support runtime-traffic-proxy-http2-tests-support runtime-traffic-tests-support)
endif()
