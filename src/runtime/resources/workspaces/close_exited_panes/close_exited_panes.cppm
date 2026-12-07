export module telar.runtime.resources.workspaces.close_exited_panes;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::workspaces {

  // Takes a pane whose program exited out of its tab, and the tab out of its workspace once empty.
  struct CloseExitedPanes {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::PaneExited>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
