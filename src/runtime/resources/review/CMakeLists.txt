telar_add_domain(runtime resources/review
  SOURCES
    review.cpp
    sessions/change_set/change_set.cpp
    sessions/database/database.cpp
    sessions/flags/flags.cpp
    sessions/sessions.cpp
    worker/worker.cpp
  DEPS dispatch host sqlite workers nvim terminal/command_capture state/memory resources/clients resources/panes resources/agents resources/workspaces telar::lua)
telar_add_entry(review open)
telar_add_entry(review query)
telar_add_entry(review comment)
telar_add_entry(review act_on_cards)
telar_add_entry(review note_writes)
telar_add_entry(review deliver_results)
telar_add_entry(review collect_reviews)
telar_add_entry(review ask_finished_turns)
telar_add_entry(review tell_editors)
telar_add_entry(review ask_from_editor)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/review LINK telar::base telar::platform telar::wire telar::render
    ENVIRONMENT "TELAR_REVIEW_FIXTURE_TOOL=${CMAKE_CURRENT_SOURCE_DIR}/tools/review-fixture.sh" "TELAR_REVIEW_TELAR=$<TARGET_FILE:telar>")
endif()
