module telar.gui.application;

import std;

import :access;
import :nvim;
import telar.gui.features.activity;
import telar.gui.features.notifications;
import telar.gui.foundation.agents;
import telar.gui.foundation.model;
import telar.wire.agents;
import telar.base.ds;

namespace telar::gui::application::activity {
  namespace {

    // The agent's turn is done in a workspace git says has changes: its card offers the review.
    bool reviewable(const Session& session, const Agent<Memory>& agent) noexcept {
      if (agent.status != AgentStatus::done || agent.location.workspace.kind != WorkspaceLocation::Kind::workspace) {
        return false;
      }

      return std::ranges::any_of(session.workspaces(), [&](const auto& workspace) {
        return workspace.dirty && sameWorkspace(agent.location.workspace, workspace.location);
      });
    }

  }

  bool chooseAgent(Session& session, std::uint64_t pane_id, std::uint64_t generation) {
    if (features::activity::find(session.agents(), pane_id, generation) == nullptr) {
      return false;
    }

    workbench::visit(session, pane_id, generation);

    return true;
  }

  bool choosePane(Session& session, std::uint64_t pane_id, std::uint64_t generation) {
    if (Access::paneList(session).find(pane_id, generation) == nullptr) {
      return false;
    }

    workbench::visit(session, pane_id, generation);

    return true;
  }

  bool review(Session& session, std::uint64_t pane_id, ds::Option<std::uint64_t> generation) {
    const auto* agent = features::activity::find(session.agents(), pane_id, generation);
    if (agent == nullptr) {
      return false;
    }

    const auto acknowledgement = AcknowledgeAgent{.pane_id = agent->pane_id, .pane_generation = agent->pane_generation};
    const bool done = agent->status == AgentStatus::done;

    workbench::visit(session, pane_id, generation);

    // shortcut: a pane in another workspace is only gone to, as that opens later; Review again then.
    const auto* pane = findPane(session.panes, pane_id);
    if (pane == nullptr || !session.active_tab || !sameTab(pane->location, *session.active_tab) || !nvim::review(session, pane_id, "uncommitted", {})) {
      return false;
    }

    if (done) {
      session.link.send(acknowledgement);
    }

    return true;
  }

  void acknowledge(Session& session) {
    if (!session.presented()) {
      return;
    }

    const auto* active = activeTab(session.tabs, session.active_tab);
    if (active == nullptr) {
      return;
    }

    const auto* agent = features::activity::focused(session.agents(), *active);
    const auto focused = agent == nullptr ? ds::none : ds::Option{FocusedAgent{.pane_id = agent->pane_id, .pane_generation = agent->pane_generation, .status = agent->status}};

    if (const auto request = Access::agentAcknowledgement(session).take(focused)) {
      session.link.send(*request);
    }
  }

  Change receive(Session& session, const AgentSnapshot& message) {
    const auto now_ns = Access::now(session);
    if (!session.agent_list.apply(message, now_ns)) {
      return Change::none;
    }

    peek::follow(session);
    acknowledge(session);
    auto& agents = session.agent_list;

    features::notifications::AgentAlerts::publish(agents.statusChanges(), [&](const AgentStatusChange& change) {
      const auto* agent = features::activity::find(agents.entries(), change.pane_id, change.pane_generation);

      return agent == nullptr ? AgentCardLabels::generic_name : AgentCardLabels::title({}, agent->display_name);
    },
        [&](features::notifications::NotificationInput input) {
          const auto* agent = input.target.kind == NotificationTarget::Kind::pane ? features::activity::find(agents.entries(), input.target.id, ds::none) : nullptr;

          if (agent != nullptr && reviewable(session, *agent)) {
            input.target.kind = NotificationTarget::Kind::review;
          }

          notifications::publish(session, input, now_ns);
        });

    return Change::model;
  }

  Change receive(Session& session, const PaneList& message) {
    return Access::paneList(session).apply(message, Access::now(session)) ? Change::model : Change::none;
  }

  Change receive(Session& session, const PaneFacts& message) {
    return Access::paneList(session).apply(message) ? Change::model : Change::none;
  }

}
