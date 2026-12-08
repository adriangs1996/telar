module telar.runtime.resources.panes.configure_shell_prompt;

namespace telar::runtime::resources::panes {

  void ConfigureShellPrompt::run(state::memory::ClientSession& client, const telar::ConfigureShellPrompt& request) {
    client.bare_prompt = request.bare;
  }

}
