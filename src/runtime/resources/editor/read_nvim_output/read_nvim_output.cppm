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

export namespace telar::runtime::resources::editor {

  // What an editor pane's Neovim said on its pipes, read into its editor, and what waits for its
  // input written. An editor that fails is closed.
  struct ReadNvimOutput {
    // The pipes of the pane's Neovim: its output, its errors and its input.
    struct Nvim {};

    using Triggers = dispatch::Triggers<dispatch::OnReadable<Nvim>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Counts<diagnostics::RuntimeCounters>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, [[maybe_unused]] diagnostics::RuntimeCounters& counters, PaneRef<NvimBody> pane, const Event& event) {
      try {
        if (event.descriptor == pane.body.process->output()) {
          if (!telar::runtime::read(pane)) {
            editors.closeOutput(pane);
          }
        } else if (event.descriptor == pane.body.process->error()) {
          if (!pane.body.readErrors()) {
            editors.closeErrors(pane);
          }
        } else if (event.descriptor != pane.body.process->input()) {
          TELAR_DIAGNOSTIC(diagnostics::accumulate(counters.stale_pane_events));
          return;
        }

        // What Neovim said may have queued an answer, and its input may take what was left.
        editors.flush(pane);
      } catch (const std::exception&) {
        editors.fail(pane);
      }
    }
  };

}
