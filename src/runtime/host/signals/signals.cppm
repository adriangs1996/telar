export module telar.runtime.host.signals;

import std;

import telar.platform.primitives;

// Interface: platform/completion_signal.cppm
export {
  namespace telar::runtime {

    // A pipe one thread notifies and another drains: both ends share it.
    //
    // Send and Sync, as Rust's `unsafe impl` would say: a worker notifies it while its owner drains
    // and polls it.
    // - reader_ and writer_ are written only by the constructor and by a move, which takes the
    //   signal whole; every method reads a descriptor and hands it to the kernel, which
    //   serializes the writes and reads of one pipe.
    class [[tbc::shared]] [[tbc::send]] [[tbc::sync]] CompletionSignal {
    public:
      CompletionSignal();

      void notify() noexcept;

      void drain() noexcept;

      bool consume() noexcept;

      [[nodiscard]] int descriptor() const noexcept;

    private:
      FileDescriptor reader_;
      FileDescriptor writer_;
    };

  }
}

// Interface: platform/cancellation_signal.cppm
export {
  namespace telar::runtime {

    // Any thread may request cancellation and any may observe it: the flag is atomic and the wake signal
    // is shared, so a reference to it stays valid whatever is done through it.
    class [[tbc::shared]] CancellationSignal {
    public:
      void request() noexcept;

      bool requested() const noexcept;

      int descriptor() const noexcept;

    private:
      CompletionSignal wake_;
      std::atomic<bool> requested_{false};
    };

  }
}
