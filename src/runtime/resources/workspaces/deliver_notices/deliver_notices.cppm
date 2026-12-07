export module telar.runtime.resources.workspaces.deliver_notices;

import std;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.workspaces;

export namespace telar::runtime::resources::workspaces {

  // Sends the clients the notices the workspaces queued.
  struct DeliverNotices {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::deliver>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Calls<resources::Clients>>;

    static void run(resources::Workspaces& workspaces, resources::Clients& clients, std::chrono::steady_clock::time_point now);
  };

}
