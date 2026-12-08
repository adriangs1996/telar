export module telar.runtime.resources.files.release_held_changes;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.files.moves;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.files;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::files {

  // Passes on to the workers each held change whose editors all answered or are gone, or whose
  // patience ran out, the oldest first.
  struct ReleaseHeldChanges {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>, dispatch::OnEvent<state::memory::events::EditorHeard>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<ConcurrentMemory>, dispatch::Writes<HeldChanges>, dispatch::Reads<state::memory::Panes>, dispatch::Reads<state::memory::Clients>, dispatch::Passes<telar::ChangeFiles>>;

    // An editor heard more of the changes it was told of: those that waited for it go now.
    template <typename Pass>
    [[tbc::generic]] inline static void run(ConcurrentMemory& memory, HeldChanges& held, const state::memory::Panes& panes, const state::memory::Clients& clients, Pass& pass, const state::memory::events::EditorHeard& heard) {
      for (std::uint32_t count = 0; count < heard.count; ++count) {
        held.heard(heard.pane);
      }

      run(memory, held, panes, clients, pass, HeldChanges::Clock::now());
    }

    template <typename Pass>
    [[tbc::generic]] inline static void run(ConcurrentMemory& memory, HeldChanges& held, const state::memory::Panes& panes, const state::memory::Clients& clients, Pass& pass, HeldChanges::Clock::time_point now) {
      if (held.empty()) {
        return;
      }

      ds::Vec<std::uint64_t, ConcurrentMemory> editors{memory};

      for (const auto* stored : panes.items()) {
        if (const auto editor = asNvim(stored); editor && !editor->core.close_requested && !editor->core.output_closed) {
          editors.push(editor->core.id);
        }
      }

      while (const auto released = held.next(now, editors.view())) {
        ds::Array<FileOperation, FileLimits::maximum_operations> operations{};
        auto request = released->request;

        for (std::size_t index = 0; index < released->operations; ++index) {
          operations.atMut(index) = held.operation(index);
        }

        request.operations = operations.view().first(released->operations);
        // A client that left asks for nothing any more.
        if (const auto* client = clients.find(released->client)) {
          pass(*client, request);
        }

        held.pop();
      }
    }
  };

}
