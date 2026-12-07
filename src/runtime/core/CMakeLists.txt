telar_add_domain(runtime core
  SOURCES
    delivery/client_delivery/client_delivery.cpp
    execution_service/execution_service-execution.cpp
    execution_service/execution_service.cpp
    media_service/media_service.cpp
    runtime_telemetry/runtime_telemetry.cpp
  DEPS diagnostics transport dispatch host workers resources/completion/suggestions workspaces resources/limits resources/history resources/panes resources/files resources/worktrees resources/search resources/editor dispatch/entry_table
       terminal history terminal/graphics agents traffic/tap state/memory traffic/proxy nvim)
