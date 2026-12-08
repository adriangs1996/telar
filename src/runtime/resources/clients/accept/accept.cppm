export module telar.runtime.resources.clients.accept;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.clients;
import telar.runtime.resources.clients.admission;
import telar.runtime.state.memory.clients;

export namespace telar::runtime::resources::clients {

  // Takes the connections waiting on the socket clients connect to and starts their handshake.
  struct Accept {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Listener>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::clients::Admission>>, dispatch::Reads<state::memory::Clients>>;

    template <typename Admission>
    [[tbc::generic]] inline static void run(Admission& admission, const state::memory::Clients& clients, Listener /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      admission.accept(clients.size());
    }
  };

}
