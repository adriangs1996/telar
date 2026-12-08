export module telar.runtime.resources.panes.pace_reads;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.panes;
import telar.runtime.resources.panes.media;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // How much more a terminal pane reads follows what its clients took of its frames: once its
  // pseudo-terminal was served, its read interest follows its media. A pane that fails is closed.
  struct PaceReads {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::PtyServiced>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Media>>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>>;

    template <typename Media, typename Resource>
    [[tbc::generic]] inline static void run(Media& media, Resource& resource, state::memory::Panes& panes, const state::memory::events::PtyServiced& event) {
      try {
        if (const auto observed = asTerminal(panes.find(event.pane))) {
          media.updateReadInterest(*observed);
        }
      } catch (const std::exception&) {
        if (const auto failed = asTerminal(panes.find(event.pane))) {
          resource.failOutput(*failed);
        }
      }
    }
  };

}
