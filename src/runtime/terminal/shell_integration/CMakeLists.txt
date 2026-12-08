telar_add_domain(runtime terminal/shell_integration
  SOURCES
    git_context/git_context.cpp
    shell_integration.cpp
    token/token.cpp
  DEPS workers)
# The remote command `ssh` sends is encoded at compile time, which takes more steps than the
# compiler allows by default.
set_source_files_properties(shell_integration.cppm PROPERTIES COMPILE_OPTIONS "-fconstexpr-steps=16777216")

if(BUILD_TESTING)
  telar_add_domain_tests(terminal/shell_integration LINK telar::base telar::platform telar::wire)
endif()
