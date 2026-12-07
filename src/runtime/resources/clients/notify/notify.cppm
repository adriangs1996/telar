export module telar.runtime.resources.clients.notify;

import telar.runtime.dispatch;
import telar.wire.clients;

export namespace telar::runtime::resources::clients {

  // Shows a notification in the windows.
  struct Notify {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ShowNotification>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
