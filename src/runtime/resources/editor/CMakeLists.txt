telar_add_domain(runtime resources/editor
  SOURCES
    provision/provision.cpp
    remote_editor/remote_editor.cpp
  DEPS transport dispatch host workers)
telar_add_entry(editor open)
telar_add_entry(editor send_input)
telar_add_entry(editor navigate)
telar_add_entry(editor answer_prompts)
telar_add_entry(editor list_buffers)
telar_add_entry(editor configure)
telar_add_entry(editor open_from_pane)

if(BUILD_TESTING)
  telar_add_domain_tests(resources/editor LINK telar::base telar::config telar::msgpack telar::platform telar::wire)
endif()
