telar_add_domain(runtime server
  EXCLUDE config
  SOURCES
    server/server.cpp
  DEPS server/config host resources/completion/suggestions terminal/shell_integration terminal history traffic/tap resources/search traffic/redirect
       traffic traffic/proxy plugins core)
