module telar.runtime.resources.review;

import std;
import telar.base.diagnostics;
import telar.base.text.json;
import telar.config.core;
import telar.runtime.state.memory.slot_store;
import telar.runtime.terminal.command_capture.tracker;
import telar.wire.agents;
import telar.wire.content;
import telar.wire.review;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::resources {

  Review::Review(tbc::mut_a<ConcurrentMemory> memory, const review::ReviewOptions& options)
      : memory_(memory),
        worker_(memory, options) {}

  Review::Reviewer::Reviewer(ConcurrentMemory& memory)
      : label(memory),
        program(memory) {}

  int Review::descriptor() const noexcept {
    return worker_.descriptor();
  }

  bool Review::submit(review::ReviewRequest&& request, const Sight& sight) {
    request.now = static_cast<std::uint64_t>(wallMilliseconds());
    // A comment's pane names who wrote it: its agent's provider, or `agent`.
    if (const auto* pane = request.author_pane != 0 ? sight.panes.find(request.author_pane) : nullptr) {
      if (const auto* agent = sight.agents.find(pane->id, pane->generation)) {
        const auto* manifest = sight.manifests.find(agent->provider);

        request.author.assign(manifest != nullptr ? manifest->name.view() : describeProvider(agent->provider).name);
      }
    } else {
      request.author_pane = 0;
    }

    for (const auto* worktree : sight.worktrees.items()) {
      if (worktree == nullptr) {
        continue;
      }

      auto& entry = request.worktrees.emplace(request.worktrees.memory());

      entry.path.assign(worktree->path.view());
      entry.branch.assign(worktree->branch.view());
      entry.title.assign(worktree->title.view());
      entry.base.assign(worktree->base.view());
    }

    for (const auto& agent : sight.agents.registry().records()) {
      const auto* pane = sight.panes.find(agent->pane);

      if (pane == nullptr || pane->generation != agent->generation) {
        continue;
      }

      const auto* manifest = sight.manifests.find(agent->provider);
      auto& entry = request.agents.emplace(request.agents.memory());

      entry.pane = pane->id;
      entry.generation = pane->generation;
      entry.provider.assign(manifest != nullptr ? manifest->name.view() : describeProvider(agent->provider).name);
      entry.status.assign(agentStatusName(agent->status));
      entry.directory.assign(pane->cwd.view());
      entry.last_event.assign(agent->event.view());
    }

    addEvidence(request, sight.panes);
    return worker_.request(std::move(request));
  }

  void Review::addEvidence(review::ReviewRequest& request, const PaneStore& panes) {
    // Each shell's last build or test command that ended, for the review's evidence: the blocks
    // it keeps, newest first, read only when asked.
    // shortcut: only blocks still in the scrollback count, so `clear` forgets a run; keep each pane's last one if that matters.
    ds::Array<CommandBlockRecord, PaneBlocks::capacity> blocks; // NOLINT(cppcoreguidelines-pro-type-member-init): records writes each block it counts before it is read

    for (const auto* pane : panes.items()) {
      if (pane == nullptr) {
        continue;
      }

      const auto* terminal = pane->template as<TerminalBody>();
      if (terminal == nullptr || !terminal->blocks) {
        continue;
      }

      for (const auto& block : terminal->blocks->records(blocks) | std::views::reverse) {
        const bool ended = block.state == CommandBlockState::succeeded || block.state == CommandBlockState::failed || (block.state == CommandBlockState::interrupted && block.status != 0);

        // A command of a remote shell ran on another machine's files.
        if (!ended || block.nest == CommandBlockNest::inside || !review::buildsOrTests(block.command)) {
          continue;
        }

        auto& entry = request.commands.emplace(request.commands.memory());

        entry.command.assign(block.command);
        entry.directory.assign(block.directory.empty() ? pane->cwd.view() : block.directory);
        entry.exit_code = block.status;
        entry.finished = static_cast<std::uint64_t>(std::max<std::int64_t>(0, block.started_ms)) + block.duration_ms;
        break;
      }
    }
  }

  review::ReviewRequest Review::finishedTurn(const AgentSoundNotification& sound) {
    review::ReviewRequest request{memory_};

    request.kind = review::ReviewRequestKind::finished;
    ds::formatTo(request.text, R"({{"pane":{},"generation":{}}})", sound.pane_id, sound.pane_generation);
    return request;
  }

  bool Review::agentsChanged(const Sight& sight, std::uint64_t workspace_revision, ds::String<ConcurrentMemory>& json) {
    // A pane added or moved changes the workspaces: an editor made since is told too.
    if (sight.agents.revision() == editors_agents_revision_ && workspace_revision == editors_workspace_revision_) {
      return false;
    }

    editors_agents_revision_ = sight.agents.revision();
    editors_workspace_revision_ = workspace_revision;
    json.assign("[");
    bool first = true;

    for (const auto& agent : sight.agents.registry().records()) {
      const auto* pane = sight.panes.find(agent->pane);

      if (pane == nullptr || pane->generation != agent->generation) {
        continue;
      }

      const auto* manifest = sight.manifests.find(agent->provider);

      constexpr std::size_t id_digits = 20;
      ds::Array<char, id_digits> id{};
      const auto written = std::to_chars(id.dataMut(), std::to_address(id.viewMut().end()), pane->id);

      json.append(first ? R"({"pane":)" : R"(,{"pane":)");
      json.append(std::string_view{id.data(), written.ptr});
      json.append(R"(,"provider":)");
      appendJsonText(json, manifest != nullptr ? manifest->name.view() : describeProvider(agent->provider).name);
      json.append(R"(,"status":)");
      appendJsonText(json, agentStatusName(agent->status));
      json.append(R"(,"blocked":)");
      appendJsonText(json, agentBlockedReasonName(agent->blocked_reason));
      json.append(R"(,"event":)");
      appendJsonText(json, agent->event.view());
      ds::formatTo(json, R"(,"generation":{})", pane->generation);
      json.append(R"(,"directory":)");
      appendJsonText(json, pane->cwd.view());
      json.append("}");
      first = false;
    }

    json.append("]");
    return true;
  }

  void Review::tellInteractive(state::memory::Clients& clients, const review::ReviewResult& result) {
    if (!result.changed.empty()) {
      for (auto* client : clients.items()) {
        if (client != nullptr && client->role == ClientRole::interactive) {
          client->connection.send(ReviewChanged{.root = result.changed.view()});
        }
      }
    }

    if (!result.notification.empty()) {
      for (auto* client : clients.items()) {
        if (client != nullptr && client->role == ClientRole::interactive) {
          client->connection.sendPayload(result.notification.view());
        }
      }
    }
  }

  bool Review::next(const review::ReviewResult& result, const PaneStore& panes, review::ReviewRequest& request) {
    const auto* editor = result.next.empty() ? nullptr : panes.find(result.pane);
    if (editor == nullptr) {
      return false;
    }

    request.kind = review::ReviewRequestKind::editor;
    request.pane = editor->id;
    request.text.assign(result.next.view());
    request.path.assign(editor->cwd.view());
    return true;
  }

  void Review::noteWrite(const PaneStore& panes, std::uint64_t pane_id, std::string_view event) {
    const auto written = review::writtenPath(event);
    const auto* pane = written.empty() ? nullptr : panes.find(pane_id);

    if (pane == nullptr) {
      return;
    }

    review::ReviewRequest request{memory_};

    request.kind = review::ReviewRequestKind::wrote;
    ds::formatTo(request.text, R"({{"pane":{},"generation":{}}})", pane->id, pane->generation);
    request.path.assign(pane->cwd.view());
    request.file.assign(written);
    // A write the worker has no room for is a hunk it cannot give a turn: no one is told.
    static_cast<void>(worker_.request(std::move(request)));
  }

  ds::String<ConcurrentMemory> Review::noticeJson(std::string_view message) const {
    ds::String<ConcurrentMemory> json{memory_, R"({"kind":"notify","message":)"};

    appendJsonText(json, message);
    json.append(R"(,"level":"warn"})");
    return json;
  }

  review::ReviewRequest Review::delivered(std::uint64_t editor, std::uint64_t pane, const review::ReviewDelivery& delivery, const PaneStore& panes) { // NOLINT(bugprone-easily-swappable-parameters): the editor that asked, then the pane the review went to
    ds::String<ConcurrentMemory> receiver{memory_};
    review::ReviewRequest request{memory_};

    ds::formatTo(receiver, "{} · pane {}", delivery.provider.view(), pane);
    request.kind = review::ReviewRequestKind::delivered;
    request.pane = editor;
    request.text.assign(delivery.receipt.view().substr(0, delivery.receipt.size() - 1));
    request.text.append(R"(,"to":)");
    appendJsonText(request.text, receiver.view());
    if (const auto* agent = panes.find(pane)) {
      ds::formatTo(request.text, R"(,"agent":{},"generation":{})", agent->id, agent->generation);
    }

    request.text.push('}');
    return request;
  }

  bool Review::reviewer(std::uint64_t editor, const review::ReviewDelivery& delivery, const Sight& sight, Reviewer& reviewer) {
    bool known = false;

    for (const auto& entry : sight.manifests.entries()) {
      if (entry.name.view() == delivery.program.view() && !entry.process_names.entries().empty()) {
        reviewer.label.assign(entry.name.view());
        reviewer.program.assign(entry.process_names.entries()[0].view());
        known = true;
      }
    }

    if (!known) {
      return false;
    }

    reviewer.workspace = telar::runtime::requirePane(sight.panes, editor).location.workspace.id;
    for (const auto* worktree : sight.worktrees.items()) {
      if (worktree != nullptr && worktree->path.view() == delivery.directory.view() && worktree->workspace) {
        reviewer.workspace = *worktree->workspace;
      }
    }

    return true;
  }

  ds::String<ConcurrentMemory> Review::refusal(FailureCode code, const review::ReviewDelivery& delivery) const {
    ds::String<ConcurrentMemory> message{memory_};

    if (code == FailureCode::pane_focused || code == FailureCode::agent_blocked) {
      ds::formatTo(message, "{} · pane {}{}", delivery.provider.view(), delivery.pane, code == FailureCode::pane_focused ? " is focused in a window; comments stay pending." : " is waiting for a decision; comments stay pending.");
    } else {
      message.assign("That agent's pane changed; pick again.");
    }

    return message;
  }

}
