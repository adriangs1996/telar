module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.panes.read_pty_output;

import std;
import telar.tbc;
import telar.base.diagnostics;
import telar.runtime.diagnostics.line;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::panes {

  // What a terminal pane's program wrote, read into its terminal: the hottest path of telar.
  struct ReadPtyOutput {
    // The pane's pseudo-terminal, whose descriptor has output to read or room for input.
    struct Pty {};

    using Triggers = dispatch::Triggers<dispatch::OnReadable<Pty>>;
    using Announces = dispatch::Announces<state::memory::events::PtyServiced>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Counts<diagnostics::RuntimeCounters>>;

    // Reads, then writes what input waits; false for an event of a descriptor the pane no longer
    // has. A pane that fails to read is closed.
    template <typename Resource, typename Announce>
    [[tbc::generic]] inline static bool run(Resource& resource, state::memory::Panes& panes, [[maybe_unused]] diagnostics::RuntimeCounters& counters, PaneRef<TerminalBody> pane, const Event& event, const Announce& announce) {
      if (pane.body.process->descriptor() != event.descriptor) {
        TELAR_DIAGNOSTIC(diagnostics::accumulate(counters.stale_pane_events));
        return false;
      }

      const auto identity = pane.core.id;

      try {
        if (event.kind == EventKind::readable) {
          // A lone pane reads all it can at once; among others, a slice each turn keeps them fair.
          const auto mode = panes.size() == 1 ? TerminalBody::ReadMode::burst : TerminalBody::ReadMode::once;
          if (!telar::runtime::read(pane, mode)) {
            resource.stopReading(pane);
          }
        }

        resource.flushInput(pane);
        announce(state::memory::events::PtyServiced{.pane = identity});
      } catch (const std::exception&) {
        if (const auto failed = asTerminal(panes.find(identity))) {
          resource.failOutput(*failed);
        }
      }

      return true;
    }
  };

}
