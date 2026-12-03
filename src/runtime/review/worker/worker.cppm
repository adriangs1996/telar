// The review's thread, as the runtime's thread sees it: requests wait in order, a bounded number
// of them, and each result is handed back once the service answered it.
export module telar.runtime.review.worker;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.tbc;
import telar.runtime.review.service;
import telar.runtime.workers.request_worker;

export namespace telar::runtime {

  class ReviewWorker {
  public:
    // Requests past this wait nowhere: the caller tells whoever asked.
    static constexpr std::size_t most_waiting = 64;

    // `database` is review.db's path, or `:memory:`; `program` the `telar` that renders comments;
    // `configuration` the config.lua that flags files, `profile` its profile selected, and
    // `data_home` where telar keeps its own files.
    ReviewWorker(tbc::mut_a<ConcurrentMemory> memory, const char* database, std::string_view program, std::string_view configuration, std::string_view profile, std::string_view data_home);

    // False when too many wait: the request is dropped.
    bool request(tbc::holds<ReviewRequest&&, tbc::lt::a> request);

    // The consumer is the caller's callable; the worker's collect is a template over it too.
    template <typename Consumer>
    [[tbc::generic]] void collect(Consumer&& consume) {
      worker_.collect([&](ReviewResult& result) {
        busy_ = false;
        consume(result);
      });

      next();
    }

    [[nodiscard]] int descriptor() const noexcept;

  private:
    void next();

    tbc::val_a<ObservationWorker<ReviewService>> worker_;
    tbc::val_a<ds::Vec<ReviewRequest, ConcurrentMemory>> waiting_;
    bool busy_ = false;
  };

}
