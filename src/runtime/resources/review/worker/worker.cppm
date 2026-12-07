// The review's thread, as the runtime's thread sees it: requests wait in order, a bounded number
// of them, and each result is handed back once the service answered it.
export module telar.runtime.resources.review.worker;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.tbc;
import telar.runtime.resources.review.sessions;
import telar.runtime.workers.request_worker;

export namespace telar::runtime::resources::review {

  class Worker {
  public:
    // Requests past this wait nowhere: the caller tells whoever asked.
    static constexpr std::size_t most_waiting = 64;

    Worker(tbc::mut_a<ConcurrentMemory> memory, const ReviewOptions& options);

    // False when too many wait: the request is dropped.
    bool request(tbc::holds<ReviewRequest&&, tbc::lt::a> request);

    // The consumer is the caller's callable; the worker's collect is a template over it too.
    template <typename Consumer>
    [[tbc::generic]] void collect(Consumer&& consume) {
      auto&& consumer = std::forward<Consumer>(consume);

      worker_.collect([&](ReviewResult& result) {
        busy_ = false;
        consumer(result);
      });

      next();
    }

    [[nodiscard]] int descriptor() const noexcept;

  private:
    void next();

    tbc::val_a<ObservationWorker<Sessions>> worker_;
    tbc::val_a<ds::Vec<ReviewRequest, ConcurrentMemory>> waiting_;
    bool busy_ = false;
  };

}
