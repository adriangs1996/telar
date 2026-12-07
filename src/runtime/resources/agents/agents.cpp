module;
#include "telar_platform/trace_macro.hpp"

module telar.runtime.resources.agents;

import telar.config.core;
import telar.runtime.agents.observation.processor;
import telar.runtime.state.memory.slot_store;
import telar.wire.worktrees;

namespace telar::runtime {

  namespace {

    constexpr std::int64_t milliseconds_per_second = 1000;

    struct ResolvedAgentLocation {
      const Pane* pane;
      const Workspace* workspace;
      const Tab* tab;
      std::uint16_t pane_index;
    };

    tbc::val_a<ds::Option<ResolvedAgentLocation>> resolveAgentLocation(tbc::ref_a<RuntimeModel> model, const Agent& agent) noexcept {
      const auto* pane = model.panes.find(agent.pane);
      if (pane == nullptr || pane->generation != agent.generation || agent.sequence == 0) {
        return ds::none;
      }

      const auto* workspace = model.workspaces.find(pane->location.workspace.id);
      const auto* tab = workspace != nullptr ? workspace->tab(pane->location.tab_id) : nullptr;
      if (tab == nullptr) {
        return ds::none;
      }

      const auto panes = tab->panes.view();
      const auto position = std::ranges::find(panes, pane->id);
      if (position == panes.end()) {
        return ds::none;
      }

      return ResolvedAgentLocation{
          .pane = pane,
          .workspace = workspace,
          .tab = tab,
          .pane_index = static_cast<std::uint16_t>(position - panes.begin() + 1),
      };
    }

  }

  void DescriptionQueue::enable(bool enabled) noexcept {
    descriptions_enabled_ = enabled;
  }

  bool DescriptionQueue::enabled() const noexcept {
    return descriptions_enabled_;
  }

  std::size_t DescriptionQueue::pending(const AgentRegistry<ConcurrentMemory>& agents) noexcept {
    return static_cast<std::size_t>(std::ranges::count_if(agents.records(), [](const auto& entry) {
      return entry->hasPendingDescription();
    }));
  }

  void DescriptionQueue::project(std::size_t pending, Agent& agent) noexcept {
    if (descriptions_enabled_ && agent.description_phase == DescriptionPhase::waiting_work && pending < description_queue_capacity) {
      agent.queueDescription();
    }
  }

  ds::Option<DescriptionRequest> DescriptionQueue::nextDescription(AgentRegistry<ConcurrentMemory>& agents) {
    std::size_t pending = 0;

    for (const auto& agent : agents.records()) {
      if (agent->description_phase == DescriptionPhase::running) {
        return ds::none;
      }

      pending += static_cast<std::size_t>(agent->hasPendingDescription());
    }

    // The registry learns of the change once its records are no longer borrowed.
    bool queued = false;

    for (auto& agent : agents.recordsMut()) {
      if (pending < description_queue_capacity && agent.getMut().queueDescription()) {
        ++pending;
        queued = true;
      }
    }

    if (queued) {
      agents.changed();
    }

    bool failed = false;
    ds::Option<DescriptionRequest> request;

    for (auto& agent : agents.recordsMut()) {
      if (agent->description_phase != DescriptionPhase::queued) {
        continue;
      }

      try {
        auto query = agent->description_capture.normalized();

        agent.getMut().description_capture.clear();
        agent.getMut().description_phase = DescriptionPhase::running;
        agent.getMut().description_revision = ++description_revision_;
        request = DescriptionRequest{.identity = {.pane = agent->pane, .generation = agent->generation, .session = agent->session_id, .revision = agent->description_revision}, .query = std::move(query)};
        break;
      } catch (const EncodingError&) {
        agent.getMut().description_capture.clear();
        agent.getMut().description_phase = DescriptionPhase::failed;
        agent.getMut().title_state = AgentTitleState::failed;
        failed = true;
      }
    }

    if (failed) {
      agents.changed();
    }

    return request;
  }

