export module telar.runtime.resources.files.hold_changes;

import std;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.files.moves;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Tells the editors what a change is about to move, and holds the change for their answers: their
  // language servers update what names those files while they are where they knew them. A change
  // no editor waits for goes on to the workers now.
  struct HoldChanges {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ChangeFiles>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<ConcurrentMemory>, dispatch::Writes<Moves>, dispatch::Writes<HeldChanges>, dispatch::Passes<telar::ChangeFiles>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors, typename Pass>
    [[tbc::generic]] inline static void run(Editors& editors, ConcurrentMemory& memory, Moves& moves, HeldChanges& held, Pass& pass, const state::memory::ClientSession& client, const telar::ChangeFiles& request) {
      // Only an editor is told where a file went: without one nothing is kept.
      if (editors.any()) {
        moves.asked(client.id, request);
      }

      ds::Vec<std::uint64_t, ConcurrentMemory> told{memory};

      editors.willMove(request.operations, told);
      if (!told.empty()) {
        held.hold(client.id, request, told.view(), HeldChanges::Clock::now());
        return;
      }

      pass(client, request);
    }
  };

}
