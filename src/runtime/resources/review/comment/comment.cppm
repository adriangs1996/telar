export module telar.runtime.resources.review.comment;

import telar.runtime.dispatch;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Comments on a review's code.
  struct Comment {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReviewComment>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
