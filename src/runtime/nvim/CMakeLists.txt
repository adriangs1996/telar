telar_add_domain(runtime nvim
  SOURCES
    editor/editor.cpp
    frames/frames.cpp
    provision/provision.cpp
    redraw/redraw.cpp
    rpc/rpc.cpp
    screen/screen.cpp
  DEPS telar::msgpack telar::platform telar::wire)

if(BUILD_TESTING)
  telar_add_domain_tests(nvim LINK telar::base telar::msgpack telar::platform telar::wire)
  # The editor's side of a review, and its trust of a pull request's worktree, in a Neovim of its own when the machine has one.
  find_program(TELAR_NVIM nvim)
  if(TELAR_NVIM)
    add_test(NAME runtime.nvim.status COMMAND "${TELAR_NVIM}" --headless --clean -l "${CMAKE_CURRENT_SOURCE_DIR}/tests/status_spec.lua")
    set_tests_properties(runtime.nvim.status PROPERTIES LABELS runtime.nvim TIMEOUT 20)
    foreach(spec IN ITEMS review trust)
      add_test(NAME runtime.nvim.review.${spec} COMMAND "${TELAR_NVIM}" --headless --clean -l "${CMAKE_CURRENT_SOURCE_DIR}/tests/review/${spec}_spec.lua")
      set_tests_properties(runtime.nvim.review.${spec} PROPERTIES LABELS runtime.nvim TIMEOUT 60)
    endforeach()
  endif()
endif()
