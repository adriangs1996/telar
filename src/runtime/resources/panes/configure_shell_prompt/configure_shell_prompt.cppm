export module telar.runtime.resources.panes.configure_shell_prompt;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Configures how a pane's shell integration draws its prompt.
  struct ConfigureShellPrompt {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ConfigureShellPrompt>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
