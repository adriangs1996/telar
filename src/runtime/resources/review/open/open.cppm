export module telar.runtime.resources.review.open;

import telar.runtime.dispatch;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Opens a review in an editor pane.
  struct Open {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimReview>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
