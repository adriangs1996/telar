telar_add_domain(runtime resources/editor
  SOURCES
    opening/opening.cpp
    provision/provision.cpp
    remote_editor/remote_editor.cpp
  DEPS diagnostics transport dispatch host workers nvim terminal state/memory resources/clipboard resources/clients resources/panes resources/search)
telar_add_entry(editor open)
telar_add_entry(editor send_input)
telar_add_entry(editor navigate)
telar_add_entry(editor answer_prompts)
telar_add_entry(editor list_buffers)
telar_add_entry(editor configure)
telar_add_entry(editor open_from_pane)
telar_add_entry(editor find_editors)
telar_add_entry(editor prepare)
telar_add_entry(editor read_nvim_output)
telar_add_entry(editor forget_client)
telar_add_entry(editor refresh_editors)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/editor LINK telar::base telar::config telar::msgpack telar::platform telar::wire)
endif()
