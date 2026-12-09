telar_add_domain(runtime resources/workspaces
  SOURCES
    executions/executions-execution.cpp
    launch_program/launch_program.cpp
    workspaces.cpp
  DEPS transport dispatch host workers git nvim terminal traffic/tap agent_observation/pane_observer state/memory resources/limits resources/clients resources/panes resources/worktrees resources/editor )
telar_add_entry(workspaces create)
telar_add_entry(workspaces rename)
telar_add_entry(workspaces change_tabs)
telar_add_entry(workspaces close_pane)
telar_add_entry(workspaces focus_pane)
telar_add_entry(workspaces stream_snapshots)
telar_add_entry(workspaces keep_client_layout)
telar_add_entry(workspaces keep_places)
telar_add_entry(workspaces close_exited_panes)
telar_add_entry(workspaces open_pane)
telar_add_entry(workspaces open_explorer)
telar_add_entry(workspaces open_html)
telar_add_entry(workspaces detach_pane)
telar_add_entry(workspaces resize_pane)
telar_add_entry(workspaces launch_worktree)
telar_add_entry(workspaces open_editor)
telar_add_entry(workspaces execute_command)
telar_add_entry(workspaces read_execution)
telar_add_entry(workspaces let_go_client)
telar_add_entry(workspaces collect_git)
telar_add_entry(workspaces refresh_executions)
telar_add_entry(workspaces follow_git)
telar_add_entry(workspaces deliver_notices)
