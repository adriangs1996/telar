telar_add_domain(runtime resources/files
  SOURCES
    content/content.cpp
    directory/directory.cpp
    entry/entry.cpp
    files.cpp
    moves/moves.cpp
    operations/operations.cpp
    repository/repository.cpp
    touches/touches.cpp
  DEPS dispatch transport workers workspaces)
telar_add_entry(files browse)
telar_add_entry(files read_and_write)
telar_add_entry(files change_files)
telar_add_entry(files query_touches)
telar_add_entry(files open_explorer)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/files LINK telar::base telar::platform telar::wire)
endif()
