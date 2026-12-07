module telar.runtime.resources.clients.run_command;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void RunCommand::run(Access access, const telar::RequestClientCommand& message) {
    Clients::requestCommand(access.write<state::memory::Clients>(), access.client<state::memory::ClientSession>().id, message);
  }

  void RunCommand::run(Access access, const telar::CompleteClientCommand& message) {
    Clients::completeCommand(access.write<state::memory::Clients>(), access.client<state::memory::ClientSession>().id, message);
  }

}
