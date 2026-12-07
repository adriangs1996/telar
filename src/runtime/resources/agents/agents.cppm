export module telar.runtime.resources.agents;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.base.diagnostics;
import telar.config.runtime;
import telar.platform.events;
import telar.base.text.utf8;
import telar.ghostty.vt;
import telar.runtime.agent_observation.description_generator;
import telar.runtime.agent_observation.screen_inference;
import telar.runtime.agent_observation.snapshot;
import telar.runtime.shell_events.event;
import telar.runtime.host.process_probe;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.resources.worktrees;
import telar.runtime.resources.panes;
import telar.runtime.transport.connection;
import telar.platform.primitives;
import telar.client;
import telar.wire.agents;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources {

  namespace agents {

    // Which agents' sessions get a generated title. It holds no agents; each call is given the registry.
    class Describing {
    public:
      void enable(bool enabled) noexcept;

      [[nodiscard]] bool enabled() const noexcept;

      // How many descriptions are pending, which project reads before it changes an agent.
      static std::size_t pending(const AgentRegistry<ConcurrentMemory>& agents) noexcept;

      void project(std::size_t pending, Agent& agent) noexcept;

      ds::Option<DescriptionRequest> nextDescription(AgentRegistry<ConcurrentMemory>& agents);

      static ds::Option<HistorySessionTitle> completeDescription(AgentRegistry<ConcurrentMemory>& agents, const DescriptionResult& result);

    private:
      static constexpr std::size_t description_queue_capacity = 8;
      std::uint64_t description_revision_ = 0;
      bool descriptions_enabled_ = false;
    };

    class Snapshots {
    public:
      // Not inlined: StateProjection::prepare runs for every lane of every client write and publishes the
      // agents only when they changed; its locals in that frame would put each write on stack pages that
      // cost a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] void publish(ClientSession& client, const RuntimeModel& model, const AgentRegistry<ConcurrentMemory>& registry);

    private:
      // The lengths the snapshot cuts its labels and titles to.
      static constexpr std::size_t label_bytes = 48;
      static constexpr std::size_t title_bytes = 96;

      // Each pane's directory as `labelDirectory` says it.
      ds::Array<FixedText<max_pane_directory_bytes>, AgentRegistry<ConcurrentMemory>::capacity> directories_;
      ds::Array<FixedText<title_bytes>, AgentRegistry<ConcurrentMemory>::capacity> placeholders_;
    };

  }

  class Agents {
  public:
    static constexpr std::string_view owner = "agents";
    static constexpr dispatch::Place place = dispatch::Place::memory;

    explicit Agents(ConcurrentMemory& memory);

    void enableDescriptions(bool enabled) noexcept;

    void observeInput(const Pane& pane, std::span<const Byte> bytes);

    ds::Option<DescriptionRequest> nextDescription();

    ds::Option<HistorySessionTitle> completeDescription(const DescriptionResult& result);

    // Returns what the pane's agent is known as once the report is taken: a report need not say.
    AgentProvider report(const PaneStore& panes, ClientSession& client, const ReportAgent& request);

    void reportSession(const PaneStore& panes, ClientSession& client, const ReportAgentSession& request);

    void reportTitle(const PaneStore& panes, ClientSession& client, const ReportAgentTitle& request);

    [[nodiscard]] ds::Option<SessionFileRequest> nextSessionFile(std::chrono::steady_clock::time_point now) const;

    void completeSessionFile(const SessionFileResult& result, std::chrono::steady_clock::time_point now);

    // Whether the progress fit; the worktree an agent works in is found, or registered, in `checkouts`.
    bool reportProgress(const PaneStore& panes, worktrees::Checkouts& checkouts, ClientSession& client, const ReportAgentProgress& request);

    tbc::ref_a<Pane> validateCommand(tbc::ref_a<PaneStore> panes, const AgentManifests& manifests, ClientSession& client, const ReportAgentCommand& request);

    // Sends text to a pane, which its caller says no attached window focuses.
    template <typename Panes>
    [[tbc::generic]] inline void sendText(const WorkspaceStore& workspaces, const runtime::Worktrees& worktrees, Panes& terminals, ClientSession& client, const SendPaneText& request, bool focused) {
      const auto& pane = telar::runtime::requirePaneGeneration(std::as_const(terminals.table), request.pane_id, request.pane_generation);
      if (pane.exit_status || pane.output_closed) {
        throw RequestError{FailureCode::pane_exited, "Pane already exited"};
      }

      if (focused) {
        throw RequestError{FailureCode::pane_focused, "The pane has focus in an attached window"};
      }

      if (request.mode == PaneTextMode::prompt && blocked(pane)) {
        throw RequestError{FailureCode::agent_blocked, "Agent is waiting for a decision"};
      }

      constexpr std::size_t prompt_prefix_bytes = 192;
      ds::Array<char, prompt_prefix_bytes> prefix{};
      std::size_t length = 0;
      const auto* sender = request.sender ? std::as_const(terminals.table).find(*request.sender) : nullptr;
      if (request.mode == PaneTextMode::prompt && sender != nullptr) {
        if (!prompt_budget_.spend(sender->id, pane.id, std::chrono::steady_clock::now())) {
          throw RequestError{FailureCode::prompt_rate_limited, "Prompt budget for this pane is spent; wait for its answer"};
        }

        std::string_view name = "a telar pane";

        if (const auto* workspace = workspaces.find(sender->location.workspace.id)) {
          name = workspace->displayName();
        }

        for (const auto* worktree : worktrees.items()) {
          if (worktree != nullptr && worktree->workspace == sender->location.workspace.id) {
            name = worktree->branch.view();
            break;
          }
        }

        constexpr std::size_t sender_name_bytes = 64;
        const auto written = std::format_to_n(prefix.dataMut(), static_cast<std::ptrdiff_t>(prefix.size()), "[telar: from {}, pane {}] ", utf8Prefix(name, sender_name_bytes), sender->id);

        length = std::min(static_cast<std::size_t>(written.size), prefix.size());
      }

      terminals.resource.sendText(terminals.table, client, request, {prefix.data(), length}, [this](const Pane& target, std::span<const Byte> bytes) {
        observeInput(target, bytes);
      });
    }

    void acknowledge(const AcknowledgeAgent& request) noexcept;

    // Interrupts a pane's agent, which its caller says no attached window focuses.
    template <typename Panes>
    [[tbc::generic]] inline void interrupt(const AgentManifests& manifests, Panes& terminals, ClientSession& client, const InterruptAgent& request, bool focused) {
      // An interrupt is a key typed into a terminal.
      auto pane = telar::runtime::requireTerminalGeneration(terminals.table, request.pane_id, request.pane_generation);
      if (pane.core.exit_status) {
        throw RequestError{FailureCode::pane_exited, "Pane already exited"};
      }

      if (focused) {
        throw RequestError{FailureCode::pane_focused, "The pane has focus in an attached window"};
      }

      auto* agent = agents_.findMut(pane.core.id, pane.core.generation);
      const auto now = std::chrono::steady_clock::now();
      if (agent != nullptr && agent->interrupt_at && now - *agent->interrupt_at < std::chrono::seconds{2}) {
        client.connection.send(RequestCompleted{.request_id = request.request_id});
        return;
      }

      if (agent == nullptr || agent->status != AgentStatus::working) {
        throw RequestError{FailureCode::agent_not_working, "Agent is not working"};
      }

      const auto* manifest = manifests.find(agent->provider);
      if (manifest == nullptr || manifest->interrupt == AgentInterruptKey::none) {
        throw RequestError{FailureCode::interrupt_unsupported, "Agent declares no interrupt key"};
      }

      ds::Array<Byte, encoded_key_bytes> encoded{};
      const bool control_c = manifest->interrupt == AgentInterruptKey::control_c;
      const auto bytes = pane.body.terminal.encodeKey(control_c ? GHOSTTY_KEY_C : GHOSTTY_KEY_ESCAPE, control_c ? GHOSTTY_MODS_CTRL : 0, encoded.viewMut());
      const std::size_t repeats = manifest->interrupt == AgentInterruptKey::escape_twice ? 2 : 1;

      if (terminals.resource.admitInput(pane, bytes.size() * repeats)) {
        for (std::size_t index = 0; index < repeats; ++index) {
          enqueueInput(pane, bytes);
        }

        terminals.resource.flushInput(pane);
      }

      agent->report(ReportAgent{.state = AgentReportState::settling, .event = "Interrupted by telar"});
      agent->interrupt_at = now;
      agent->interrupt_revision = pane.body.terminal.contentRevision();
      projected(agent->pane, agent->generation);
      client.connection.send(RequestCompleted{.request_id = request.request_id});
    }

    // Whether an attached window focuses a pane.
    static bool focused(const Clients& clients, const ClientLayouts& layouts, std::uint64_t pane) noexcept;

    [[nodiscard]] bool blocked(const Pane& pane) const noexcept;

    void query(const RuntimeModel& model, ClientSession& client);

    [[nodiscard]] std::uint64_t revision() const noexcept;

    [[nodiscard]] const Agent* find(std::uint64_t pane, std::uint64_t generation) const noexcept;

    [[nodiscard]] const AgentRegistry<ConcurrentMemory>& registry() const noexcept;

    void observeProcess(Pane& pane, ds::Option<ProcessIdentity> identity, AgentProvider provider);

    void observeProcess(Pane& pane, const ProcessProbeResult& observation);

    void observeScreen(Pane& pane, const AgentSignal& signal, ObservationTime time);

    template <typename Panes>
    [[tbc::generic]] inline void refresh(Panes& terminals, const Clients& clients, const ClientLayouts& layouts, std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now()) {
      agents_.removeIf([&](const Agent& agent) {
        return findPane(std::as_const(terminals.table), {.id = agent.pane, .generation = agent.generation}) == nullptr || (!agent.evidence.choose(wallMilliseconds()) && agent.observed_at != 0);
      });

      for (std::size_t index = 0; index < terminals.table.items().size(); ++index) {
        auto* pane = terminals.table.items()[index];
        if (pane == nullptr || pane->exit_status) {
          continue;
        }

        auto* agent = agents_.findMut(pane->id, pane->generation);
        if (agent == nullptr) {
          continue;
        }

        // The registry learns of the change once this agent is no longer borrowed from it.
        const auto title_revision = programTitle(*pane).revision;
        const bool revised = agent->cwd_revision != pane->cwd_revision || agent->title_revision != title_revision;
        if (revised) {
          agent->cwd_revision = pane->cwd_revision;
          agent->title_revision = title_revision;
        }

        // An interrupt settles on what the terminal shows after it.
        const auto terminal = asTerminal(pane);
        const bool settled = agent->interrupt_at && terminal && settleInterrupt(terminals.resource, focused(clients, layouts, pane->id), *terminal, *agent, now);
        const auto current_time = wallMilliseconds();

        const auto previous = agent->status;

        agent->evidence.expire(current_time);
        if (!agent->evidence.report) {
          agent->interrupt_at.reset();
          agent->interrupt_idle_at.reset();
        }

        // A turn that ends with time, as a settling report or a screen that outlasts its report, is heard as any other.
        if (agent->project(current_time) || settled) {
          if (alerts(*agent, previous)) {
            sounds_.push(*agent);
          }

          projected(agent->pane, agent->generation);
        }

        if (revised) {
          agents_.changed();
        }
      }
    }

    Agent& ensure(const Pane& pane);

    // Sends the agent sounds reported since the last delivery to subscribed clients.
    void deliverSounds(Clients& clients) noexcept;

    // The agent sounds reported since the last delivery.
    [[nodiscard]] std::span<const AgentSoundNotification> sounds() const noexcept;

  private:
    // The bytes a key's encoding takes at most.
    static constexpr std::size_t encoded_key_bytes = 128;

    // Stamps an agent whose projection changed, named by its pane: it may queue for a description and
    // takes the next sequence. The table lends one entry at a time, so the caller holds none across it.
    void projected(std::uint64_t pane, std::uint64_t generation) noexcept;

    // Whether a change of status calls for a sound.
    static bool alerts(const Agent& agent, AgentStatus previous) noexcept;

    // Ends an interrupt once its pane settles; whether the agent's projection changed.
    template <typename Panes>
    [[tbc::generic]] inline static bool settleInterrupt(Panes& panes, bool focused, PaneRef<TerminalBody> pane, Agent& agent, std::chrono::steady_clock::time_point now) {
      bool settled = false;

      if (hasIdleScreen(agent.provider)) {
        if (pane.body.terminal.contentRevision() <= agent.interrupt_revision || !pane.body.terminal.outputSettled()) {
          return false;
        }

        pane.body.terminal.refresh();
        const auto observation = AgentScreenReader{pane.body.terminal}.observe(agent.provider);
        if (observation.restored_draft && !agent.interrupt_draft_cleared && !focused) {
          ds::Array<Byte, encoded_key_bytes> encoded{};
          const auto bytes = pane.body.terminal.encodeKey(GHOSTTY_KEY_C, GHOSTTY_MODS_CTRL, encoded.viewMut());

          if (panes.admitInput(pane, bytes.size())) {
            enqueueInput(pane, bytes);
            panes.flushInput(pane);
          }

          agent.interrupt_draft_cleared = true;
          agent.interrupt_at = now;
          agent.interrupt_idle_at.reset();
          agent.interrupt_revision = pane.body.terminal.contentRevision();
          return false;
        }

        if (observation.status != AgentStatus::ready || observation.restored_draft) {
          agent.interrupt_idle_at.reset();
          return false;
        }

        if (!agent.interrupt_idle_at) {
          agent.interrupt_idle_at = now;
        }

        // How long an interrupted agent's screen stays idle before it counts as ready.
        constexpr auto idle_settle = std::chrono::milliseconds{500};

        settled = now - *agent.interrupt_idle_at >= idle_settle;
      } else {
        settled = now - *agent.interrupt_at >= std::chrono::seconds{3};
      }

      if (settled) {
        // The turn telar stopped is idle, with no result to read.
        agent.interrupt_at.reset();
        agent.interrupt_idle_at.reset();
        agent.evidence.applyReport(ReportAgent{.state = AgentReportState::interrupted, .event = "Interrupted by telar"}, ObservationTime::now());
        if (hasIdleScreen(agent.provider)) {
          constexpr Byte idle_screen_confidence = 94;

          agent.evidence.applyScreen(AgentSignal{.provider = agent.provider, .status = AgentStatus::ready, .confidence = idle_screen_confidence, .identity_confirmed = true, .ready_confirmed = true}, ObservationTime::now(), agent.status, true);
        }

        return agent.project(wallMilliseconds());
      }

      return false;
    }

    static const Pane& require(const PaneStore& panes, std::uint64_t identity, std::uint64_t generation);

    tbc::ref_a<Pane> authorize(tbc::ref_a<PaneStore> panes, const ClientSession& client, std::uint64_t pane_id, std::uint64_t generation, AgentProvider provider);

    // Queues an agent's sound, delivered once no client is borrowed.
    // Agent sounds queued while a client is borrowed, delivered to the subscribed clients afterwards.
    class SoundQueue {
    public:
      void push(const Agent& agent) noexcept;

      [[nodiscard]] std::span<const AgentSoundNotification> queued() const noexcept;

      void clear() noexcept;

    private:
      static constexpr std::size_t capacity = 32;

      ds::Array<AgentSoundNotification, capacity> entries_{};
      std::size_t count_ = 0;
    };

    AgentRegistry<ConcurrentMemory> agents_;
    agents::Describing descriptions_;
    agents::Snapshots snapshots_;
    PromptBudget prompt_budget_;
    std::uint64_t sequence_ = 0;
    std::uint64_t session_watch_revision_ = 0;
    bool has_session_files_ = false;
    SoundQueue sounds_;
  };

  namespace agents {

    // The agents as another resource prompts them, as a client would (SendPaneText): the agents
    // and the terminals they type into, lent by the loop.
    template <typename Panes>
    struct [[tbc::generic]] Prompts {
      tbc::mut_a<resources::Agents> agents;
      panes::Terminals<Panes> terminals;
      tbc::ref_a<WorkspaceStore> workspaces;
      tbc::ref_a<runtime::Worktrees> worktrees;
      tbc::mut_a<state::memory::Clients> clients;
      tbc::ref_a<ClientLayouts> layouts;

      // Types `request` as client `sender` typed it; a pane a window focuses, or whose agent waits
      // for a decision, refuses it.
      inline void send(std::uint64_t sender, const SendPaneText& request) {
        const bool focused = resources::Agents::focused(clients, layouts, request.pane_id);

        agents.sendText(workspaces, worktrees, terminals, telar::runtime::requireClient(clients, sender), request, focused);
      }
    };

  }

}
