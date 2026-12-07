module telar.runtime.resources.clients.run_command;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void RunCommand::run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::RequestClientCommand& message) {
    Clients::requestCommand(clients, client.id, message);
  }

  void RunCommand::run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::CompleteClientCommand& message) {
    Clients::completeCommand(clients, client.id, message);
  }

}
