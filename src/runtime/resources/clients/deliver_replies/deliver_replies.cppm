export module telar.runtime.resources.clients.deliver_replies;

import std;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.base.diagnostics;
import telar.runtime.resources.clients;
import telar.runtime.resources.clients.admission;
import telar.runtime.resources.limits;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::clients {

  // Hands on what the workers answered: the worktrees they probed, the changes of the history, and
  // each request's reply, announced to the resource that waits for it (WorkerAnswered) and sent to
  // the client that asked. A client the reply cannot reach is let go.
  struct DeliverReplies {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Replied>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Workers>, dispatch::Calls<resources::Limits>, dispatch::Writes<state::memory::Clients>, dispatch::Reads<PaneStore>, dispatch::Calls<dispatch::Of<resources::clients::Admission>>>;

    template <typename Workers, typename Admission, typename Announce>
    [[tbc::generic]] inline static void run(Workers& workers, resources::Limits& limits, state::memory::Clients& clients, const PaneStore& panes, Admission& admission, Replied /*source*/, std::uint64_t /*identity*/, const Event& /*event*/, const Announce& announce) {
      if (const auto failures = workers.takeHistoryFailures()) {
        limits.report(LimitReach{.name = "history.command_persistence", .noun = "failed events", .requested = failures, .route = "history"});
      }

      workers.collectWorktrees([&](const auto& result) {
        announce(result);
      });

      workers.collect([&](std::uint64_t client, ClientTag request, std::span<const Byte> payload) {
        announce(state::memory::events::WorkerAnswered{.client = client, .request = request, .payload = payload});
        deliver<Workers>(limits, clients, panes, admission, client, request, payload, announce);
      });

      if constexpr (requires { workers.collectHistoryChanges(announce); }) {
        workers.collectHistoryChanges(announce);
      }
    }

  private:
    // A reply the client that asked is sent; one a resource took is not.
    template <typename Workers, typename Admission, typename Announce>
    [[tbc::generic]] inline static void deliver(resources::Limits& limits, state::memory::Clients& clients, const PaneStore& panes, Admission& admission, std::uint64_t client_id, ClientTag request, std::span<const Byte> payload, const Announce& announce) {
      if (request == ClientTag::create_nvim_pane) {
        return;
      }

      if (request == ClientTag::report_agent_command) {
        if (payload.front() == static_cast<Byte>(ServerTag::request_failed)) {
          limits.report(LimitReach{.name = "history.command_persistence", .noun = "failed commands", .route = "history"});
        }

        return;
      }

      auto* client = clients.find(client_id);
      if (client == nullptr || client->connection.flags().closing) {
        return;
      }

      try {
        if (payload.front() == static_cast<Byte>(ServerTag::editor_opened)) {
          deliverEditor(panes, *client, payload);
        } else {
          const auto tag = static_cast<ServerTag>(payload.front());
          if (tag == ServerTag::history_results || tag == ServerTag::history_output || tag == ServerTag::history_stats_result || tag == ServerTag::history_command_stats || tag == ServerTag::history_workspaces || tag == ServerTag::command_suggestion) {
            client->connection.trySendPayload(payload);
          } else {
            client->connection.sendPayload(payload);
          }

          // An import sends its batches one after another on one connection, each once the last
          // is answered; any other history request is a control client's last.
          if (client->role == ClientRole::control && std::remove_cvref_t<Workers>::answersHistory(request) && request != ClientTag::import_history) {
            client->connection.flagsMut().closing = true;
          }

          if (request == ClientTag::open_editor) {
            client->editor_source = 0;
          }
        }

        admission.follow(*client);
      } catch (...) {
        announce(state::memory::events::ClientUnreachable{.client = client_id});
      }
    }

    // An opened editor reported to the client that asked, as failed unless it opened beside the
    // pane it was asked from.
    static void deliverEditor(const PaneStore& panes, state::memory::ClientSession& client, std::span<const Byte> payload);
  };

}
