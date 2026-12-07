module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.server.composition;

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

import telar.runtime.agent_observation.description_generator;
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
import telar.runtime.shell_events.event;
import telar.runtime.host.event_loop;
import telar.runtime.state.memory.slot_store;
import telar.runtime.dispatch;
import telar.runtime.resources.review;
import telar.runtime.resources.files.touches;
import telar.runtime.resources.editor;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.dispatch.entry_table;
import telar.runtime.resources.workspaces;
import telar.runtime.host.host_metrics;
import telar.runtime.traffic.proxy.client_configuration;
import telar.runtime.terminal.shell_integration.git_context;
import telar.runtime.transport.connection;
import telar.runtime.traffic.tap.protocol;
import telar.runtime.git.git_probe;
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
      state::disk::Options session;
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

    // The composition: owns the model, the client table and every resource, and lends each entry
    // what its Access declares (Lender). dispatch::Loop runs the entries; the composition gives it
    // the hooks it asks for. A request names its client by identity, and code looks the client up
    // again after any call that can change the table, as Rust code holds an index across a
    // mutation, not a reference.
    // Shared by what the loop lends: an entry's grants, its announcer and the requests it runs
    // borrow it at once, as a Rust world behind a RefCell.
    template <EventLoop Poller, typename Background>
      requires BackgroundExecutor<Background, ConcurrentMemory>
    class [[tbc::shared]] Composition {
      using Agents = resources::Agents;
      // The poller every resource watches its descriptors with: its tokens name their source
      // (dispatch::Polled, which server wraps the native poller in).
      using Polled = Poller;
      using Panes = resources::Panes<Poller, Background>;
      using Workspaces = resources::Workspaces;
      using Descents = resources::panes::Descents<ProcessInspector>;
      using Loop = dispatch::Loop<dispatch::Entries, Composition>;

      friend Loop;

    public:
      explicit Composition(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy = {});

      void run();

      // Generic over the caller's capture source, the proxy in production.
      template <CaptureEventSource Captures>
      [[tbc::generic]] inline void run(Captures& captures) {
        plugins::IgnoreEvents plugins;

        run(captures, plugins);
      }

      // Generic over the caller's capture and plugin event sources, the proxy and the plugin service in
      // production; each ready event goes to its entries in the implementation unit.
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
          auto timeout = wake(now);

          TELAR_DIAGNOSTIC(model_.metrics.system = metrics_.diagnostics());
          TELAR_DIAGNOSTIC(timeout = std::min(timeout, telemetry_.tick(model_, clients_, memory_, diagnostics::TelemetryServices{.captures = captures, .background = background_}, Clock::now())));

          for (const auto& event : poller_.wait(timeout, ready.viewMut())) {
            if (!deliver(event)) {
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

      // Hands a ready event to its entries; false once a stop signal arrives.
      bool deliver(const Event& event);

      // Runs the wake's periodic entries and the saved session's tick; how long the loop may sleep.
      std::chrono::nanoseconds wake(Clock::time_point now);

      // ---- What dispatch::Loop asks of the composition.

      [[nodiscard]] [[tbc::generic]] inline auto lender(std::uint64_t identity) noexcept {
        return Lender{*this, identity};
      }

      // The saved session's worker, the proxy's captures or the plugins finished some work.
      void finished();

      [[nodiscard]] bool stopping() const noexcept;

      // Whether a client's request runs now: its first request decides the client's role, and an
      // agent's report waits for its pane to be observed first, or is refused if it is not its
      // pane's agent's.
      template <typename Message>
      bool admit(std::uint64_t identity, const Message& message, std::span<const Byte> payload);

      template <typename Message>
      void submit(std::uint64_t identity, const Message& message);

      // A failed request answers its client unless the request dropped it.
      void fail(std::uint64_t identity, const RequestFailed& failure);

      void reach(const LimitReach& limit);

      [[nodiscard]] diagnostics::RuntimeCounters& counters() noexcept;

      // The state an entry of the loop borrows for the request of one client
      // (dispatch::Access asks for each grant).
      struct Lender {
        Composition& runtime;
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
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::agents::SessionFiles>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.agent_files_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::agents::Descriptions>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.descriptions_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::panes::Descents>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.descents_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<ShellGitService>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.shell_git_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::monitor::HostMetrics>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.metrics_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::workspaces::Git>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.workspace_git_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<resources::LimitsDelivery>>
        [[tbc::generic]] inline auto lend() {
          return resources::LimitsDelivery{.limits = runtime.limits_, .ledger = runtime.model_.limits};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::clients::ClientWriter>>>
        [[tbc::generic]] inline auto lend() {
          return resources::clients::ClientWriter{runtime.memory_, runtime.model_, resources::clients::StateProjection{runtime.workspaces_, runtime.agents_, runtime.metrics_, runtime.client_layouts_, runtime.proxy_}, runtime.panes_};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Requests>>
        [[tbc::generic]] inline auto lend() {
          return typename Loop::Requests{runtime};
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::clients::Admission>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.admissions_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Workers>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.background_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::agents::DeferredReports>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.deferred_reports_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::workspaces::Executions>>>
        [[tbc::generic]] inline auto& lend() {
          return runtime.executions_;
        }

        template <typename Grant>
          requires std::same_as<Grant, dispatch::Calls<dispatch::Of<resources::panes::Media>>>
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
          // The review's worker is handed the worktrees and agents only this thread knows; whoever
          // asked is told when too many wait.
          return [&owner = runtime](resources::review::ReviewRequest&& request) {
            resources::panes::Editors<Panes> editors{owner.panes_, owner.model_.panes};

            owner.review_.ask(std::move(request), {.panes = owner.model_.panes, .agents = owner.agents_, .manifests = owner.model_.manifests, .worktrees = owner.model_.worktrees}, editors, owner.clients_);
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

      template <typename Message>
      static void submitBackground(Background& background, const ClientSession& client, const Message& message, RequestContext context = {});

      // Says goodbye to the clients, saves the session and ends the panes.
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
      resources::clients::Admission<Polled> admissions_;
      ClientLayouts client_layouts_;
      Panes panes_;
      Workspaces workspaces_;
      resources::Worktrees worktrees_;
      resources::workspaces::Executions<Polled> executions_;
      ProcessInspector process_inspector_;
      Agents agents_;
      ProcessProbe<ProcessInspector> process_probe_;
      resources::agents::Observations<Agents, resources::Limits, ProcessProbe<ProcessInspector>, Background> observations_;
      resources::panes::Media<Polled, resources::Limits, Background> media_;
      resources::agents::DeferredReports<Agents> deferred_reports_;
      Descents descents_;
      state::disk::SavedSession<Agents> session_;
      resources::monitor::HostMetrics<NativeHostMetrics> metrics_;
      resources::Monitor<ProcessTable, NativeHostDetail> monitor_;
      resources::workspaces::Git<WorkspaceGitProbe> workspace_git_;
      ShellGitService shell_git_;
      // Where telar keeps its own files, and the Neovim and configuration found there for the
      // editor pane being made.
      resources::editor::Opening editor_opening_;
      // The agents and panes the editors were last told of.
      resources::Completion completion_;
      // The entries of a directory and the providers' words on a host `ssh` reached, beside its
      // shell's words, which shell_words_ asks for: Tab asks for them at once.
      // This runtime's PATH, read once: nothing in the runtime changes it.
      resources::agents::SessionFiles<ConcurrentMemory, Agents> agent_files_;
      // What the changes of the explorers move, from their request to their answer.
      resources::files::Moves file_moves_;
      // The changes that move files, until the editors were told what they move.
      resources::files::HeldChanges held_changes_;
      resources::agents::Descriptions<ConcurrentMemory, Agents, Background> descriptions_;
      resources::Review review_;
      [[no_unique_address]] diagnostics::RuntimeTelemetry telemetry_;
    };

    template <EventLoop Poller, typename Background>
      requires BackgroundExecutor<Background, ConcurrentMemory>
    Composition(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy = {}) -> Composition<Poller, Background>;

    extern template class Composition<dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries>, RuntimeBackground>;

  }
}
