export module telar.runtime.resources.panes.reap_exited;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.sys.process;

export namespace telar::runtime::resources::panes {

  // Tells the others of each pane whose program exited, whose output was all read and that nothing
  // observes. Its process is reaped on the loop's beat, before the pane refreshes.
  struct ReapExited {
    using Triggers = dispatch::Triggers<dispatch::OnSignal<SIGCHLD>>;
    using Announces = dispatch::Announces<state::memory::events::PaneExited>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<state::memory::Panes>>;

    // By slot: a listener may remove the pane it hears of.
    template <typename Announce>
    [[tbc::generic]] inline static void run(const state::memory::Panes& panes, const Announce& announce) {
      for (std::size_t slot = 0; slot < panes.items().size(); ++slot) {
        const auto* pane = panes.items()[slot];
        if (pane != nullptr && pane->output_closed && pane->exit_status && pane->observers == 0) {
          announce(state::memory::events::PaneExited{.pane = pane->id});
        }
      }
    }
  };

}
