module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.server.runtime;

import std;
import telar.tbc;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.host.process_probe;
import telar.runtime.server.workers;
import telar.runtime.resources.agents.descriptions;
import telar.runtime.resources.panes.media;
import telar.runtime.resources.workspaces.git;
import telar.runtime.resources.workspaces.executions;
import telar.runtime.resources.clients.admission;
import telar.runtime.resources.clients.delivery;
import telar.runtime.resources.panes;
import telar.runtime.resources.agents;

import telar.runtime.agents.description_generator;
import telar.runtime.state.disk.saved_session;
import telar.config.runtime;

import telar.runtime.plugins.service;
import telar.runtime.resources.clipboard.attachment_staging;
import telar.runtime.resources.agents.session_files;
import telar.runtime.resources.agents.deferred_reports;
import telar.runtime.resources.panes.descents;
import telar.runtime.resources.monitor.host_metrics;
import telar.runtime.resources.agents.observations;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.limits;
import telar.runtime.state.memory.shutdown;

import telar.runtime.resources.worktrees.git_probe;

import telar.runtime.server.telemetry;
import telar.runtime.traffic.tap.exchange;

import telar.runtime.workers.background_executor;
import telar.runtime.resources.files.moves;

import telar.wire.vocabulary;
import telar.wire.agents;
import telar.wire.clipboard;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.monitor;
import telar.wire.nvim;
import telar.runtime.host.process_table;
import telar.wire.pane_io;
import telar.wire.review;
import telar.wire.runtime;
import telar.runtime.resources.review.sessions;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.base.text.json;
import telar.runtime.traffic.exchange_capture.pipeline;
import telar.runtime.resources.completion.shell_words;
import telar.config.core;
import telar.base.diagnostics;
import telar.base.memory.allocators;
import telar.runtime.history.event;
import telar.runtime.host.event_loop;
import telar.runtime.state.memory.slot_store;
import telar.runtime.dispatch;
import telar.runtime.resources.review;
import telar.runtime.resources.files.touches;
import telar.runtime.resources.editor.opening;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.dispatch.entry_table;
import telar.runtime.resources.agents.observe_panes;
import telar.runtime.resources.workspaces;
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
      using Agents = resources::Agents;
      // The poller every resource watches its descriptors with: its tokens name their source
      // (dispatch::Polled, which the composition wraps the native poller in).
      using Polled = Poller;
      using Panes = resources::Panes<Poller, Background>;
      using Workspaces = resources::Workspaces;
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
          poller_.watch(capture_descriptor, Polled::template token<dispatch::Finished>(0));
        }

        const int plugin_descriptor = plugins.descriptor();
        if (plugin_descriptor >= 0) {
          poller_.watch(plugin_descriptor, Polled::template token<dispatch::Finished>(0));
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

      // The sources whose entries still run here, as the runtime's own until their resource takes them.

      // Lets a client go, as clients/drop_unreachable does.
      void dropClient(std::uint64_t identity) noexcept;

      // Cross-client effects the services queued while a client was borrowed reach their clients before
      // the clients are written.
      void deliverQueued() noexcept;

      template <typename Entry, typename Message>
      void request(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage);

      // Delivers a fact in place to each entry that listens: by its run, or by the runtime's own
      // `on` while the entry's resource still lives here.
      // A worker's result is announced as an event is (dispatch::OnFinished); one its entry
      // takes to write, as the review's, is handed on as it came.
      template <typename Event>
      [[tbc::generic]] inline void announce(Event&& event) {
        auto& announced = event;

        dispatch::Entries::announce<std::remove_cvref_t<Event>>([&]<typename Entry>() {
          if constexpr (Entry::template runs_with<Lender, decltype(announced)>) {
            Lender lender{*this, 0};

            Entry::run(lender, announced);
          } else if constexpr (Entry::template runs_with<Lender, decltype(announced), decltype(announcer())>) {
            Lender lender{*this, 0};

            Entry::run(lender, announced, announcer());
          } else {
            on(typename Entry::Type{}, announced);
          }
        });
      }

      // What an entry that announces is given to announce with.
      [[tbc::generic]] inline auto announcer() noexcept {
        return [this](auto&& event) {
          announce(event);
        };
      }

      void on(resources::agents::ObservePanes listener, const state::memory::events::PtyServiced& event);

      // The requests clients send, run by their entries, for clients/serve.
      struct Requests {
        Runtime& runtime;

        [[tbc::generic]] inline void run(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage) {
          runtime.dispatch(identity, payload, storage);
        }
      };

      // Runs the periodic entries of a phase of the wake; the soonest one of them needs the loop
      // again.
      template <dispatch::Phase When>
      [[tbc::generic]] inline std::chrono::nanoseconds wake(std::chrono::steady_clock::time_point now) {
        auto timeout = std::chrono::nanoseconds::max();

        dispatch::Entries::intervals<When>([&]<typename Entry> {
          Lender lender{*this, 0};
          const auto next = [&] {
            if constexpr (Entry::template runs_with<Lender, std::chrono::steady_clock::time_point, decltype(announcer())>) {
              return Entry::run(lender, now, announcer());
            } else {
              return Entry::run(lender, now);
            }
          };

          if constexpr (std::same_as<decltype(next()), void>) {
            next();
          } else {
            timeout = std::min(timeout, next());
          }
        });

        return timeout;
      }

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
          requires std::same_as<Grant, dispatch::Calls<resources::Monitor<ProcessTable, NativeHostDetail>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.monitor_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<resources::HostClipboard<>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.runtime_clipboard_;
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
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::agents::Observing>>>
        [[tbc::generic]] inline auto lend() {
          return resources::agents::Observing<decltype(runtime.observations_)>{runtime.observations_, runtime.model_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::panes::MediaWork>>>
        [[tbc::generic]] inline auto lend() {
          return resources::panes::MediaWork<decltype(runtime.media_), Panes>{runtime.media_, runtime.model_, runtime.clients_, runtime.panes_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<AgentFileService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.agent_files_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<DescriptionService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.descriptions_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<DescentService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.descents_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<ShellGitService>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.shell_git_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<HostMetricsService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.metrics_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<WorkspaceGitService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.workspace_git_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<ClientWriter>>>
        [[tbc::generic]] inline auto lend() {
          return ClientWriter{runtime.memory_, runtime.model_, StateProjection{runtime.workspaces_, runtime.agents_, runtime.metrics_, runtime.client_layouts_, runtime.proxy_}, runtime.panes_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Requests>>
        [[tbc::generic]] inline auto lend() {
          return Requests{runtime};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<ClientAdmission>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.admissions_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Workers>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.background_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<DeferredReports>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.deferred_reports_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<ExecutionService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.executions_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<MediaService>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.media_;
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
          requires std::same_as<Grant, dispatch::Writes<resources::Review>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.review_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<resources::Agents>>
        [[tbc::generic]] inline const auto& lend() {
          return runtime.agents_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::workspaces::Tabs>>>
        [[tbc::generic]] inline auto lend() {
          return resources::workspaces::Tabs<decltype(runtime.panes_)>{runtime.workspaces_, runtime.model_, runtime.panes_, runtime.clients_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::agents::Prompts>>>
        [[tbc::generic]] inline auto lend() {
          return resources::agents::Prompts<decltype(runtime.panes_)>{runtime.agents_, {runtime.panes_, runtime.model_.panes}, runtime.model_.workspaces, runtime.model_.worktrees, runtime.clients_, runtime.client_layouts_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::Workspaces>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.workspaces_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<RuntimeModel>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.model_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<RuntimeModel>>
        [[tbc::generic]] inline const auto& lend() {
          return runtime.model_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<ClientLayouts>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.client_layouts_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Writes<resources::Agents>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.agents_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<AgentManifests>>
        [[tbc::generic]] inline const auto& lend() {
          return runtime.model_.manifests;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<ClientLayouts>>
        [[tbc::generic]] inline const auto& lend() {
          return runtime.client_layouts_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Reads<telar::runtime::Worktrees>>
        [[tbc::generic]] inline const auto& lend() {
          return runtime.model_.worktrees;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<resources::worktrees::Checkouts>>
        [[tbc::generic]] inline auto lend() {
          return resources::worktrees::Checkouts{runtime.model_.worktrees, runtime.model_.workspace_revision};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::panes::Terminals>>>
        [[tbc::generic]] inline auto lend() {
          return resources::panes::Terminals<decltype(runtime.panes_)>{runtime.panes_, runtime.model_.panes};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<ReportAgentCommand>>
        [[tbc::generic]] inline auto lend() {
          return [&background = runtime.background_](const ClientSession& client, const ReportAgentCommand& request, const RequestContext& context) {
            submitBackground(background, client, request, context);
          };
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<resources::files::TouchNote>>
        [[tbc::generic]] inline auto lend() {
          return [&background = runtime.background_](const resources::files::TouchNote& note) {
            if constexpr (requires { background.noteTouch(note); }) {
              background.noteTouch(note);
            }
          };
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Passes<resources::review::ReviewRequest>>
        [[tbc::generic]] inline auto lend() {
          return [&owner = runtime](resources::review::ReviewRequest&& request) {
            owner.askReview(std::move(request));
          };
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
          requires std::same_as<Grant, dispatch::Calls<resources::editor::Opening>>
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

      void handle(std::uint64_t identity, const VerifyPaneDescent& message);

      // Values for a completion: found where the pane's shell runs, from its own PATH and
      // directory when its integration reported them.

      // A command's completion spec, for a command the pane's shell runs. A remote shell's
      // commands are its host's, which this runtime cannot tell.

      // What a completion asks for, from the PATH and shell of the pane's shell where its
      // integration reported them, this runtime's PATH otherwise.
      // The request shares the names the pane's shell reported, region `a`.
      // The review: an editor's, an older window's measure, which does nothing, a window's clicks, and the CLI's.
      // The explorer's requests on files, each answered on the files worker.
      // What an editor told the runtime besides what it drew, to the client that drives it.
      void relay(PaneRef<NvimBody> pane);
      void readClipboard(PaneRef<NvimBody> pane, bool asked);
      // Answers a client's question about an editor's buffers with the ones its query matches.
      void answerBuffers(PaneRef<NvimBody> pane);
      // Tells every window the files an editor wrote, which it lists again.
      void tellWritten(PaneRef<NvimBody> pane);

      void handle(std::uint64_t identity, const CompleteClipboardDesktop& message);

      void deliverHistoryChanges();

      template <typename Message>
      static void submitBackground(Background& background, const ClientSession& client, const Message& message, RequestContext context = {});

      static bool isHistoryRequest(ClientTag tag) noexcept;

      void collectBackground();

      // Hands the review's worker a request, with the worktrees and agents only this thread
      // knows; whoever asked is told when too many wait.
      void askReview(resources::review::ReviewRequest&& request);

      [[nodiscard]] resources::Review::Sight reviewSight() const noexcept;
      // A pane `ssh` reached: its files, its shell's words and what its providers offer come from its host.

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

      std::chrono::nanoseconds publish(Clock::time_point now);

      // A due report runs as its client's next request, its payload and the client's frames held apart
      // from the client meanwhile.
      void answerDeferredReports();

      void stop() noexcept;

      ConcurrentMemory& memory_;
      Poller& poller_;
      Background& background_;
      ProxyClientConfiguration proxy_;
      RuntimeModel model_;
      state::memory::Shutdown shutdown_;
      Clients clients_;
      resources::Limits limits_;
      resources::HostClipboard<> runtime_clipboard_;
      resources::clipboard::AttachmentStaging attachments_;
      ClientAdmission<Polled> admissions_;
      ClientLayouts client_layouts_;
      Panes panes_;
      Workspaces workspaces_;
      resources::Worktrees worktrees_;
      ExecutionService<Polled> executions_;
      ProcessInspector process_inspector_;
      Agents agents_;
      ProcessProbe<ProcessInspector> process_probe_;
      PaneObservationService<Agents, resources::Limits, ProcessProbe<ProcessInspector>, Background> observations_;
      MediaService<Polled, resources::Limits, Background> media_;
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
      resources::Review review_;
      [[no_unique_address]] diagnostics::RuntimeTelemetry telemetry_;
      static constexpr auto pane_poll_interval = std::chrono::milliseconds{100};
      Clock::time_point next_pane_poll_;
      // Set when SIGCHLD arrives; true at first so a child that exited before the loop is reaped.
      bool children_exited_ = true;
    };

    template <EventLoop Poller, typename Background>
      requires BackgroundExecutor<Background, ConcurrentMemory>
    Runtime(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy = {}) -> Runtime<Poller, Background>;

    extern template class Runtime<dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries>, RuntimeBackground>;

  }
}
