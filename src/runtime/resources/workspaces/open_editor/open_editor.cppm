export module telar.runtime.resources.workspaces.open_editor;

import std;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.platform.error;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.editor.opening;
import telar.runtime.resources.editor.prepare;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.nvim;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Places the editor pane the editor's worker prepared, in a tab of its own or beside a tab's
  // panes; a refusal goes to the client that asked. The request it was kept as is taken from the
  // editor's openings (resources::editor::Opening::take).
  struct OpenEditor {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::WorkerAnswered>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::Calls<editor::Opening>>;

    // The editor's worker answered an editor pane's request.
    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, editor::Opening& openings, const state::memory::events::WorkerAnswered& answer) noexcept {
      if (answer.request == ClientTag::create_nvim_pane) {
        run(workspaces, model, panes, clients, openings, editor::Answered{.client = answer.client, .payload = answer.payload});
      }
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, editor::Opening& openings, const editor::Answered& answer) noexcept {
      const auto prepared = answer.payload.front() == EncodedReply<ConcurrentMemory>::handed_back ? editor::Prepared::read(answer.payload.subspan(1)) : ds::none;
      // The request the reply names: what was prepared, or what the worker refused.
      std::uint64_t request_id = 0;

      try {
        request_id = prepared ? prepared->request_id : Codec::decode<RequestFailed>(answer.payload).request_id;
      } catch (const std::exception&) {
        return;
      }

      const auto kept = openings.take(answer.client, request_id);
      auto* client = clients.find(answer.client);
      if (!kept || client == nullptr || client->connection.flags().closing) {
        return;
      }

      if (!prepared) {
        client->connection.sendPayload(answer.payload);
        return;
      }

      ds::Array<std::string_view, max_nvim_files> names{};

      try {
        workspaces.createEditor(model, panes, clients.sessions(), {.client_id = answer.client, .request = editor::Opening::Kept::request(*kept, names)}, *prepared);
      } catch (const RequestError& error) {
        fail(clients, answer.client, request_id, error.code(), error.what());
      } catch (const SystemError& error) {
        fail(clients, answer.client, request_id, FailureCode::spawn_failed, error.what());
      } catch (const std::bad_alloc&) {
        fail(clients, answer.client, request_id, FailureCode::resource_limit, "Runtime memory or capacity limit reached");
      } catch (const std::exception& error) {
        fail(clients, answer.client, request_id, FailureCode::invalid_request, error.what());
      }
    }

    // Tells client `client` its request failed, if it is still here.
    static void fail(resources::Clients& clients, std::uint64_t client, std::uint64_t request_id, FailureCode code, std::string_view message);
  };

}
