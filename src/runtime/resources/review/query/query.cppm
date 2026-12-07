export module telar.runtime.resources.review.query;

import telar.runtime.dispatch;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Answers a question about a review.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryReview>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
