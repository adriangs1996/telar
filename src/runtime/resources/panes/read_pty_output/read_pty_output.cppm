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

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // What a terminal pane's program wrote, read into its terminal: the hottest path of telar.
  struct ReadPtyOutput {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<panes::Pty>>;
    using Announces = dispatch::Announces<state::memory::events::PtyServiced>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Counts<diagnostics::RuntimeCounters>>;

    // Reads, then writes what input waits; an event of a pane or a descriptor that is gone is
    // stale. A pane that fails to read is closed.
    template <typename Resource, typename Announce>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, [[maybe_unused]] diagnostics::RuntimeCounters& counters, Pty /*source*/, std::uint64_t handle, const Event& event, const Announce& announce) {
      const auto watched = asTerminal(panes.findHandle(handle));
      if (!watched || watched->body.process->descriptor() != event.descriptor) {
        TELAR_DIAGNOSTIC(diagnostics::accumulate(counters.stale_pane_events));
        return;
      }

      auto pane = *watched;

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
    }
  };

}
