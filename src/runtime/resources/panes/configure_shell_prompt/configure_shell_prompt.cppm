export module telar.runtime.resources.panes.configure_shell_prompt;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Whether the shells of the panes a client launches print their own prompt: a client that draws
  // telar's editor asks for a bare one.
  struct ConfigureShellPrompt {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ConfigureShellPrompt>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::ConfigureShellPrompt& request);
  };

}
