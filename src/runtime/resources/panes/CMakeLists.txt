telar_add_domain(runtime resources/panes
  SOURCES
    executions/executions-execution.cpp
    executions/executions.cpp
    panes.cpp
  DEPS diagnostics transport dispatch host traffic/proxy/client_configuration workers terminal/shell_integration nvim terminal history terminal/graphics agents state/memory resources/limits resources/clipboard resources/clients resources/history)
telar_add_entry(panes send_input)
telar_add_entry(panes resize)
telar_add_entry(panes stream_frames)
telar_add_entry(panes configure_terminal)
telar_add_entry(panes configure_shell_prompt)
telar_add_entry(panes read_text)
telar_add_entry(panes search_text)
telar_add_entry(panes verify_descent)
telar_add_entry(panes execute_command)
telar_add_entry(panes stream_graphics)
telar_add_entry(panes copy)
telar_add_entry(panes paste)
telar_add_entry(panes read_pty_output)
telar_add_entry(panes reap_exited)
telar_add_entry(panes keep_explorer)
