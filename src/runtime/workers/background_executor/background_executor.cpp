module telar.runtime.workers.background_executor;

namespace telar::runtime {

  const std::atomic<bool>& RequestContext::cancellation() const noexcept {
    static const std::atomic<bool> never{false};

    return cancelled == nullptr ? never : *cancelled;
  }

}
