module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.core.runtime;

import std;
import telar.sys.posix;
import telar.tbc;

import telar.runtime.agents.screen_inference;
import telar.runtime.agents.snapshot;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.host.process_probe;
import telar.runtime.core.media_service;
import telar.runtime.core.execution_service;
import telar.runtime.resources.panes;

import telar.runtime.agents.description_generator;
import telar.runtime.core.persistence.session_store;
import telar.config.runtime;

import telar.runtime.plugins.service;
import telar.runtime.resources.clipboard.attachment_staging;
import telar.runtime.core.client_control;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.limits;
import telar.runtime.state.memory.shutdown;

import telar.runtime.host.local_listener;
import telar.runtime.resources.worktrees.git_probe;

import telar.runtime.core.runtime_telemetry;
import telar.runtime.traffic.tap.exchange;

import telar.runtime.workers.background_executor;
import telar.runtime.resources.files.moves;

import telar.wire.vocabulary;
import telar.wire.agents;
import telar.wire.clipboard;
import telar.wire.editor;
import telar.wire.execution;
import telar.wire.files;
import telar.wire.history;
import telar.wire.layout;
import telar.wire.monitor;
import telar.wire.nvim;
import telar.runtime.host.process_table;
import telar.wire.pane_io;
import telar.wire.review;
import telar.wire.runtime;
import telar.wire.worktrees;
import telar.runtime.resources.review.sessions;
import telar.runtime.resources.review.worker;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.base.text.json;
import telar.runtime.traffic.exchange_capture.pipeline;
import telar.runtime.host.stream_read_buffer;
import telar.runtime.core.delivery.client_delivery;
import telar.runtime.resources.completion.shell_words;
import telar.config.core;
import telar.base.diagnostics;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.platform.events;
import telar.runtime.history.event;
import telar.runtime.host.event_loop;
import telar.runtime.state.memory.slot_store;
import telar.runtime.dispatch;
import telar.runtime.resources.clients.drop_unreachable;
import telar.runtime.resources.editor.opening;
import telar.runtime.resources.editor.prepare;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.dispatch.entry_table;
import telar.runtime.resources.agents.observe_panes;
import telar.runtime.resources.workspaces.close_exited_panes;
import telar.runtime.host.host_metrics;
import telar.runtime.traffic.proxy.client_configuration;
import telar.runtime.terminal.shell_integration.git_context;
import telar.runtime.transport.connection;
import telar.runtime.traffic.tap.protocol;
import telar.runtime.workspaces.git_probe;
import telar.base.ds;
import telar.runtime.resources.limits;
import telar.runtime.resources.monitor;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.search.paths;
import telar.runtime.resources.completion.suggestions;
import telar.runtime.resources.completion;
import telar.runtime.resources.worktrees;

namespace telar::runtime {
  using namespace state::memory;
}

// The workers runRuntime builds for the runtime (telar.runtime.server.server); the services below are
// instantiated for them.
namespace telar::runtime {

  using RuntimeBackground = BackgroundPool<BackgroundService, resources::search::Paths<ConcurrentMemory>, EditorService, resources::completion::Suggestions>;

}

