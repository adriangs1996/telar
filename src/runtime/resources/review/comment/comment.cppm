export module telar.runtime.resources.review.comment;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.review.sessions;
import telar.runtime.state.memory.clients;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Comments on a review's code. The pane the CLI runs in names who wrote it: its agent's
  // provider, or `agent`.
  struct Comment {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReviewComment>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<ConcurrentMemory>, dispatch::Passes<ReviewRequest>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Pass>
    [[tbc::generic]] inline static void run(ConcurrentMemory& memory, Pass& pass, const state::memory::ClientSession& client, const telar::ReviewComment& request) {
      ReviewRequest asked{memory};

      asked.kind = ReviewRequestKind::comment;
      asked.client = client.id;
      asked.request_id = request.request_id;
      asked.path.assign(request.path);
      asked.source.assign(request.source);
      asked.target = request.target;
      asked.file.assign(request.file);
      asked.from = request.from;
      asked.to = request.to;
      asked.reply_to = request.reply_to;
      asked.text.assign(request.text);
      asked.author_pane = request.pane_id;
      pass(std::move(asked));
    }
  };

}
