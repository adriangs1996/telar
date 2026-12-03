module telar.runtime.review.worker;

import std;
import telar.base.memory.allocators;
import telar.tbc;
import telar.runtime.review.service;

namespace telar::runtime {

  ReviewWorker::ReviewWorker(tbc::mut_a<ConcurrentMemory> memory, const char* database, std::string_view program, std::string_view configuration, std::string_view profile, std::string_view data_home)
      : worker_(std::in_place, memory, database, program, configuration, profile, data_home),
        waiting_(memory) {}

  bool ReviewWorker::request(tbc::holds<ReviewRequest&&, tbc::lt::a> request) {
    if (waiting_.size() >= most_waiting) {
      return false;
    }

    waiting_.push(std::move(request));
    next();
    return true;
  }

  int ReviewWorker::descriptor() const noexcept {
    return worker_.descriptor();
  }

  void ReviewWorker::next() {
    if (busy_ || waiting_.empty()) {
      return;
    }

    busy_ = worker_.submit(waiting_.remove(0));
  }

}
