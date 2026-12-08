export module telar.runtime.resources.panes.stream_graphics;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.graphics;

export namespace telar::runtime::resources::panes {

  // The images a client's attached panes draw: how it takes them, the room it has for more, and a
  // fresh start when it lost track.
  struct StreamGraphics {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ConfigureGraphics, telar::GraphicsCredit, telar::RequestGraphicsSnapshot>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::ConfigureGraphics& request);

    static void run(state::memory::ClientSession& client, const telar::GraphicsCredit& request);

    static void run(state::memory::ClientSession& client, const telar::RequestGraphicsSnapshot& request);
  };

}
