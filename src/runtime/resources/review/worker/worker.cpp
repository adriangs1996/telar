module telar.runtime.resources.review.worker;

import std;
import telar.base.memory.allocators;
import telar.tbc;
import telar.runtime.resources.review.sessions;

namespace telar::runtime::resources::review {

  Worker::Worker(tbc::mut_a<ConcurrentMemory> memory, const ReviewOptions& options)
      : worker_(std::in_place, memory, options),
        waiting_(memory) {}

  bool Worker::request(tbc::holds<ReviewRequest&&, tbc::lt::a> request) {
    if (waiting_.size() >= most_waiting) {
      return false;
    }

    waiting_.push(std::move(request));
    next();
    return true;
  }

  int Worker::descriptor() const noexcept {
    return worker_.descriptor();
  }

  void Worker::next() {
    if (busy_ || waiting_.empty()) {
      return;
    }

    busy_ = worker_.submit(waiting_.remove(0));
  }

}
