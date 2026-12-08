module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.editor.read_nvim_output;

import std;
import telar.tbc;
import telar.base.diagnostics;
import telar.runtime.diagnostics.line;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::editor {

  // What an editor pane's Neovim said on its pipes, read into its editor, and what waits for its
  // input written. An editor that fails is closed.
  struct ReadNvimOutput {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<panes::Nvim>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Counts<diagnostics::RuntimeCounters>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, [[maybe_unused]] diagnostics::RuntimeCounters& counters, panes::Nvim /*source*/, std::uint64_t handle, const Event& event) {
      if (!editors.read(handle, event)) {
        TELAR_DIAGNOSTIC(diagnostics::accumulate(counters.stale_pane_events));
      }
    }
  };

}
