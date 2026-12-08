export module telar.runtime.resources.clients.notify;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.clients;

export namespace telar::runtime::resources::clients {

  // Shows a notification in the windows.
  struct Notify {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ShowNotification>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::ShowNotification& message);
  };

}