  ds::Option<HistorySessionTitle> DescriptionQueue::completeDescription(AgentRegistry<ConcurrentMemory>& agents, const DescriptionResult& result) {
    auto* agent = agents.findMut(result.identity.pane, result.identity.generation);
    if (agent == nullptr || agent->description_phase != DescriptionPhase::running || agent->session_id != result.identity.session || agent->description_revision != result.identity.revision) {
      return ds::none;
    }

    HistorySessionTitle finished{.session = agent->session_id};

    if (result.status == DescriptionStatus::success) {
      try {
        finished.title = normalizeDescriptionTitle(result.title.view());
        finished.source = AgentTitleSource::generated;
        finished.state = AgentTitleState::ready;
      } catch (const EncodingError&) { // NOLINT(bugprone-empty-catch): a title that does not normalize leaves the description failed, as below
      }
    }

    if (finished.state == AgentTitleState::ready) {
      agent->title = finished.title;
      agent->title_source = finished.source;
      agent->finishTitleCapture();
    } else {
      agent->description_phase = DescriptionPhase::failed;
    }

    agent->title_state = finished.state;
    agents.changed();
    return finished;
  }

  void AgentSnapshotBuilder::publish(ClientSession& client, const RuntimeModel& model, const AgentRegistry<ConcurrentMemory>& registry) {
    // The entries view the model, the registry and these texts only while the snapshot is sent.
    ds::Array<AgentSnapshotEntry, AgentRegistry<ConcurrentMemory>::capacity> entries;
    auto& directories = directories_;
    auto& placeholders = placeholders_;
    // Which entries show their manifest's placeholder: the texts are lent once every one is written,
    // as Rust lends no element of an array it still indexes mutably.
    ds::Array<bool, AgentRegistry<ConcurrentMemory>::capacity> placeholder_titles{};
    std::size_t count = 0;
    const auto now = wallMilliseconds();

    for (const auto& agent : registry.records()) {
      const auto located = resolveAgentLocation(model, *agent);
      if (!located) {
        continue;
      }

      const auto* pane = located->pane;
      const auto* workspace = located->workspace;
      const auto* tab = located->tab;
      if (pane == nullptr || workspace == nullptr || tab == nullptr) {
        continue;
      }

      auto provider = describeProvider(agent->provider);
      std::string_view icon;
      const auto* manifest = model.manifests.find(agent->provider);
      if (manifest != nullptr) {
        FixedText<title_bytes> generated;

        placeholders.atMut(count).assign(manifest->placeholderTitle(generated));
        provider = {.name = manifest->name.view(), .display_name = manifest->displayName(), .attachments = manifest->attachments};
        icon = manifest->icon.view();
      }

      labelDirectory(directories.atMut(count), pane->cwd);

      const bool terminal_title = agent->title_source == AgentTitleSource::telar && !programTitle(*pane).text.empty();
      const bool placeholder_title = !terminal_title && agent->title.view().empty();
      auto session_title = placeholder_title ? provider.placeholder : agent->title.view();
      auto title_source = agent->title_source;

      if (terminal_title) {
        session_title = utf8Prefix(programTitle(*pane).text, title_bytes);
        title_source = AgentTitleSource::terminal;
      }

      placeholder_titles.atMut(count) = placeholder_title && manifest != nullptr;
      entries.atMut(count) = {
          .pane_id = pane->id,
          .pane_generation = pane->generation,
          .location = pane->location,
          .pane_index = located->pane_index,
          .process_id = static_cast<std::uint32_t>(agent->process_identity ? agent->process_identity->pid : pane->process_id),
          .session_id = agent->session_id,
          .workspace_label = utf8Prefix(workspace->displayName(), label_bytes),
          .tab_label = tab->label,
          .session_title = session_title,
          .title_source = title_source,
          .title_state = agent->title_state,
          .provider = agent->provider,
          .provider_name = provider.name,
          .display_name = provider.display_name,
          .icon = icon,
          .attachments = provider.attachments,
          .status = agent->status,
          .blocked_reason = agent->blocked_reason,
          .last_event = agent->event.view(),
          .status_age_s = static_cast<std::uint32_t>(std::clamp<std::int64_t>((now - agent->changed_at) / milliseconds_per_second, 0, std::numeric_limits<std::uint32_t>::max())),
          .source = agent->source,
          .authority = agent->authority,
          .confidence = agent->confidence,
          .sequence = agent->sequence,
          .observed_at_ms = agent->observed_at,
          .expires_at_ms = agent->expires_at,
          .work_tree = agent->worktree,
          .final_message = agent->progress.finalMessage(),
          .plan_done = agent->progress.done(),
          .plan_total = agent->progress.total(),
          .plan_step = agent->progress.step(),
      };

      ++count;
    }

    for (std::size_t index = 0; index < count; ++index) {
      entries.atMut(index).cwd_label = directories[index].view();
      if (placeholder_titles[index]) {
        entries.atMut(index).session_title = placeholders[index].view();
      }
    }

    client.connection.send(AgentSnapshot{.revision = registry.revision() + model.workspaceRevision(), .entries = std::span{entries}.first(count)});
    client.agent_revision = registry.revision();
    client.agent_workspace_revision = model.workspaceRevision();
  }

