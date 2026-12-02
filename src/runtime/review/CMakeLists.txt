telar_add_domain(runtime review
  SOURCES
    diff/diff.cpp)

if(BUILD_TESTING)
  telar_add_domain_tests(review LINK telar::base telar::platform
    ENVIRONMENT "TELAR_REVIEW_FIXTURE_TOOL=${CMAKE_CURRENT_SOURCE_DIR}/tools/review-fixture.sh")
endif()
