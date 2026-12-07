export module telar.runtime.resources.shutdown.stop;

import telar.runtime.dispatch;
import telar.runtime.state.memory.shutdown;
import telar.wire.runtime;

export namespace telar::runtime::resources::shutdown {

  // Stops the runtime.
  struct Stop {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RuntimeStop>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Shutdown>>;

    [[tbc::hot_path]] static inline void run(Access access, const telar::RuntimeStop& /*message*/) {
      access.write<state::memory::Shutdown>().requested = true;
    }
  };

}