  AgentService::AgentService(ConcurrentMemory& memory)
      : agents_(memory) {}

  void AgentService::enableDescriptions(bool enabled) noexcept {
    descriptions_.enable(enabled);
  }

  void AgentService::observeInput(const Pane& pane, std::span<const Byte> bytes) {
    if (descriptions_.enabled()) {
      if (auto* agent = agents_.findMut(pane.id, pane.generation)) {
        agent->observeInput(bytes);
      }
    }
  }

  ds::Option<DescriptionRequest> AgentService::nextDescription() {
    return descriptions_.nextDescription(agents_);
  }

  ds::Option<HistorySessionTitle> AgentService::completeDescription(const DescriptionResult& result) {
    return DescriptionQueue::completeDescription(agents_, result);
  }

  AgentProvider AgentService::report(RuntimeModel& model, ClientSession& client, const ReportAgent& request) {
    auto& pane = authorize(model.panes, client, request.pane_id, request.pane_generation, request.provider);
    auto* existing = agents_.findMut(pane.id, pane.generation);
    if (existing == nullptr && request.state == AgentReportState::continuing) {
      client.connection.send(RequestCompleted{.request_id = request.request_id});
      return request.provider;
    }

    if (existing == nullptr) {
      existing = &ensure(pane);
    }

    auto& agent = *existing;
    const auto previous = agent.status;
    const auto previous_watch = agent.file_watch.revision;
    const bool changed = agent.report(request, client.deferred_report.reportTime());

    if (agent.file_watch.revision != previous_watch) {
      agent.file_watch.revision = ++session_watch_revision_;
      has_session_files_ = true;
    }

    if (changed) {
      if (alerts(agent, previous)) {
        sounds_.push(agent);
      }

      projected(agent.pane, agent.generation);
    }

    client.connection.send(RequestCompleted{.request_id = request.request_id});
    if (request.provider != AgentProvider::unknown) {
      return request.provider;
    }

    // A report that names no provider is by the one that claimed the pane.
    return agent.provider != AgentProvider::unknown ? agent.provider : agent.evidence.reporter;
  }

  void AgentService::reportSession(RuntimeModel& model, ClientSession& client, const ReportAgentSession& request) {
    auto& pane = require(model.panes, request.pane_id, request.pane_generation);

    ensure(pane).setSession(request.session);
    agents_.changed();
    client.connection.send(RequestCompleted{.request_id = request.request_id});
  }

  void AgentService::reportTitle(RuntimeModel& model, ClientSession& client, const ReportAgentTitle& request) {
    auto& pane = authorize(model.panes, client, request.pane_id, request.pane_generation, request.provider);
    auto& agent = ensure(pane);

    agent.evidence.claim(request.provider);
    if (agent.reportTitle(request.title)) {
      agents_.changed();
    }

    client.connection.send(RequestCompleted{.request_id = request.request_id});
  }

  ds::Option<SessionFileRequest> AgentService::nextSessionFile(std::chrono::steady_clock::time_point now) const {
    if (!has_session_files_) {
      return ds::none;
    }

    const Agent* selected = nullptr;

    for (const auto& agent : agents_.records()) {
      const auto& watch = agent->file_watch;
      if (watch.path.view().empty() || now - watch.checked_at < std::chrono::seconds{1}) {
        continue;
      }

      if (selected == nullptr || watch.checked_at < selected->file_watch.checked_at) {
        selected = &agent.get();
      }
    }

    return selected == nullptr ? ds::none : ds::Option{SessionFileRequest{.pane = selected->pane, .generation = selected->generation, .watch = selected->file_watch}};
  }

