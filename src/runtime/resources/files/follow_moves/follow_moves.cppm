export module telar.runtime.resources.files.follow_moves;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.files.moves;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::files {

  // Tells the editors where the files an answered change moved went: a buffer that shows one
  // follows it, whether or not the client that asked is still here.
  struct FollowMoves {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::WorkerAnswered>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Moves>, dispatch::Calls<dispatch::Of<resources::panes::Editors>>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Moves& moves, Editors& editors, const state::memory::events::WorkerAnswered& answer) {
      if ((answer.request != ClientTag::change_files && answer.request != ClientTag::undo_file_changes) || !moves.waiting()) {
        return;
      }

      std::size_t count = 0;

      try {
        count = moves.answered(answer.client, answer.payload, answer.request == ClientTag::undo_file_changes);
      } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): a move no editor could be told of leaves its buffer where the file was, as a move made outside telar does
      }

      if (count != 0) {
        editors.follow(moves, count);
      }
    }
  };

}
