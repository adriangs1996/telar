export module telar.runtime.resources.monitor.control_process;

import telar.runtime.dispatch;
import telar.wire.monitor;

export namespace telar::runtime::resources::monitor {

  // Signals a process or changes its priority.
  struct ControlProcess {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RequestProcessSignal>, dispatch::Control<telar::RequestProcessPriority>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
