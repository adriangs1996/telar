export module telar.runtime.resources.shutdown.stop;

import telar.runtime.dispatch;
import telar.sys.process;
import telar.runtime.state.memory.shutdown;
import telar.wire.runtime;

export namespace telar::runtime::resources::shutdown {

  // Stops the runtime: a control client asks, or the process receives SIGTERM or SIGINT.
  struct Stop {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RuntimeStop>>, dispatch::OnSignal<SIGTERM>, dispatch::OnSignal<SIGINT>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Shutdown>>;

    [[tbc::hot_path]] static inline void run(state::memory::Shutdown& shutdown, const telar::RuntimeStop& /*message*/) {
      shutdown.requested = true;
    }

    [[tbc::hot_path]] static inline void run(state::memory::Shutdown& shutdown) {
      shutdown.requested = true;
    }
  };

}
