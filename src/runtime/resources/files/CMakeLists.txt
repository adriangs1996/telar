telar_add_domain(runtime resources/files
  SOURCES
    changer/changer.cpp
    content/content.cpp
    directory/directory.cpp
    files.cpp
    identity/identity.cpp
    moves/moves.cpp
    repository/repository.cpp
    touches/touches.cpp
  DEPS transport dispatch workers workspaces state/memory resources/panes)
telar_add_entry(files browse)
telar_add_entry(files read_and_write)
telar_add_entry(files change_files)
telar_add_entry(files query_touches)
telar_add_entry(files open_explorer)
telar_add_entry(files hold_changes)
telar_add_entry(files release_held_changes)
telar_add_entry(files note_agent_touches)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/files LINK telar::base telar::platform telar::wire)
endif()
