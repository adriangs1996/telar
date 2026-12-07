telar_add_domain(runtime core
  SOURCES
    delivery/client_delivery/client_delivery.cpp
    execution_service/execution_service-execution.cpp
    execution_service/execution_service.cpp
    runtime_telemetry/runtime_telemetry.cpp
  DEPS diagnostics transport dispatch host workers resources/limits resources/search resources/editor
       terminal history traffic/tap state/memory traffic/proxy nvim)
