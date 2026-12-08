export module telar.runtime.resources.clients.run_command;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.clients;

export namespace telar::runtime::resources::clients {

  // Asks a window to run a command, and hears that it did.
  struct RunCommand {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RequestClientCommand>, telar::CompleteClientCommand>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::RequestClientCommand& message);
    static void run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::CompleteClientCommand& message);
  };

}
