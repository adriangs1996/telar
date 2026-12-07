export module telar.runtime.resources.clipboard.read;

import telar.runtime.dispatch;
import telar.runtime.resources.clipboard;
import telar.runtime.state.memory.clients;
import telar.wire.clipboard;

export namespace telar::runtime::resources::clipboard {

  // Reads the runtime's clipboard.
  struct Read {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ReadRuntimeClipboard>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<HostClipboard<>>, dispatch::Reads<state::memory::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(HostClipboard<>& host, const state::memory::Clients& clients, state::memory::ClientSession& client, const telar::ReadRuntimeClipboard& message);
  };

}
