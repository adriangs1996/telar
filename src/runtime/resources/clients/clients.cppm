export module telar.runtime.resources.clients;

import std;
import telar.tbc;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.monitor;
import telar.wire.vocabulary;
import telar.wire.clients;
import telar.wire.history;
import telar.wire.html;
import telar.wire.layout;
import telar.runtime.state.memory.slot_store;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::clients {

  // The descriptors the clients' entries read: the socket clients connect to, a connection still
  // in its handshake, and an admitted client's connection.
  struct Listener {};

  struct Handshake {};

  struct Connection {};

  // A descriptor of the workers, ready once one of them answered.
  struct Replied {};

}

export namespace telar::runtime::resources {

  // Requests between clients. Each call is given the client table and the requester's identity, and
  // looks up the clients it reaches, as two elements of one Rust map are borrowed one after the other.
  class Clients {
  public:
    explicit Clients(tbc::mut_a<state::memory::Clients> clients) noexcept;

    // Notes that the client `sender` typed at `pane`, after every input before it.
    void noteInput(std::uint64_t sender, std::uint64_t pane) noexcept;

    [[nodiscard]] ClientSession* find(std::uint64_t identity) noexcept;

    // Sends a change of the history to the clients that watch it; one that cannot take it
    // refreshes on the next.
    void tellHistoryWatchers(const HistoryChanged& change) noexcept;

    static void tellHistoryWatchers(state::memory::Clients& clients, const HistoryChanged& change) noexcept;

    // Each client that watches the document `change` names. One a full queue leaves out finds the
    // gap in the document's revisions and reads it again.
    void tellHtmlWatchers(const HtmlChanged& change) noexcept;

    [[nodiscard]] const state::memory::Clients& table() const noexcept;

    // The sessions, for a resource that answers, attaches and tells its clients (workspaces): what
    // a session keeps of another resource is that resource's to write.
    [[nodiscard]] state::memory::Clients& sessions() noexcept;

    static void list(state::memory::Clients& clients, std::uint64_t requester_id, const QueryClients& request);

    static void detach(state::memory::Clients& clients, std::uint64_t requester_id, const DetachClient& request);

    static void requestCommand(state::memory::Clients& clients, std::uint64_t requester_id, const RequestClientCommand& request);

    static void completeCommand(state::memory::Clients& clients, std::uint64_t sender_id, const CompleteClientCommand& completion);

    static void requestFocus(const PaneStore& panes, state::memory::Clients& clients, std::uint64_t requester_id, const RequestPaneFocus& request);

    static void completeFocus(state::memory::Clients& clients, std::uint64_t sender_id, const CompletePaneFocus& completion);

    // Shows a notification on the interactive clients and tells the requester how many received it. The
    // confirmation takes its place in the requester's queue first, so a full queue refuses the request
    // before anything is shown; its count is filled in by offset once the clients are reached.
    static void notify(state::memory::Clients& clients, std::uint64_t requester_id, const ShowNotification& request);

    static std::uint8_t publish(state::memory::Clients& clients, const NotificationBody& body);

    static void abandon(state::memory::Clients& clients, std::uint64_t departed) noexcept;

  private:
    static void requireRole(const ClientSession& client, ClientRole expected);

    static bool routable(const ClientSession* client) noexcept;

    static ClientSession* resolve(state::memory::Clients& clients, ClientRoute target) noexcept;

    static ClientRoute route(const ClientSession& client) noexcept;

    static ClientSession* focusOrigin(state::memory::Clients& clients, std::uint64_t pane_id) noexcept;

    static void failAbandoned(ClientSession& client, std::uint64_t request_id) noexcept;

    tbc::mut_a<state::memory::Clients> clients_;
  };

}
