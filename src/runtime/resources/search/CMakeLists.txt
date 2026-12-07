telar_add_domain(runtime resources/search
  SOURCES
    paths/path_index/path_index.cpp
    text_search/text_search.cpp
  DEPS fuzzy_match transport dispatch host workers workspaces terminal state/memory)
telar_add_entry(search find_paths)
telar_add_entry(search find_text)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/search LINK telar::base telar::platform telar::wire)
endif()