  void AgentService::completeSessionFile(const SessionFileResult& result, std::chrono::steady_clock::time_point now) {
    auto* agent = agents_.findMut(result.request.pane, result.request.generation);
    if (agent == nullptr) {
      return;
    }

    auto& watch = agent->file_watch;
    const auto& requested = result.request.watch;
    if (watch.revision != requested.revision || watch.path.view() != requested.path.view() || watch.session.view() != requested.session.view()) {
      return;
    }

    watch.checked_at = now;
    watch.offset = result.offset;
    if (result.title && watch.remember(result.title->view())) {
      try {
        if (agent->reportTitle(result.title->view())) {
          agents_.changed();
        }
      } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): a title the agent cannot keep leaves the one it has
      }
    }
  }

  bool AgentService::reportProgress(RuntimeModel& model, ClientSession& client, const ReportAgentProgress& request) {
    auto& pane = authorize(model.panes, client, request.pane_id, request.pane_generation, request.provider);
    auto& agent = ensure(pane);

    agent.evidence.claim(request.provider);
    const bool applied = agent.progress.apply(request);

    if (!request.cwd.empty()) {
      const auto* worktree = model.worktrees.containing(request.cwd);
      if (worktree != nullptr) {
        agent.worktree = worktree->id;
      } else if (!request.work_tree_path.empty()) {
        const auto branch = request.work_tree_branch.empty() ? request.work_tree_path.substr(request.work_tree_path.rfind('/') + 1) : request.work_tree_branch;
        const auto result = model.worktrees.registerEntry(RegisterWorktree{.source = model.worktrees.sourceFor(pane.location.workspace.id), .created_by = pane.id, .origin = WorktreeOrigin::external, .path = request.work_tree_path, .branch = branch});

        agent.worktree = result.worktree;
        ++model.workspace_revision;
      } else {
        agent.worktree = 0;
      }
    }

    agents_.changed();
    client.connection.send(RequestCompleted{.request_id = request.request_id});
    return applied;
  }

  tbc::mut_a<Pane> AgentService::validateCommand(tbc::mut_a<RuntimeModel> model, ClientSession& client, const ReportAgentCommand& request) {
    return authorize(model.panes, client, request.pane_id, request.pane_generation, model.manifests.named(request.provider));
  }

  void AgentService::acknowledge(const AcknowledgeAgent& request) noexcept {
    if (auto* agent = agents_.findMut(request.pane_id, request.pane_generation); agent != nullptr && agent->status == AgentStatus::done) {
      agent->acknowledged = true;
      if (agent->project(wallMilliseconds())) {
        projected(agent->pane, agent->generation);
      }
    }
  }

  bool AgentService::focused(const Clients& clients, const ClientLayouts& layouts, std::uint64_t pane) noexcept {
    return std::ranges::any_of(clients.items(), [&](const ClientSession* client) {
      return client != nullptr && client->role == ClientRole::interactive && !client->connection.flags().closing && layouts.focusedPane(client->identity) == pane;
    });
  }

  bool AgentService::blocked(const Pane& pane) const noexcept {
    const auto* agent = agents_.find(pane.id, pane.generation);

    return agent != nullptr && agent->status == AgentStatus::blocked;
  }

  void AgentService::query(const RuntimeModel& model, ClientSession& client) {
    snapshots_.publish(client, model, agents_);
  }

  std::uint64_t AgentService::revision() const noexcept {
    return agents_.revision();
  }

  const Agent* AgentService::find(std::uint64_t pane, std::uint64_t generation) const noexcept {
    return agents_.find(pane, generation);
  }

  const AgentRegistry<ConcurrentMemory>& AgentService::registry() const noexcept {
    return agents_;
  }

  void AgentService::observeProcess(Pane& pane, ds::Option<ProcessIdentity> identity, AgentProvider provider) {
    auto* agent = agents_.findMut(pane.id, pane.generation);
    if (agent != nullptr && agent->process_identity && provider == AgentProvider::unknown) {
      agents_.removeIf([&](const Agent& record) {
        return record.pane == pane.id && record.generation == pane.generation;
      });

      return;
    }

    if (!identity || provider == AgentProvider::unknown) {
      return;
    }

    if (agent == nullptr) {
      if (agents_.records().size() == AgentRegistry<ConcurrentMemory>::capacity) {
        return;
      }

      agent = &ensure(pane);
    }

    const bool changed = agent->observeProcess(*identity, provider);

    if (pane.restored_agent) {
      const auto& restored = *pane.restored_agent;
      if (restored.provider == provider) {
        agent->setSession(restored.session.view());
        agent->title.assign(restored.title.view());
        agent->title_source = restored.title_source;
        agent->in_pane = restored.in_pane;
        agent->title_state = restored.title.view().empty() ? AgentTitleState::placeholder : AgentTitleState::ready;
        if (!restored.title.view().empty()) {
          agent->finishTitleCapture();
        }

        // What it last said shows on its card until it says something else.
        agent->progress.restore(pane.restored_final_message.view());
        agents_.changed();
      }

      pane.restored_agent.reset();
      pane.restored_final_message.clear();
      pane.restored_final_message.shrinkToFit();
    }

    if (changed) {
      projected(pane.id, pane.generation);
    }
  }

  void AgentService::observeProcess(Pane& pane, const ProcessProbeResult& observation) {
    observeProcess(pane, observation.identity, observation.provider);
    auto* agent = agents_.findMut(pane.id, pane.generation);
    if (agent == nullptr) {
      return;
    }

    if (observation.shell_foreground) {
      agents_.removeIf([&](const Agent& record) {
        return record.pane == pane.id && record.generation == pane.generation;
      });

      return;
    }

    if (agent->setProcessContext(observation.session_host, observation.hooks_installed, observation.agent_identity)) {
      if (agent->project(wallMilliseconds())) {
        projected(agent->pane, agent->generation);
      } else {
        agents_.changed();
      }
    }
  }

  void AgentService::observeScreen(Pane& pane, const AgentSignal& signal, ObservationTime time) {
    auto* agent = agents_.findMut(pane.id, pane.generation);
    if (agent == nullptr) {
      return;
    }

    const auto previous = agent->status;

    if (agent->observeScreen(signal, time)) {
      if (alerts(*agent, previous)) {
        sounds_.push(*agent);
      }

      projected(agent->pane, agent->generation);
    }
  }

  Agent& AgentService::ensure(Pane& pane) {
    auto& agent = agents_.ensure(pane.id, pane.generation);

    agent.session_id = pane.history_session;
    return agent;
  }

  void AgentService::deliverSounds(Clients& clients) noexcept {
    for (const auto& notification : sounds_.queued()) {
      broadcast(clients, [](const ClientSession& client) {
        return client.subscribed;
      },
          notification);
    }

    sounds_.clear();
  }

  std::span<const AgentSoundNotification> AgentService::sounds() const noexcept {
    return sounds_.queued();
  }

  void AgentService::projected(std::uint64_t pane, std::uint64_t generation) noexcept {
    const auto pending = DescriptionQueue::pending(agents_);

    if (auto* agent = agents_.findMut(pane, generation)) {
      descriptions_.project(pending, *agent);
      agent->sequence = ++sequence_;
    }

    agents_.changed();
  }

  bool AgentService::alerts(const Agent& agent, AgentStatus previous) noexcept {
    return (agent.status == AgentStatus::done && previous == AgentStatus::working) || (agent.status == AgentStatus::blocked && previous != AgentStatus::blocked) || (agent.status == AgentStatus::failed && previous != AgentStatus::failed);
  }

  Pane& AgentService::require(PaneStore& panes, std::uint64_t identity, std::uint64_t generation) {
    auto& pane = telar::runtime::requirePaneGeneration(panes, identity, generation);
    if (generation == 0 || pane.exit_status) {
      throw RequestError{FailureCode::pane_not_found, "Pane not found"};
    }

    return pane;
  }

  tbc::mut_a<Pane> AgentService::authorize(tbc::mut_a<PaneStore> panes, const ClientSession& client, std::uint64_t pane_id, std::uint64_t generation, AgentProvider provider) {
    TELAR_TRACE("agents.authorize");
    auto& pane = require(panes, pane_id, generation);

    if (provider == AgentProvider::unknown) {
      return pane;
    }

    if (!verifiedFor(client, pane)) {
      throw RequestError{FailureCode::foreign_process, "The report does not come from this pane's agent"};
    }

    if (const auto* agent = agents_.find(pane.id, pane.generation); agent != nullptr && !agent->evidence.accepts(provider)) {
      throw RequestError{FailureCode::foreign_process, "The report belongs to another agent"};
    }

    return pane;
  }

  void AgentService::SoundQueue::push(const Agent& agent) noexcept {
    if (count_ < entries_.size()) {
      entries_.atMut(count_++) = AgentSoundNotification{
          .pane_id = agent.pane,
          .pane_generation = agent.generation,
          .sound = agent.status == AgentStatus::blocked || agent.status == AgentStatus::failed ? AgentSound::needs_input : AgentSound::ready,
      };
    }
  }

  std::span<const AgentSoundNotification> AgentService::SoundQueue::queued() const noexcept {
    return std::span{entries_}.first(count_);
  }

  void AgentService::SoundQueue::clear() noexcept {
    count_ = 0;
  }

}
