export module telar.runtime.resources.agents.report;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.limits;
import telar.runtime.resources.worktrees;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.workers.background_executor;
import telar.config.runtime;
import telar.wire.agents;
import telar.wire.runtime;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // Takes an agent's report of what it is and does. A command it ran is kept by the history
  // (history/record_agent_command), once its pane is checked here.
  struct Report {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReportAgent>, dispatch::Control<telar::ReportAgentTitle>, dispatch::Control<telar::ReportAgentSession>, dispatch::Control<telar::ReportAgentProgress>, dispatch::Control<telar::ReportAgentCommand>>>;
    using Announces = dispatch::Announces<state::memory::events::AgentReported>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Agents>, dispatch::Reads<PaneStore>, dispatch::Reads<WorkspaceStore>, dispatch::Reads<AgentManifests>, dispatch::Calls<worktrees::Checkouts>, dispatch::Calls<resources::Limits>, dispatch::Passes<telar::ReportAgentCommand>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Pass, typename Announce>
    [[tbc::generic]] inline static void run(resources::Agents& agents, const PaneStore& panes, const WorkspaceStore& /*workspaces*/, const AgentManifests& /*manifests*/, worktrees::Checkouts& /*checkouts*/, resources::Limits& /*limits*/, Pass& /*pass*/, state::memory::ClientSession& client, const telar::ReportAgent& request, const Announce& announce) {
      const auto provider = agents.report(panes, client, request);

      announce(state::memory::events::AgentReported{.pane = request.pane_id, .provider = provider, .event = request.event});
    }

    template <typename Pass, typename Announce>
    [[tbc::generic]] inline static void run(resources::Agents& agents, const PaneStore& panes, const WorkspaceStore& /*workspaces*/, const AgentManifests& /*manifests*/, worktrees::Checkouts& /*checkouts*/, resources::Limits& /*limits*/, Pass& /*pass*/, state::memory::ClientSession& client, const telar::ReportAgentTitle& request, const Announce& /*announce*/) {
      agents.reportTitle(panes, client, request);
    }

    template <typename Pass, typename Announce>
    [[tbc::generic]] inline static void run(resources::Agents& agents, const PaneStore& panes, const WorkspaceStore& /*workspaces*/, const AgentManifests& /*manifests*/, worktrees::Checkouts& /*checkouts*/, resources::Limits& /*limits*/, Pass& /*pass*/, state::memory::ClientSession& client, const telar::ReportAgentSession& request, const Announce& /*announce*/) {
      agents.reportSession(panes, client, request);
    }

    template <typename Pass, typename Announce>
    [[tbc::generic]] inline static void run(resources::Agents& agents, const PaneStore& panes, const WorkspaceStore& /*workspaces*/, const AgentManifests& /*manifests*/, worktrees::Checkouts& checkouts, resources::Limits& limits, Pass& /*pass*/, state::memory::ClientSession& client, const telar::ReportAgentProgress& request, const Announce& /*announce*/) {
      if (!agents.reportProgress(panes, checkouts, client, request)) {
        tooManyTasks(limits);
      }
    }

    template <typename Pass, typename Announce>
    [[tbc::generic]] inline static void run(resources::Agents& agents, const PaneStore& panes, const WorkspaceStore& workspaces, const AgentManifests& manifests, worktrees::Checkouts& /*checkouts*/, resources::Limits& /*limits*/, Pass& pass, state::memory::ClientSession& client, const telar::ReportAgentCommand& request, const Announce& /*announce*/) {
      const auto& pane = agents.validateCommand(panes, manifests, client, request);
      const auto* workspace = workspaces.find(pane.location.workspace.id);

      pass(client, request, RequestContext{.location = pane.location, .history_session = pane.history_session, .workspace_path = workspace == nullptr ? std::string_view{} : std::string_view{workspace->path}, .received_at_ms = client.deferred_report.reportTime().milliseconds});
      client.connection.send(RequestCompleted{.request_id = request.request_id});
    }

    // Tells that an agent's progress named more tasks than it keeps.
    static void tooManyTasks(resources::Limits& limits);
  };

}
