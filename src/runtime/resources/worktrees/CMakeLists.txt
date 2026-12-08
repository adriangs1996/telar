telar_add_domain(runtime resources/worktrees
  SOURCES
    worktrees.cpp
    git_probe/git_probe.cpp
  DEPS transport dispatch host workers git terminal agent_observation/pane_observer state/memory resources/limits resources/files)
telar_add_entry(worktrees add)
telar_add_entry(worktrees list)
telar_add_entry(worktrees observe)
telar_add_entry(worktrees collect_detected)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/worktrees LINK telar::base telar::platform telar::vocabulary)
endif()
