export module telar.runtime.resources.review.open;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.panes;
import telar.runtime.resources.review.sessions;
import telar.runtime.state.memory.clients;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Opens a review in an editor pane the client shows, which the client then drives.
  struct Open {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimReview>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<ConcurrentMemory>, dispatch::Passes<ReviewRequest>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors, typename Pass>
    [[tbc::generic]] inline static void run(Editors& editors, ConcurrentMemory& memory, Pass& pass, const state::memory::ClientSession& client, const telar::NvimReview& request) {
      ReviewRequest asked{memory};

      asked.kind = ReviewRequestKind::editor;
      asked.pane = request.pane_id;
      editors.drive(client, request.pane_id, asked.path);
      opening(asked, request);
      pass(std::move(asked));
    }

    // The editor's call that opens `request`'s review.
    static void opening(ReviewRequest& asked, const telar::NvimReview& request);
  };

}
