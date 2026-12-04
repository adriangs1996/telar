telar_add_domain(runtime review
  SOURCES
    diff/diff.cpp
    flags/flags.cpp
    service/service.cpp
    store/store.cpp
    worker/worker.cpp
  DEPS history workers telar::lua)

if(BUILD_TESTING)
  telar_add_domain_tests(review LINK telar::base telar::platform telar::wire telar::render
    ENVIRONMENT "TELAR_REVIEW_FIXTURE_TOOL=${CMAKE_CURRENT_SOURCE_DIR}/tools/review-fixture.sh" "TELAR_REVIEW_TELAR=$<TARGET_FILE:telar>")
endif()
