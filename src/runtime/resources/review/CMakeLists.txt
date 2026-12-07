telar_add_domain(runtime resources/review
  SOURCES
    change_set/change_set.cpp
    database/database.cpp
    flags/flags.cpp
    sessions/sessions.cpp
    worker/worker.cpp
  DEPS dispatch sqlite workers nvim state/memory resources/panes telar::lua)
telar_add_entry(review open)
telar_add_entry(review query)
telar_add_entry(review comment)
telar_add_entry(review act_on_cards)
telar_add_entry(review note_writes)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/review LINK telar::base telar::platform telar::wire telar::render
    ENVIRONMENT "TELAR_REVIEW_FIXTURE_TOOL=${CMAKE_CURRENT_SOURCE_DIR}/tools/review-fixture.sh" "TELAR_REVIEW_TELAR=$<TARGET_FILE:telar>")
endif()
