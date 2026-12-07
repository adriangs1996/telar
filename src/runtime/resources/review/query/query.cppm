export module telar.runtime.resources.review.query;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.review.sessions;
import telar.runtime.state.memory.clients;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Answers a question about a review.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryReview>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<ConcurrentMemory>, dispatch::Passes<ReviewRequest>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Pass>
    [[tbc::generic]] inline static void run(ConcurrentMemory& memory, Pass& pass, const state::memory::ClientSession& client, const telar::QueryReview& request) {
      ReviewRequest asked{memory};

      asked.kind = ReviewRequestKind::query;
      asked.client = client.id;
      asked.request_id = request.request_id;
      asked.path.assign(request.path);
      asked.source.assign(request.source);
      pass(std::move(asked));
    }
  };

}