// Interface: agents/snapshot.cppm
export {
  namespace telar::runtime {

    class AgentSnapshotBuilder {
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
}

// Interface: runtime/agent_service.cppm
export {
  namespace telar::runtime {

    template <EventLoop Poller, HistoryEventSink History = DiscardedHistory>
    class AgentService {
    public:
      using Panes = resources::Panes<Poller, History>;

      explicit AgentService(ConcurrentMemory& memory);

      void enableDescriptions(bool enabled) noexcept;

      void observeInput(const Pane& pane, std::span<const Byte> bytes);

      ds::Option<DescriptionRequest> nextDescription();

      ds::Option<HistorySessionTitle> completeDescription(const DescriptionResult& result);

      // Returns what the pane's agent is known as once the report is taken: a report need not say.
      AgentProvider report(RuntimeModel& model, ClientSession& client, const ReportAgent& request);

      void reportSession(RuntimeModel& model, ClientSession& client, const ReportAgentSession& request);

      void reportTitle(RuntimeModel& model, ClientSession& client, const ReportAgentTitle& request);

      [[nodiscard]] ds::Option<SessionFileRequest> nextSessionFile(std::chrono::steady_clock::time_point now) const;

      void completeSessionFile(const SessionFileResult& result, std::chrono::steady_clock::time_point now);

      bool reportProgress(RuntimeModel& model, ClientSession& client, const ReportAgentProgress& request);

      tbc::mut_a<Pane> validateCommand(tbc::mut_a<RuntimeModel> model, ClientSession& client, const ReportAgentCommand& request);

      // Sends text to a pane, which its caller says no attached window focuses.
      void sendText(RuntimeModel& model, Panes& panes, ClientSession& client, const SendPaneText& request, bool focused);

      void acknowledge(const AcknowledgeAgent& request) noexcept;

      // Interrupts a pane's agent, which its caller says no attached window focuses.
      void interrupt(RuntimeModel& model, Panes& panes, ClientSession& client, const InterruptAgent& request, bool focused);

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

      void refresh(RuntimeModel& model, Panes& panes, const Clients& clients, const ClientLayouts& layouts, std::chrono::steady_clock::time_point now = std::chrono::steady_clock::now());

      Agent& ensure(Pane& pane);

      // Sends the agent sounds reported since the last delivery to subscribed clients.
      void deliverSounds(Clients& clients) noexcept;

      // The agent sounds reported since the last delivery.
      [[nodiscard]] std::span<const AgentSoundNotification> sounds() const noexcept;

    private:
      // Stamps an agent whose projection changed, named by its pane: it may queue for a description and
      // takes the next sequence. The table lends one entry at a time, so the caller holds none across it.
      void projected(std::uint64_t pane, std::uint64_t generation) noexcept;

      // Whether a change of status calls for a sound.
      static bool alerts(const Agent& agent, AgentStatus previous) noexcept;

      // Ends an interrupt once its pane settles; whether the agent's projection changed.
      static bool settleInterrupt(Panes& panes, bool focused, PaneRef<TerminalBody> pane, Agent& agent, std::chrono::steady_clock::time_point now);

      static Pane& require(PaneStore& panes, std::uint64_t identity, std::uint64_t generation);

      tbc::mut_a<Pane> authorize(tbc::mut_a<PaneStore> panes, const ClientSession& client, std::uint64_t pane_id, std::uint64_t generation, AgentProvider provider);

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
      DescriptionQueue descriptions_;
      AgentSnapshotBuilder snapshots_;
      PromptBudget prompt_budget_;
      std::uint64_t sequence_ = 0;
      std::uint64_t session_watch_revision_ = 0;
      bool has_session_files_ = false;
      SoundQueue sounds_;
    };

    extern template class AgentService<NativeEventLoop<ConcurrentMemory>, RuntimeBackground>;
    extern template class AgentService<NativeEventLoop<ConcurrentMemory>, DiscardedHistory>;

  }
}

// Interface: runtime/launch_directory.cppm
export {
  namespace telar::runtime {

    using LaunchDirectoryScope = std::variant<std::monostate, WorkspaceLocation, TabLocation>;

    // Storage for a launch's working directory taken from the model, so that the launch borrows none of
    // the model a launch then changes.
    inline constexpr std::size_t launch_directory_bytes = 4096;

    using LaunchDirectory = FixedText<launch_directory_bytes>;

    // A copy of a directory in `storage`, for a launch's cwd: assigning it replaces what that field
    // viewed, as Rust's `launch.cwd = own(&mut storage, directory)` does.
    tbc::val_a<std::string_view> ownDirectory(tbc::mut_a<LaunchDirectory> storage, std::string_view directory);

    // The launch with the directory of the pane it names as its source, or its `~` resolved to this
    // runtime's home, copied into `directory`.
    tbc::val_a<Launch> resolveLaunchDirectory(const RuntimeModel& model, const ClientSession& client, tbc::val_a<Launch> launch, tbc::mut_a<LaunchDirectory> directory, LaunchDirectoryScope scope = {});

  }
}

// Interface: runtime/options.cppm
export {
  namespace telar::runtime {

    struct RuntimeOptions {
      std::string_view socket;
      std::string_view cli_executable;
      checkpoint::Options session;
      bool fresh = false;
      bool capture_output = false;
      const AgentManifests* manifests = &builtinManifests();
      DescriptionOptions descriptions;
      GraphicsLimits graphics;
      control::Policy control_policy{};
      std::string_view shell_integration;
      // Where telar keeps its own files, among them the Neovim and the configuration it provisions.
      std::string_view data_home;
      bool ssh_integration = false;
      // The runtime's private directory for the sockets of the connections `ssh` shares, through
      // which a pane `ssh` reached completes on its host; empty shares none.
      std::string_view ssh_control;
      // The runtime's private directory for the images windows paste into its agents' panes;
      // empty stages none.
      std::string_view attachments;
      // Panes turn on the plan tools an agent keeps off by default.
      bool agent_plans = true;
      // Completion asks the pane's own shell for a command no spec describes, and that shell
      // reads the user's configuration only when the user asks for it.
      bool shell_completion = true;
      bool shell_completion_configuration = false;
      // Where the user's completion specs live: the configuration's own directory.
      std::string_view configuration_directory;
      // review.db: what the person viewed and wrote in reviews. Empty keeps it in memory, for as
      // long as the runtime runs.
      std::string_view review;
      // The config.lua whose `runtime.review.flags` flag a review's files, empty for none, and the
      // profile selected.
      std::string_view review_configuration;
      std::string_view review_profile;
    };

  }
}

// Interface: runtime/plugin_delivery.cppm
export {
  namespace telar::runtime {

    // Shows plugins' notifications on the clients and reports their dropped work as limits.
    class PluginDelivery {
    public:
      explicit PluginDelivery(resources::Limits& limits) noexcept;

      // Generic over the caller's plugin event source; the metrics it reads are reported in the
      // implementation unit.
      template <plugins::EventSource Source>
      [[tbc::generic]] inline void collect(Clients& clients, Source& source) {
        source.collect([&](const plugins::EffectBatch& batch) {
          for (const auto& notification : std::span{batch.notifications}.first(batch.count)) {
            publish(clients, notification);
          }
        });

        reportMetrics(source.metrics());
      }

    private:
      // Reports the work the plugins dropped since the last collection as limits.
      void reportMetrics(const plugins::TapMetrics& now);

      static void publish(Clients& clients, const NotificationBody& body);

      void reportGrowth(std::uint64_t current, std::uint64_t previous, const LimitReach& reach);

      static constexpr std::size_t validation_bytes = 512;
      resources::Limits& limits_;
      plugins::TapMetrics previous_;
    };

  }
}

// Interface: runtime/workspace_service.cppm
export {
  namespace telar::runtime {

    template <EventLoop Poller, HistoryEventSink History = DiscardedHistory>
    class WorkspaceService {
    public:
      using Panes = resources::Panes<Poller, History>;

      explicit WorkspaceService(ConcurrentMemory& memory);

      static Workspace& require(WorkspaceStore& workspaces, WorkspaceLocation location);

      static Tab& requireTab(WorkspaceStore& workspaces, TabLocation location);

      // The colors of a workspace's geometry owner, which its new panes take.
      static tbc::val_a<const ConfigureTerminalColors*> ownerColors(const WorkspaceStore& workspaces, tbc::ref_a<Clients> clients, std::uint64_t workspace) noexcept;

      // Whether a workspace's geometry owner draws telar's editor, so its new panes' shells print no prompt.
      static bool ownerBarePrompt(const WorkspaceStore& workspaces, const Clients& clients, std::uint64_t workspace) noexcept;

      void open(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const OpenPane& request);

      void createWorkspace(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const CreateWorkspace& request);

      // Who asks for a pane, and what the pane is to be: a terminal that runs the request's
      // launch, or an editor on it.
      // A client's request for an editor pane.
      struct EditorRequest {
        std::uint64_t client_id = 0;
        const CreateNvimPane& request;
      };

      struct Asked {
        std::uint64_t client_id = 0;
        PaneKind kind = PaneKind::terminal;
      };

      void createTab(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const CreateTab& request);
      void createTab(RuntimeModel& model, Panes& panes, Clients& clients, Asked asked, const CreateTab& request);

      // A tab launched without a client, in the colors of its workspace's geometry owner. The
      // clients that view its workspace, but `origin` (zero for none), are told of it.
      std::uint64_t launchBackground(RuntimeModel& model, Panes& panes, const Clients& clients, const LaunchTab& request, std::uint64_t origin);

      void launchTab(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const LaunchTab& request);

      void createPane(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const CreatePane& request);
      void createPane(RuntimeModel& model, Panes& panes, Clients& clients, Asked asked, const CreatePane& request);

      // An editor pane on the request's files, in a tab of its own or beside a tab's panes.
      void createEditor(RuntimeModel& model, Panes& panes, Clients& clients, EditorRequest asked, const resources::editor::Prepared& prepared);

      // An explorer pane beside a tab's panes, with the windows the request gives it. A tab has
      // one at most: a second is refused.
      void createExplorer(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const CreateExplorerPane& request);

      void renameWorkspace(RuntimeModel& model, ClientSession& client, const RenameWorkspace& request);

      void renameTab(RuntimeModel& model, ClientSession& client, const RenameTab& request);

      void moveTab(RuntimeModel& model, ClientSession& client, const MoveTab& request);

      static void closePane(RuntimeModel& model, const ClientSession& client, const ClosePane& request);

      // Takes a pane whose program exited out of its tab, and the tab out of its workspace once empty.
      void closeExited(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t identity);

      void holdTab(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id, const HoldTab& request);

      void releaseHeldTabs(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t client_id);

      void closeTab(RuntimeModel& model, ClientSession& client, const CloseTab& request);

      void closeWorkspace(RuntimeModel& model, Clients& clients, std::uint64_t identity);

      static void tabSnapshot(RuntimeModel& model, Clients& clients, std::uint64_t client_id, const RequestTabSnapshot& request);

      static void workspaceSnapshot(RuntimeModel& model, ClientSession& client, const RequestWorkspaceSnapshot& request);

      // Not inlined: StateProjection::prepare runs for every lane of every client write and publishes the
      // list only when it changed; its locals in that frame would put each write on stack pages that cost
      // a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] static void publishList(const RuntimeModel& model, ClientSession& client);

      // Marks the clients viewing the workspaces changed since the last delivery for a resync.
      void deliverNotices(Clients& clients) noexcept;

    private:
      struct Notice {
        std::uint64_t workspace = 0;
        std::uint64_t origin = 0;
        ds::Option<std::uint64_t> previous;
      };

      // Queues a workspace change for the clients that view it but did not make it.
      void notify(std::uint64_t workspace, std::uint64_t origin, ds::Option<std::uint64_t> previous = {}) noexcept;

      void releaseEmptyTab(RuntimeModel& model, Panes& panes, Clients& clients, TabLocation location);

      // Tells each client viewing the closed tab's workspace, after `seen` notes it; one whose queue
      // is full resynchronizes the workspace instead.
      template <typename Seen>
      static void broadcastTabClosed(Clients& clients, const TabClosed& closed, const Seen& seen) noexcept;

      static TabClosed removeTab(RuntimeModel& model, TabLocation location);

      void leaveEmptyViews(RuntimeModel& model, Panes& panes, Clients& clients, std::uint64_t workspace) noexcept;

      void retainFinalText(ExitedPanes& exited, PaneRef<TerminalBody> pane) noexcept;

      // How a client opens a workspace: the pane it starts with, its name, and whether the client leaves
      // the panes it shows for it.
      struct WorkspaceOpening {
        std::uint64_t client_id = 0;
        Launch launch;
        TerminalSize size{};
        std::string_view name;
        bool replace_view = false;
      };

      std::uint64_t createRoot(RuntimeModel& model, Panes& panes, Clients& clients, const WorkspaceOpening& opening);

      static std::uint64_t nextTabIdentity(const RuntimeModel& model);

      // A pane launched into a tab whose workspace the client takes the geometry of.
      struct TabOpening {
        std::uint64_t client_id = 0;
        TabLocation location;
        Launch launch;
        TerminalSize size{};
        PaneKind kind = PaneKind::terminal;
      };

      std::uint64_t createAt(RuntimeModel& model, Panes& panes, Clients& clients, const TabOpening& opening);

      static ds::Option<std::uint64_t> firstPane(const PaneStore& panes, const Workspace& workspace) noexcept;

      static ds::Option<std::uint64_t> firstPane(const PaneStore& panes, const Tab& tab) noexcept;

      static void createDirectories(std::string_view path);

      enum class GenerationField : std::uint8_t {
        included,
        omitted,
      };

      static void sendOpened(ClientSession& client, std::uint64_t request, const Pane& pane, bool created, GenerationField generation = GenerationField::included);

      // Says what a pane is before the message that first names it to a client, which takes a
      // pane it was told nothing about for a terminal.
      static void announceKind(ClientSession& client, const Pane& pane);

      static constexpr std::size_t maximum_tabs = 64;
      static constexpr std::size_t maximum_panes_per_tab = 64;
      ConcurrentMemory& memory_;
      static constexpr std::size_t notice_capacity = 64;
      ds::Array<Notice, notice_capacity> notices_{};
      std::size_t notice_count_ = 0;
      bool overflowed_ = false;
    };

    extern template class WorkspaceService<NativeEventLoop<ConcurrentMemory>, RuntimeBackground>;
    extern template class WorkspaceService<NativeEventLoop<ConcurrentMemory>, DiscardedHistory>;

  }
}

// Interface: runtime/worktree_service.cppm
export {
  namespace telar::runtime {

    template <EventLoop Poller, HistoryEventSink History = DiscardedHistory>
    class WorktreeService {
    public:
      using Workspaces = WorkspaceService<Poller, History>;
      using Panes = resources::Panes<Poller, History>;

      explicit WorktreeService(ConcurrentMemory& memory);

      // The services a worktree's launch opens its workspace and pane with.
      struct LaunchServices {
        Workspaces& workspaces;
        Panes& panes;
      };

      void launch(RuntimeModel& model, LaunchServices services, Clients& clients, std::uint64_t client_id, const LaunchWorktree& request);

      static void forget(RuntimeModel& model, Workspaces& workspaces, Clients& clients, std::uint64_t client_id, const ForgetWorktree& request);

    private:
      static Worktree& require(Worktrees& worktrees, std::uint64_t identity);

      ConcurrentMemory& memory_;
    };

    extern template class WorktreeService<NativeEventLoop<ConcurrentMemory>, RuntimeBackground>;
    extern template class WorktreeService<NativeEventLoop<ConcurrentMemory>, DiscardedHistory>;

  }
}

// Interface: runtime/background_executor.cppm
export {
  namespace telar::runtime {

    template <typename Executor, typename Message>
    concept SubmitsRequest = requires(Executor& executor, std::uint64_t client, const RequestContext& context) {
      { executor.submit(client, Message{}, context) } -> std::same_as<void>;
    };

    // Whether `Executor` takes every request whose entry runs off the loop.
    template <typename Executor>
    [[tbc::hot_path]] inline constexpr bool submits_worker_requests = dispatch::Entries::everyRequest([]<typename Message, dispatch::Thread Where> {
      return Where == dispatch::Thread::loop || SubmitsRequest<Executor, Message>;
    });

    template <typename Executor, typename Memory>
    concept BackgroundExecutor = Allocator<Memory> && HistoryEventSink<Executor> && requires(Executor& executor, std::uint64_t client, const RequestContext& context, void (*consume)(std::uint64_t, ClientTag, std::span<const Byte>)) {
      { executor.descriptors() } noexcept -> std::same_as<ds::Array<int, background_worker_count>>;
      { executor.collect(consume) } -> std::same_as<void>;
      { executor.cancel(client) } noexcept -> std::same_as<void>;
      { executor.suggestionsAvailable() } noexcept -> std::same_as<bool>;
      { executor.editorBusy() } noexcept -> std::same_as<bool>;
      { executor.takeHistoryFailures() } noexcept -> std::same_as<std::uint64_t>;
    } && submits_worker_requests<Executor> && requires(Executor& executor, Connection<Memory>& reply, const FindPaths& paths, const resources::worktrees::WorktreeProbeRequest& request, void (*consume)(const resources::worktrees::WorktreeProbeResult&)) {
      { executor.paths() } noexcept;
      { executor.observeWorktree(request) } -> std::same_as<bool>;
      { executor.collectWorktrees(consume) } -> std::same_as<void>;
    };

  }
}

// Interface: runtime/runtime.cppm
export {
  namespace telar::runtime {

    // The runtime owns the model, the client table and the services, and lends each service the tables
    // a call needs. A request names its client by identity, and a handler looks the client up again after
    // any call that can change the table, as Rust code holds an index across a mutation, not a reference.
    template <EventLoop Poller, typename Background>
      requires BackgroundExecutor<Background, ConcurrentMemory>
    class Runtime {
      using Agents = AgentService<Poller, Background>;
      using Panes = resources::Panes<Poller, Background>;
      using Workspaces = WorkspaceService<Poller, Background>;
      using Worktrees = WorktreeService<Poller, Background>;
      using Control = resources::Clients;
      using Descents = DescentService<ProcessInspector>;
      using Frames = Connection<ConcurrentMemory>::Frames;

    public:
      explicit Runtime(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy = {});

      void run();

      // Generic over the caller's capture source, the proxy in production.
      template <CaptureEventSource Captures>
      [[tbc::generic]] inline void run(Captures& captures) {
        plugins::IgnoreEvents plugins;

        run(captures, plugins);
      }

      // Generic over the caller's capture and plugin event sources, the proxy and the plugin service in
      // production; each ready event is routed in the implementation unit.
      template <CaptureEventSource Captures, plugins::EventSource Plugins>
      [[tbc::generic]] inline void run(Captures& captures, Plugins& plugins) {
        TELAR_TRACE("runtime.run");
        TELAR_DIAGNOSTIC(const AllocationScope allocation_scope{AllocationPath::interactive});
        ds::Array<Event, Poller::event_capacity> ready{};
        PluginDelivery delivery{limits_};
        const int capture_descriptor = captures.descriptor();
        if (capture_descriptor >= 0) {
          poller_.watch(capture_descriptor, eventToken(EventSource::worker, 0));
        }

        const int plugin_descriptor = plugins.descriptor();
        if (plugin_descriptor >= 0) {
          poller_.watch(plugin_descriptor, eventToken(EventSource::worker, 0));
        }

        while (!shutdown_.requested) {
          if (captures.collect()) {
            limits_.report(LimitReach{.name = "proxy.capture.joiner_capacity", .noun = "pending exchanges", .value = CaptureJoiner::capacity});
          }

          delivery.collect(clients_, plugins);
          const auto now = Clock::now();
          auto timeout = publish(now);

          TELAR_DIAGNOSTIC(model_.metrics.system = metrics_.diagnostics());
          TELAR_DIAGNOSTIC(timeout = std::min(timeout, telemetry_.tick(model_, clients_, memory_, diagnostics::TelemetryServices{.captures = captures, .background = background_}, Clock::now())));

          for (const auto& event : poller_.wait(timeout, ready.viewMut())) {
            if (!route(event)) {
              break;
            }
          }
        }

        if (capture_descriptor >= 0) {
          poller_.remove(capture_descriptor);
        }

        if (plugin_descriptor >= 0) {
          poller_.remove(plugin_descriptor);
        }

        stop();
      }

    private:
      using Clock = std::chrono::steady_clock;

      // Hands a ready event to what its source names; false once a stop signal arrives.
      bool route(const Event& event);

      void accept();

      void admitClient(FileDescriptor descriptor);

      void dropClient(std::uint64_t identity) noexcept;

      // Cross-client effects the services queued while a client was borrowed reach their clients before
      // the clients are written.
      void deliverQueued() noexcept;

      void clientEvent(const Event& event);

      void paneEvent(const Event& event);
      void paneEvent(PaneRef<TerminalBody> pane, const Event& event);
      void paneEvent(PaneRef<NvimBody> pane, const Event& event);
      // An explorer watches no descriptor, so no event is its own.
      void paneEvent(PaneRef<ExplorerBody> pane, const Event& event) noexcept;

      // The client's frames leave its connection while their requests run, so a request can change any
      // client, its own included, without touching the bytes it was decoded from.
      void receive(std::uint64_t identity);

      template <typename Entry, typename Message>
      void request(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage);

      // Delivers a fact in place to each entry that listens: by its run, or by the runtime's own
      // `on` while the entry's resource still lives here.
      template <typename Event>
      [[tbc::generic]] inline void announce(const Event& event) {
        dispatch::Entries::announce<Event>([&]<typename Entry>() {
          if constexpr (Entry::template runs_with<Lender, const Event&>) {
            Lender lender{*this, 0};

            Entry::run(lender, event);
          } else {
            on(typename Entry::Type{}, event);
          }
        });
      }

      // What an entry that announces is given to announce with.
      [[tbc::generic]] inline auto announcer() noexcept {
        return [this](const auto& event) {
          announce(event);
        };
      }

      void on(resources::agents::ObservePanes listener, const state::memory::events::InputSent& event);
      void on(resources::agents::ObservePanes listener, const state::memory::events::PtyServiced& event);
      void on(resources::workspaces::CloseExitedPanes listener, const state::memory::events::PaneExited& event);
      void on(resources::clients::DropUnreachable listener, const state::memory::events::ClientUnreachable& event);

      // The state an entry of the loop borrows for the request of one client
      // (dispatch::Access asks for each grant).
      struct Lender {
        Runtime& runtime;
        std::uint64_t identity;

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<state::memory::Clients>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.clients_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<state::memory::Limits>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.model_.limits;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<resources::Limits>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.limits_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::Monitor<ProcessTable, NativeHostDetail>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.monitor_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<state::memory::Clients>>
        [[tbc::generic]] inline auto& lend() {
          return std::as_const(runtime.clients_);
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::HostClipboard<>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.runtime_clipboard_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::clipboard::AttachmentStaging>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.attachments_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::search::Paths<ConcurrentMemory>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.background_.paths();
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::Completion>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.completion_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::Panes>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.panes_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<resources::Clients>>
        [[tbc::generic]] inline resources::Clients lend() {
          return resources::Clients{runtime.clients_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<ConcurrentMemory>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.memory_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::panes::Editors>>>
        [[tbc::generic]] inline auto lend() {
          return resources::panes::Editors{runtime.panes_, runtime.model_.panes};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::files::Moves>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.file_moves_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::files::HeldChanges>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.held_changes_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<ChangeFiles>>
        [[tbc::generic]] inline auto lend() {
          return [&background = runtime.background_](const ClientSession& client, const ChangeFiles& request) {
            submitBackground(background, client, request);
          };
        }

        // The editor's worker, which takes one request at a time.
        struct [[tbc::generic]] EditorLane {
          Background& background;

          [[tbc::generic]] inline void operator()(const ClientSession& client, const OpenEditor& request, const RequestContext& context) const {
            submitBackground(background, client, request, context);
          }

          [[nodiscard]] [[tbc::generic]] inline bool busy() const noexcept {
            return background.editorBusy();
          }
        };

        // The suggestions' worker, which a command is suggested on when the person turned it on.
        struct [[tbc::generic]] SuggestionLane {
          Background& background;

          [[tbc::generic]] inline void operator()(const ClientSession& client, const SuggestCommand& request, const RequestContext& context) const {
            submitBackground(background, client, request, context);
          }

          [[nodiscard]] [[tbc::generic]] inline bool available() const noexcept {
            return background.suggestionsAvailable();
          }
        };

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<SuggestCommand>>
        [[tbc::generic]] inline auto lend() {
          return SuggestionLane{runtime.background_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<resources::panes::Screens>>
        [[tbc::generic]] inline auto lend() {
          return resources::panes::Screens{runtime.model_.panes};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<CreateNvimPane>>
        [[tbc::generic]] inline auto lend() {
          return [&background = runtime.background_](const ClientSession& client, const CreateNvimPane& request) {
            submitBackground(background, client, request);
          };
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::editor::Opening>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.editor_opening_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<OpenEditor>>
        [[tbc::generic]] inline auto lend() {
          return EditorLane{runtime.background_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<ProcessInspector>>
        [[tbc::generic]] inline auto& lend() {
          return std::as_const(runtime.process_inspector_);
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<resources::worktrees::WorktreeProbeRequest>>
        [[tbc::generic]] inline auto lend() {
          return [&background = runtime.background_](const resources::worktrees::WorktreeProbeRequest& request) {
            return background.observeWorktree(request);
          };
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::Worktrees>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.worktrees_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Counts<diagnostics::RuntimeCounters>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.model_.metrics;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<state::memory::Panes>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.model_.panes;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<PaneStore>>
        [[tbc::generic]] inline auto& lend() {
          return std::as_const(runtime.model_.panes);
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<telar::runtime::Worktrees>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.model_.worktrees;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<WorkspaceStore>>
        [[tbc::generic]] inline auto& lend() {
          return std::as_const(runtime.model_.workspaces);
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<state::memory::Shutdown>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.shutdown_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::RequestingClient<state::memory::ClientSession>>
        [[tbc::generic]] inline auto& lend() {
          return requireClient(runtime.clients_, identity);
        }
      };

      // A failed request answers its client unless the request dropped it.
      // Observes the reporter's pane before its deferred report is answered; a report that cannot wait for
      // it is dropped.
      void observeReporter(std::uint64_t identity, ReporterIdentity reporter);

      void fail(std::uint64_t identity, const RequestFailed& failure);

      void dispatch(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage);



      void handle(std::uint64_t identity, const LaunchTab& message);


      void handle(std::uint64_t identity, const LaunchWorktree& message);

      void handle(std::uint64_t identity, const ForgetWorktree& message);

      void handle(std::uint64_t identity, const ExecutionRequest& message);

      void handle(std::uint64_t identity, const VerifyPaneDescent& message);

      void handle(std::uint64_t identity, const ReportAgent& message);

      void handle(std::uint64_t identity, const ReportAgentTitle& message);

      void handle(std::uint64_t identity, const ReportAgentSession& message);

      void handle(std::uint64_t identity, const ReportAgentProgress& message);

      void handle(std::uint64_t identity, const InterruptAgent& message);

      void handle(std::uint64_t, const AcknowledgeAgent& message);

      void handle(std::uint64_t identity, const QueryAgents&);

      void handle(std::uint64_t identity, const ReportAgentCommand& message);

      // Values for a completion: found where the pane's shell runs, from its own PATH and
      // directory when its integration reported them.

      // A command's completion spec, for a command the pane's shell runs. A remote shell's
      // commands are its host's, which this runtime cannot tell.

      // What a completion asks for, from the PATH and shell of the pane's shell where its
      // integration reported them, this runtime's PATH otherwise.
      // The request shares the names the pane's shell reported, region `a`.

      void handle(std::uint64_t identity, const OpenPane& message);

      void handle(std::uint64_t identity, const CreatePane& message);

      void handle(std::uint64_t identity, const CreateExplorerPane& message);
      // The review: an editor's, an older window's measure, which does nothing, a window's clicks, and the CLI's.
      void handle(std::uint64_t identity, const NvimReview& message);
      void handle(std::uint64_t identity, const NvimSlotMeasured& message);
      void handle(std::uint64_t identity, const NvimCardAction& message);
      void handle(std::uint64_t identity, const QueryReview& message);
      void handle(std::uint64_t identity, const ReviewComment& message);
      // The explorer's requests on files, each answered on the files worker.

      void handle(std::uint64_t identity, const KeepPlaces& message);

      void handle(std::uint64_t identity, const QueryPlaces& message);
      // What an editor told the runtime besides what it drew, to the client that drives it.
      void relay(PaneRef<NvimBody> pane);
      void readClipboard(PaneRef<NvimBody> pane, bool asked);
      // Answers a client's question about an editor's buffers with the ones its query matches.
      void answerBuffers(PaneRef<NvimBody> pane);
      // Tells every window the files an editor wrote, which it lists again.
      void tellWritten(PaneRef<NvimBody> pane);

      void handle(std::uint64_t identity, const ClosePane& message);

      void handle(std::uint64_t identity, const CreateWorkspace& message);

      void handle(std::uint64_t identity, const RenameWorkspace& message);

      void handle(std::uint64_t identity, const CreateTab& message);

      void handle(std::uint64_t identity, const RenameTab& message);

      void handle(std::uint64_t identity, const CloseTab& message);

      void handle(std::uint64_t identity, const HoldTab& message);

      void handle(std::uint64_t identity, const MoveTab& message);

      void handle(std::uint64_t identity, const RequestTabSnapshot& message);

      void handle(std::uint64_t identity, const RequestWorkspaceSnapshot& message);

      void handle(std::uint64_t identity, const PaneResize& message);



      void handle(std::uint64_t identity, const CompleteClipboardDesktop& message);

      void handle(std::uint64_t identity, const ReadPaneTheme& message);

      void handle(std::uint64_t identity, const SendPaneText& message);

      void handle(std::uint64_t identity, const DetachPane& message);






      void handle(std::uint64_t identity, const RequestPaneFocus& message);

      void handle(std::uint64_t identity, const CompletePaneFocus& message);


      void handle(std::uint64_t identity, const UpdateClientLayout& message);










      void handle(std::uint64_t identity, const WatchHistory& message);

      void deliverHistoryChanges();


      template <typename Message>
      static void submitBackground(Background& background, const ClientSession& client, const Message& message, RequestContext context = {});

      static bool isHistoryRequest(ClientTag tag) noexcept;

      void collectBackground();

      // Hands the review's worker a request, with the worktrees and agents only this thread
      // knows; whoever asked is told when too many wait.
      void askReview(resources::review::ReviewRequest&& request);
      // Adds each shell's last build or test command that ended, the review's evidence.
      void reviewEvidence(resources::review::ReviewRequest& request);
      // Delivers what the review's worker answered: to editors, windows, the client that asked,
      // and the agent a prompt is for.
      void reviewed(resources::review::ReviewResult& result);
      // Asks, as its editor would, what a result says the editor pane that asked needs next: the
      // rest of a review an open answered in part, once the editor has the file it opens.
      void askReviewNext(const resources::review::ReviewResult& result);
      // Types a review's prompt into an agent's pane, or starts a new agent with it.
      void deliverReview(std::uint64_t editor, const resources::review::ReviewDelivery& delivery);
      // Starts the new agent a review's prompt is for, in a tab of the worktree's workspace or else
      // the editor's; none when it did not start, which the editor's person is told.
      ds::Option<std::uint64_t> startReviewer(std::uint64_t editor, const resources::review::ReviewDelivery& delivery);
      // Types a review's prompt into its agent's pane, as the window that drives the editor would;
      // false when it could not, which the editor's person is told.
      bool promptReviewer(std::uint64_t editor, const resources::review::ReviewDelivery& delivery);
      // Asks the review's worker what each agent whose turn just ended changed of a review sent to it.
      void reviewFinishedTurns();
      // Hands the review's worker the file an agent's tool line says it wrote, to give its hunks a turn.
      void reviewWrite(std::uint64_t pane_id, std::string_view event);
      // Hands the review module of an editor pane a JSON object.
      void tellReview(std::uint64_t pane_id, std::string_view json);
      // Tells every editor pane the agents, when they or the panes changed since it was told.
      void tellEditorsAgents();
      // Shows the person at an editor pane a warning of the review's.
      void noticeReview(std::uint64_t pane_id, std::string_view message);
      // A pane `ssh` reached: its files, its shell's words and what its providers offer come from its host.

      // A background worker's reply to `client_id`'s request: history failures become limits, the
      // rest goes to the client, which a failed send drops.
      // Starts the editor pane whose Neovim the editor's worker prepared, or tells its client why not.
      void openEditor(std::uint64_t client_id, std::span<const Byte> payload) noexcept;
      void deliverBackgroundReply(std::uint64_t client_id, ClientTag request_tag, std::span<const Byte> payload);
      // Tells the editors where the files an answered change moved went: a buffer that shows one
      // follows it.
      void followMoves(std::uint64_t client_id, ClientTag request_tag, std::span<const Byte> payload) noexcept;
      // Runs the changes that wait no more for the editors to answer of what they move.

      // An opened editor reported to the client that asked, as failed unless it opened beside the
      // pane it was asked from.
      static void deliverEditorReply(const PaneStore& panes, ClientSession& client, std::span<const Byte> payload);

      // The repository of the directory a pane's shell is at.
      static void followRepository(PaneRef<TerminalBody> pane, ShellGitService& shell_git);

      // Not inlined: inside publish, its body costs every frame about 1% more instructions
      // (runtime-probe, full screens), which the call does not.
      [[gnu::noinline]] void refreshPane(PaneRef<TerminalBody> pane, Clock::time_point now, bool poll_panes);
      [[gnu::noinline]] void refreshPane(PaneRef<NvimBody> pane, Clock::time_point now, bool poll_panes);
      // An explorer has nothing to follow between events.
      void refreshPane(PaneRef<ExplorerBody> pane, Clock::time_point now, bool poll_panes) noexcept;

      void refreshServices(Clock::time_point now);

      void addMonitorRoots(resources::MonitorWork& work) const;

      // Reads, answers and writes the client in a slot; how soon it needs the loop again.
      std::chrono::nanoseconds serveClient(std::size_t slot, Clock::time_point now);

      std::chrono::nanoseconds publish(Clock::time_point now);

      std::chrono::nanoseconds writeClient(std::uint64_t identity, Clock::time_point now);

      static void updateWriteInterest(Poller& poller, ClientSession& client);

      // A due report runs as its client's next request, its payload and the client's frames held apart
      // from the client meanwhile.
      void answerDeferredReports();

      void stop() noexcept;


      ConcurrentMemory& memory_;
      Poller& poller_;
      Background& background_;
      ProxyClientConfiguration proxy_;
      LocalListener listener_;
      RuntimeModel model_;
      state::memory::Shutdown shutdown_;
      Clients clients_;
      resources::Limits limits_;
      resources::HostClipboard<> runtime_clipboard_;
      resources::clipboard::AttachmentStaging attachments_;
      ClientAdmission<Poller> admissions_;
      ClientLayouts client_layouts_;
      Panes panes_;
      Workspaces workspaces_;
      Worktrees worktree_launches_;
      resources::Worktrees worktrees_;
      ExecutionService<Poller> executions_;
      ProcessInspector process_inspector_;
      Agents agents_;
      ProcessProbe<ProcessInspector> process_probe_;
      PaneObservationService<Agents, resources::Limits, ProcessProbe<ProcessInspector>, Background> observations_;
      MediaService<Poller, resources::Limits, Background> media_;
      DeferredReports<Agents> deferred_reports_;
      Descents descents_;
      checkpoint::SessionStore<Agents> session_;
      HostMetricsService<NativeHostMetrics> metrics_;
      resources::Monitor<ProcessTable, NativeHostDetail> monitor_;
      WorkspaceGitService<WorkspaceGitProbe> workspace_git_;
      ShellGitService shell_git_;
      // Where telar keeps its own files, and the Neovim and configuration found there for the
      // editor pane being made.
      resources::editor::Opening editor_opening_;
      // The agents and panes the editors were last told of.
      std::uint64_t editors_agents_revision_ = 0;
      std::uint64_t editors_workspace_revision_ = 0;
      resources::Completion completion_;
      // The entries of a directory and the providers' words on a host `ssh` reached, beside its
      // shell's words, which shell_words_ asks for: Tab asks for them at once.
      // This runtime's PATH, read once: nothing in the runtime changes it.
      AgentFileService<ConcurrentMemory, Agents> agent_files_;
      // What the changes of the explorers move, from their request to their answer.
      resources::files::Moves file_moves_;
      // The changes that move files, until the editors were told what they move.
      resources::files::HeldChanges held_changes_;
      DescriptionService<ConcurrentMemory, Agents, Background> descriptions_;
      resources::review::Worker reviews_;
      [[no_unique_address]] diagnostics::RuntimeTelemetry telemetry_;
      static constexpr auto pane_poll_interval = std::chrono::milliseconds{100};
      Clock::time_point next_pane_poll_;
      // Whether the listener's read interest is off while it rests after running out of descriptors.
      bool listener_resting_ = false;
      // Set when SIGCHLD arrives; true at first so a child that exited before the loop is reaped.
      bool children_exited_ = true;
    };

    template <EventLoop Poller, typename Background>
      requires BackgroundExecutor<Background, ConcurrentMemory>
    Runtime(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy = {}) -> Runtime<Poller, Background>;

    extern template class Runtime<NativeEventLoop<ConcurrentMemory>, RuntimeBackground>;

  }
}
