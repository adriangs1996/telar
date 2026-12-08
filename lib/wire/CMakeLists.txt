telar_add_library(telar-wire
  SOURCES
    agents/agents.cpp
    clients/clients.cpp
    clipboard/clipboard.cpp
    content/content.cpp
    editor/editor.cpp
    execution/execution.cpp
    graphics/graphics.cpp
    html/html.cpp
    layout/layout.cpp
    nvim/nvim.cpp
    pane_io/pane_io.cpp
    review/review.cpp
    vocabulary/vocabulary.cpp
    worktrees/worktrees.cpp
  DEPS telar::base telar::vocabulary)

if(BUILD_TESTING)
  telar_add_tests(telar-wire-tests LABEL lib.wire LINK telar::wire)
endif()
