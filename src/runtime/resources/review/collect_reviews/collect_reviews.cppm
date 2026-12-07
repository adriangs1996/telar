export module telar.runtime.resources.review.collect_reviews;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.review;
import telar.runtime.resources.review.sessions;

export namespace telar::runtime::resources::review {

  // Hands what the review's worker answered on to review/deliver_results.
  struct CollectReviews {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Reviewed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Review>>;

    template <typename Announce>
    [[tbc::generic]] inline static void run(resources::Review& review, Reviewed /*source*/, std::uint64_t /*identity*/, const Event& /*event*/, const Announce& announce) {
      review.collect([&](ReviewResult& result) {
        announce(result);
      });
    }
  };

}
