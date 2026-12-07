export module telar.runtime.resources.shutdown.stop;

import telar.runtime.dispatch;
import telar.wire.runtime;

export namespace telar::runtime::resources::shutdown {

  // Stops the runtime.
  struct Stop {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RuntimeStop>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
