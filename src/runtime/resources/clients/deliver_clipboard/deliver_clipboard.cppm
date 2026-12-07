export module telar.runtime.resources.clients.deliver_clipboard;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.state.memory.clients;
import telar.runtime.resources.clipboard;

export namespace telar::runtime::resources::clients {

  // Answers the clients that asked for the host's clipboard, once the clipboard's reader read it.
  struct DeliverClipboard {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<clipboard::ClipboardRead>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::HostClipboard<>>, dispatch::Writes<state::memory::Clients>>;

    template <typename Clipboard>
    [[tbc::generic]] inline static void run(Clipboard& clipboard, state::memory::Clients& clients, clipboard::ClipboardRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      clipboard.collect(clients);
    }
  };

}
