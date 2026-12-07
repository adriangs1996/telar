module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.server.runtime;

import telar.runtime.resources.clients.delivery;

import telar.runtime.resources.workspaces.open_editor;
import telar.runtime.resources.review.deliver_results;
import telar.platform.events;
import telar.wire.clients;
import telar.runtime.nvim.editor;
import telar.runtime.nvim.frames;
import telar.runtime.resources.editor.read_nvim_output;
import telar.runtime.resources.completion.deliver_words;
import telar.runtime.resources.history.watch;
import telar.runtime.resources.search.path_index;
import telar.sys.process;
import telar.platform.process;
import telar.platform.error;
import telar.platform.paths;
import telar.plugins;
import telar.runtime.terminal.text_reader;
import telar.base.text.utf8;
import telar.runtime.diagnostics.line;
import telar.runtime.agents.observation.processor;
import telar.base.ds;
import telar.runtime.resources.limits;
import telar.runtime.resources.monitor;
import telar.runtime.resources.clipboard;
import telar.runtime.state.memory.geometry_lease;
import telar.runtime.resources.panes.paste;
import telar.runtime.resources.files.release_held_changes;
import telar.runtime.resources.panes.reap_exited;
import telar.runtime.resources.panes.read_pty_output;
import telar.runtime.resources.panes.search_text;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime {

  namespace {

    // A null manifests option means the built-in ones, the option's default.
    const AgentManifests& manifestsOf(const RuntimeOptions& options) noexcept {
      if (options.manifests == nullptr) {
        return builtinManifests();
      }

      return *options.manifests;
    }

  }

  PluginDelivery::PluginDelivery(resources::Limits& limits) noexcept
      : limits_(limits) {}

  void PluginDelivery::reportMetrics(const plugins::TapMetrics& now) {
    reportGrowth(now.dropped_queue, previous_.dropped_queue, {.name = "plugins.tap.queue_depth", .noun = "exchanges", .value = plugins::Limits::queue_depth});
    reportGrowth(now.dropped_bytes, previous_.dropped_bytes, {.name = "plugins.tap.max_held_bytes", .noun = "bytes", .value = plugins::Limits::held_bytes});
    reportGrowth(now.timeouts, previous_.timeouts, {.name = "plugins.tap.reply_timeout_ms", .noun = "ms", .value = std::chrono::duration_cast<std::chrono::milliseconds>(plugins::Limits::reply_deadline).count()});
    reportGrowth(now.disabled, previous_.disabled, {.name = "plugins.tap.restart_limit", .noun = "restarts in 10 min", .value = plugins::Limits::restarts});
    previous_ = now;
  }

  void PluginDelivery::publish(Clients& clients, const NotificationBody& body) {
    const Notification notification{body};
    ds::Array<Byte, validation_bytes> validation{};
    std::span<Byte> remaining{validation.viewMut()};

    try {
      Codec::encode(notification, remaining);
    } catch (const EncodingError&) {
      return;
    }

    resources::Clients::publish(clients, notification);
  }

  void PluginDelivery::reportGrowth(std::uint64_t current, std::uint64_t previous, const LimitReach& reach) {
    if (current > previous) {
      limits_.report(reach);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  Runtime<Poller, Background>::Runtime(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy)
      : memory_(memory),
        poller_(poller),
        background_(background),
        proxy_(proxy),
        // A fresh start sets the previous session aside once it owns the socket, so a start that finds
        // a runtime running leaves that runtime's session alone, and before it listens, so a client
        // that finds the socket finds the session set aside.
        listener_(options.socket, [&memory, &options] {
          if (options.fresh && !options.session.path.empty()) {
            checkpoint::FileStore<ConcurrentMemory>::setAside(memory, options.session.path);
          }
        }),
        model_(memory, options.graphics),
        clients_(memory),
        attachments_(options.attachments),
        admissions_(poller_, limits_),
        client_layouts_(memory),
        panes_(memory, poller_, limits_, resources::panes::LaunchOptions{.socket = options.socket, .proxy = proxy, .control_policy = options.control_policy, .shell_integration = options.shell_integration, .ssh_integration = options.ssh_integration, .ssh_control = options.ssh_control, .agent_plans = options.agent_plans}, background),
        workspaces_(memory),
        worktrees_(limits_),
        executions_(memory, poller_, limits_),
        process_inspector_(manifestsOf(options)),
        agents_(memory),
        process_probe_(process_inspector_),
        observations_(limits_, manifestsOf(options), process_probe_, background_),
        media_(poller_, limits_),
        descents_(process_inspector_),
        session_(memory),
        metrics_(Clock::now()),
        monitor_(memory, process_inspector_, ProcessTable{memory}, NativeHostDetail{}),
        workspace_git_(limits_, memory),
        shell_git_(memory),
        editor_opening_(memory),
        completion_(memory, options.configuration_directory, {.enabled = options.shell_completion, .user_configuration = options.shell_completion_configuration, .cache_directory = options.data_home, .control_directory = options.ssh_control}, {.enabled = !options.ssh_control.empty(), .control_directory = options.ssh_control}),
        agent_files_(memory),
        file_moves_(memory),
        held_changes_(memory),
        descriptions_(memory, background_, options.descriptions),
        review_(memory, {.database = ds::String<ConcurrentMemory>{memory, options.review.empty() ? std::string_view{":memory:"} : options.review}.data(), .program = options.cli_executable, .configuration = options.review_configuration, .profile = options.review_profile, .data_home = options.data_home}),
        telemetry_(options.socket, proxy.status()) {
    model_.cli_executable = options.cli_executable;
    model_.capture_output = options.capture_output;
    model_.manifests = manifestsOf(options);
    agents_.enableDescriptions(descriptions_.enabled());
    session_.configure(model_, panes_, client_layouts_, options.session);
    poller_.watch(listener_.descriptor(), Polled::template token<resources::clients::Listener>(0));
    for (const int descriptor : background_.descriptors()) {
      poller_.watch(descriptor, Polled::template token<dispatch::Finished>(0));
    }

    if (session_.descriptor() >= 0) {
      poller_.watch(session_.descriptor(), Polled::template token<dispatch::Finished>(0));
    }

    poller_.watch(observations_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(media_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(descents_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(metrics_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(monitor_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(runtime_clipboard_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(workspace_git_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(shell_git_.descriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(review_.descriptor(), Polled::template token<dispatch::Finished>(0));
    for (const auto descriptor : completion_.descriptors()) {
      poller_.watch(descriptor, Polled::template token<dispatch::Finished>(0));
    }

    poller_.watch(worktrees_.detectionDescriptor(), Polled::template token<dispatch::Finished>(0));
    poller_.watch(agent_files_.descriptor(), Polled::template token<dispatch::Finished>(0));
    if (descriptions_.descriptor() >= 0) {
      poller_.watch(descriptions_.descriptor(), Polled::template token<dispatch::Finished>(0));
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::run() {
    IgnoreCaptureEvents captures;

    run(captures);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  bool Runtime<Poller, Background>::route(const Event& event) {
    if (event.kind == EventKind::signal) {
      if (event.descriptor == SIGCHLD) {
        children_exited_ = true;
        return true;
      }

      shutdown_.requested = true;
      return false;
    }

    if (dispatch::Entries::finished(event.token)) {
      collectBackground();
      return true;
    }

    const auto identity = Polled::identity(event.token);

    dispatch::Entries::readable(event.token, [&]<typename Entry, typename Source> {
      read(Source{}, identity, event);
    });

    return true;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::read(resources::clients::Listener /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
    accept();
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::read(resources::clients::Handshake /*source*/, std::uint64_t identity, const Event& event) {
    admissions_.event(identity, event, [this](FileDescriptor descriptor) {
      admitClient(std::move(descriptor));
    });
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::read(resources::clients::Connection /*source*/, std::uint64_t identity, const Event& event) {
    clientEvent(identity, event);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::read(resources::panes::Pty /*source*/, std::uint64_t identity, const Event& event) {
    paneEvent(identity, event);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::read(resources::panes::Nvim /*source*/, std::uint64_t identity, const Event& event) {
    paneEvent(identity, event);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  template <typename Source>
    requires std::same_as<Source, resources::panes::ExecutionOutput> || std::same_as<Source, resources::panes::ExecutionError> || std::same_as<Source, resources::panes::ExecutionInput>
  void Runtime<Poller, Background>::read(Source /*source*/, std::uint64_t identity, const Event& event) {
    executions_.template event<Source>(identity, event);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::accept() {
    constexpr unsigned accept_batch = 16;

    for (unsigned index = 0; index < accept_batch; ++index) {
      FileDescriptor descriptor;

      // A connection the runtime cannot take is no reason to stop it, and every pane with it.
      try {
        descriptor = listener_.accept();
      } catch (const SystemError&) {
        return;
      }

      if (!descriptor) {
        // Out of descriptors or memory, the listener rests until publish takes it back.
        if (listener_.waitDescriptor() < 0) {
          poller_.readInterest(listener_.descriptor(), Polled::template token<resources::clients::Listener>(0), false);
          listener_resting_ = true;
        }

        return;
      }

      try {
        admissions_.begin(clients_.size(), std::move(descriptor));
      } catch (const std::exception&) {
        return;
      }
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::admitClient(FileDescriptor descriptor) {
    const auto identity = clients_.nextId();
    auto client = ds::makeBox<ClientSession>(memory_, memory_, identity, std::move(descriptor));

    client.getMut().connection.flagsMut().negotiated = true;
    client.getMut().peer_identity = process_inspector_.peer(client->connection.descriptor());
    const auto handle = clients_.insert(identity, std::move(client));
    auto& admitted = requireClient(clients_, identity);

    admitted.event_identity = handle;
    try {
      if (handle > Polled::maximum_identity) {
        throw std::bad_alloc{};
      }

      poller_.watch(admitted.connection.descriptor(), Polled::template token<resources::clients::Connection>(handle));
    } catch (...) {
      dropClient(identity);
      throw;
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::dropClient(std::uint64_t identity) noexcept {
    auto* client = clients_.find(identity);
    if (client == nullptr) {
      return;
    }

    try {
      executions_.disconnect(identity);
    } catch (...) { // NOLINT(bugprone-empty-catch): the client's executions are let go best effort; dropping the client goes on
    }

    background_.cancel(identity);
    editor_opening_.forget(identity);
    deferred_reports_.cancel(*client);
    client->connection.flagsMut().closing = true;
    const int descriptor = client->connection.descriptor();

    panes_.detachAll(model_, clients_, identity);
    workspaces_.releaseHeldTabs(model_, panes_, clients_, identity);
    releaseAllGeometry(model_.workspaces, clients_, identity);
    Control::abandon(clients_, identity);
    poller_.remove(descriptor);
    clients_.erase(identity);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::deliverQueued() noexcept {
    limits_.deliver(model_, clients_);
    agents_.deliverSounds(clients_);
    workspaces_.deliverNotices(clients_);
    try {
      resources::panes::Editors<decltype(panes_)> editors{panes_, model_.panes};

      review_.tellEditorsAgents(reviewSight(), model_.workspaceRevision(), editors);
    } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): an editor not told shows the agents it last heard of, and is told with the next change
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::clientEvent(std::uint64_t handle, const Event& event) {
    auto* client = clients_.findHandle(handle);
    if (client == nullptr || client->connection.descriptor() != event.descriptor) {
      TELAR_DIAGNOSTIC(diagnostics::accumulate(model_.metrics.stale_client_messages));
      return;
    }

    const auto identity = client->id;

    try {
      if (event.kind == EventKind::readable) {
        if (client->connection.flags().read_paused) {
          return;
        }

        if (!client->connection.read()) {
          dropClient(identity);
          return;
        }

        receive(identity);
      } else {
        writeClient(identity, Clock::now());
      }

      if (auto* current = clients_.find(identity)) {
        updateWriteInterest(poller_, *current);
      }
    } catch (const std::exception&) {
      dropClient(identity);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::paneEvent(std::uint64_t handle, const Event& event) {
    TELAR_TRACE("runtime.paneEvent");
    auto* pane = model_.panes.findHandle(handle);
    if (pane == nullptr) {
      TELAR_DIAGNOSTIC(diagnostics::accumulate(model_.metrics.stale_pane_events));
      return;
    }

    visitPaneAs(*pane, [&](auto kind) {
      paneEvent(kind, event);
    });
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::paneEvent(PaneRef<TerminalBody> pane, const Event& event) {
    const auto identity = pane.core.id;
    Lender lender{*this, 0};

    if (!dispatch::Entry<"panes", resources::panes::ReadPtyOutput>::run(lender, pane, event, announcer())) {
      return;
    }

    // How much more it reads follows what its clients took of its frames.
    try {
      if (const auto observed = asTerminal(model_.panes.find(identity))) {
        media_.updateReadInterest(*observed);
      }
    } catch (const std::exception&) {
      if (const auto failed = asTerminal(model_.panes.find(identity))) {
        panes_.failOutput(*failed);
      }
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::paneEvent(PaneRef<ExplorerBody> /*pane*/, const Event& /*event*/) noexcept {}

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::paneEvent(PaneRef<NvimBody> pane, const Event& event) {
    Lender lender{*this, 0};

    dispatch::Entry<"editor", resources::editor::ReadNvimOutput>::run(lender, pane, event);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::receive(std::uint64_t identity) {
    Frames frames{memory_};

    requireClient(clients_, identity).connection.exchange(frames);
    bool remaining = false;

    try {
      remaining = Connection<ConcurrentMemory>::dispatch(
          frames,
          [&] {
            const auto* client = clients_.find(identity);

            return client != nullptr && !client->connection.flags().read_paused;
          },
          [&](std::span<const Byte> payload, DecodeStorage& storage) {
            if (!requireClient(clients_, identity).connection.flags().closing) {
              dispatch(identity, payload, storage);
            }
          }
      );
    } catch (...) {
      if (auto* client = clients_.find(identity)) {
        client->connection.exchange(frames);
      }

      throw;
    }

    if (auto* client = clients_.find(identity)) {
      client->connection.exchange(frames);
      client->connection.flagsMut().buffered_requests = remaining;
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  template <typename Entry, typename Message>
  void Runtime<Poller, Background>::request(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage) {
    const auto message = [&] {
      TELAR_DIAGNOSTIC(diagnostics::TimedScope timing{model_.metrics.decode});
      return Codec::decode<Message>(payload, storage);
    }();

    auto& client = requireClient(clients_, identity);
    if (client.role == ClientRole::undecided) {
      if constexpr (std::same_as<Message, RequestRuntimeState>) {
        client.role = message.interactive ? ClientRole::interactive : ClientRole::control;
      } else {
        client.role = dispatch::Entries::control(static_cast<ClientTag>(payload.front())) ? ClientRole::control : ClientRole::interactive;
      }
    }

    std::uint64_t request_id = 0;

    if constexpr (requires { message.request_id; }) {
      request_id = message.request_id;
    }

    try {
      if (const auto reporter = reporterOf(model_.manifests, message)) {
        const auto decision = deferred_reports_.evaluate(model_.panes, agents_, requireClient(clients_, identity), *reporter, payload);
        if (decision == ReportDecision::rejected) {
          requireClient(clients_, identity).connection.send(RequestFailed{.request_id = request_id, .code = FailureCode::foreign_process, .message = "The report belongs to another agent"});
          return;
        }

        if (decision == ReportDecision::deferred) {
          observeReporter(identity, *reporter);
          return;
        }
      }

      // An entry that runs on the loop runs here with the state it borrows; one of a background
      // thread goes to its worker, unless the runtime still handles it itself while its resource
      // moves.
      if constexpr (Entry::thread == dispatch::Thread::loop && Entry::template runs_with<Lender, const Message&>) {
        Lender lender{*this, identity};

        Entry::run(lender, message);
      } else if constexpr (Entry::thread == dispatch::Thread::loop && Entry::template runs_with<Lender, const Message&, decltype(announcer())>) {
        Lender lender{*this, identity};

        Entry::run(lender, message, announcer());
      } else if constexpr (Entry::thread != dispatch::Thread::loop && !requires { handle(identity, message); }) {
        submitBackground(background_, client, message, RequestContext{.persistent_client = client.role == ClientRole::interactive});
      } else {
        handle(identity, message);
      }
    } catch (const RequestError& error) {
      if (error.code() == FailureCode::resource_limit) {
        limits_.report(LimitReach{.name = "runtime.request_capacity", .route = "request"});
      }

      fail(identity, RequestFailed{.request_id = request_id, .code = error.code(), .message = error.what()});
    } catch (const JsonError& error) {
      fail(identity, RequestFailed{.request_id = request_id, .code = FailureCode::invalid_request, .message = error.what()});
    } catch (const SystemError& error) {
      fail(identity, RequestFailed{.request_id = request_id, .code = FailureCode::spawn_failed, .message = error.what()});
    } catch (const std::bad_alloc&) {
      limits_.report(LimitReach{.name = "runtime.memory", .route = "request"});
      fail(identity, RequestFailed{.request_id = request_id, .code = FailureCode::resource_limit, .message = "Runtime memory or capacity limit reached"});
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::observeReporter(std::uint64_t identity, ReporterIdentity reporter) {
    try {
      observations_.observe(model_, agents_, reporter.pane);
    } catch (...) {
      auto& deferred = requireClient(clients_, identity);

      deferred_reports_.cancel(deferred);
      deferred.deferred_report.payload.clear();
      throw;
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::fail(std::uint64_t identity, const RequestFailed& failure) {
    if (auto* client = clients_.find(identity)) {
      client->connection.send(failure);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::dispatch(std::uint64_t identity, std::span<const Byte> payload, DecodeStorage& storage) {
    TELAR_TRACE("runtime.dispatch");
    TELAR_DIAGNOSTIC(diagnostics::accumulate(model_.metrics.client_messages));
    const bool recognized = dispatch::Entries::request(static_cast<ClientTag>(payload.front()), [&]<typename Entry, typename Message> {
      request<Entry, Message>(identity, payload, storage);
    });

    if (!recognized) {
      throw EncodingError{"Unknown request tag"};
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::handle(std::uint64_t identity, const ExecutionRequest& message) {
    executions_.request(model_, requireClient(clients_, identity), message);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::handle(std::uint64_t identity, const VerifyPaneDescent& message) {
    Descents::verify(model_.panes, requireClient(clients_, identity), message);
    descents_.schedule(clients_);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::on(resources::agents::ObservePanes /*listener*/, const state::memory::events::PtyServiced& event) {
    observations_.observe(model_, agents_, event.pane);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::on(resources::clients::DropUnreachable /*listener*/, const state::memory::events::ClientUnreachable& event) {
    dropClient(event.client);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::askReview(resources::review::ReviewRequest&& request) {
    resources::panes::Editors<decltype(panes_)> editors{panes_, model_.panes};

    review_.ask(std::move(request), reviewSight(), editors, clients_);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  resources::Review::Sight Runtime<Poller, Background>::reviewSight() const noexcept {
    return {.panes = model_.panes, .agents = agents_, .manifests = model_.manifests, .worktrees = model_.worktrees};
  }

  // A client's editor configuration replaces this machine's: the window brings its own to each
  // machine it connects to. It is small and comes once a connection, so it is written here.
  namespace {

    // Takes the reply to an editor's read of the clipboard as a terminal's response queue does.
    struct ClipboardAnswer {
      NvimEditor& editor;

      bool tryPush(std::span<const std::uint8_t> bytes) {
        return editor.answerClipboard(bytes);
      }

      template <typename Owner>
      bool tryPushOwned(std::span<const std::uint8_t> bytes, const Owner& /*owner*/) {
        return editor.answerClipboard(bytes);
      }
    };

  }

  // Neovim put a clipboard register, and waits: the driver's clipboard is read as the policy
  // lets a terminal's program read it, and Neovim is answered with what was read, or with nothing
  // once nothing is under way.
  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::readClipboard(PaneRef<NvimBody> pane, bool asked) {
    auto& clipboard = pane.body.clipboard;
    if (!asked && !pane.body.clipboard_read && !clipboard.cancellation()) {
      return;
    }

    resources::Clipboard::advance(clients_, pane, Clock::now());
    if (asked) {
      pane.body.clipboard_read = true;
      clipboard.traditional("c;?", panes_.controlPolicy());
      resources::Clipboard::advance(clients_, pane, Clock::now());
    }

    if (!pane.body.clipboard_read) {
      return;
    }

    if (clipboard.hasReply()) {
      ClipboardAnswer answer{pane.body.editor};

      pane.body.clipboard_read = !clipboard.publish(answer);
    } else if (!clipboard.route()) {
      pane.body.clipboard_read = !pane.body.editor.answerClipboard({});
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::relay(PaneRef<NvimBody> pane) {
    const auto pulse = pane.body.editor.takePulse();
    if (pulse.listed) {
      answerBuffers(pane);
    }

    readClipboard(pane, pulse.clipboard_read);
    if (pulse.review) {
      pane.body.editor.takeReviews([&](std::string_view json) {
        resources::review::ReviewRequest request{memory_};

        request.kind = resources::review::ReviewRequestKind::editor;
        request.pane = pane.core.id;
        request.text.assign(json);
        request.path.assign(pane.core.cwd.view());
        askReview(std::move(request));
      });
    }

    // Every window lists the files of the machine, whether it shows the editor or not.
    if (pulse.written) {
      tellWritten(pane);
    }

    // Every client marks the files of every editor, whatever tab it shows.
    const auto tell_clients = [&](const NvimOpenFiles& message) {
      for (auto* client : clients_.items()) {
        if (client != nullptr && client->role == ClientRole::interactive) {
          client->connection.send(message);
        }
      }
    };

    if (pulse.files) {
      tellOpenFiles(pane.core.id, pane.body.editor.screen().files(), tell_clients);
    }

    for (std::uint32_t heard = 0; heard < pulse.heard; ++heard) {
      held_changes_.heard(pane.core.id);
    }

    if (pulse.heard != 0) {
      Lender lender{*this, 0};

      dispatch::Entry<"files", resources::files::ReleaseHeldChanges>::run(lender, Clock::now());
    }

    auto* driver = clients_.find(pane.body.driver);
    if (driver == nullptr || driver->attachment(pane.core.id) == nullptr) {
      return;
    }

    // What is yanked to a clipboard register is copied where the user types when the runtime's
    // policy lets programs write the clipboard. What runs in Neovim may yank without the person,
    // so `ask` holds it back as it holds back a terminal's program while no client can ask.
    if (pulse.copied && panes_.controlPolicy().clipboard_write == control::Access::allow) {
      driver->clipboard.replace(pane.core.id, byteView(pane.body.editor.clipboard()));
    }

    if (pulse.navigated) {
      driver->connection.send(NvimNavigated{.pane_id = pane.core.id, .direction = *pulse.navigated});
    }

    if (pulse.pick) {
      driver->connection.send(NvimPick{.pane_id = pane.core.id, .source = *pulse.pick});
    }

    if (pulse.opened) {
      driver->connection.send(NvimLink{.pane_id = pane.core.id, .uri = pane.body.editor.link()});
    }

    if (pulse.explore) {
      driver->connection.send(NvimExplore{.pane_id = pane.core.id, .path = pane.body.editor.explored()});
    }

    // Only a pane the runtime has: the window finds it in any tab.
    if (pulse.focus && model_.panes.find(*pulse.focus) != nullptr) {
      driver->connection.send(NvimGoTo{.pane_id = pane.core.id, .target = *pulse.focus});
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::tellWritten(PaneRef<NvimBody> pane) {
    const auto& written = pane.body.editor.written();
    const std::string_view text{written.text.data(), written.text.size()};
    ds::Array<std::string_view, max_nvim_open_files> paths{};
    std::size_t count = 0;

    for (const auto& slice : written.paths) {
      paths.atMut(count++) = slice.of(text);
    }

    const NvimFilesWritten message{.pane_id = pane.core.id, .paths = paths.view().first(count)};

    for (auto* client : clients_.items()) {
      if (client != nullptr && client->role == ClientRole::interactive) {
        client->connection.send(message);
      }
    }

    pane.body.editor.forgetWritten();
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::answerBuffers(PaneRef<NvimBody> pane) {
    const auto& listed = pane.body.editor.buffers();
    // An answer to a query asked before the one waiting leaves that one waiting for its own.
    if (!pane.body.buffer_query || pane.body.buffer_query->request_id != listed.token) {
      return;
    }

    const auto query = std::exchange(pane.body.buffer_query, ds::none);
    auto* client = clients_.find(query->client);
    if (client == nullptr || pane.core.cwd.view().empty()) {
      return;
    }

    struct Ranked {
      std::int32_t score = 0;
      std::uint32_t name = 0;
    };

    const std::string_view text{listed.text.data(), listed.text.size()};
    const auto wanted = query->query.view();
    const auto limit = std::min<std::size_t>(query->limit, FindPaths::maximum_limit);
    resources::search::FuzzyMatch<ConcurrentMemory> matcher{memory_};
    ds::Array<Ranked, FindPaths::maximum_limit> ranked{};
    std::size_t count = 0;
    bool truncated = false;

    for (std::uint32_t index = 0; index < listed.names.size(); ++index) {
      // Without a query the names stay as Neovim gave them, the most recently used first.
      const auto score = wanted.empty() ? ds::Option<std::int32_t>{-static_cast<std::int32_t>(index)} : matcher.score(listed.names[index].of(text), wanted);
      if (!score) {
        continue;
      }

      auto place = std::min(count, limit);

      while (place > 0 && ranked[place - 1].score < *score) {
        --place;
      }

      if (place == limit) {
        truncated = true;
        continue;
      }

      truncated = truncated || count == limit;
      count = std::min(count + 1, limit);
      std::ranges::move_backward(ranked.viewMut().subspan(place, count - place - 1), ranked.viewMut().subspan(place + 1, count - place - 1).end());
      ranked.atMut(place) = {.score = *score, .name = index};
    }

    // A match marks at most one place for each byte of the query.
    constexpr std::size_t positions_each = FindPaths::maximum_query_bytes;
    ds::Array<std::uint16_t, FindPaths::maximum_limit * positions_each> positions{};
    ds::Array<PathMatch, FindPaths::maximum_limit> matches{};
    // Lent once: each match views its own piece of it.
    const auto marked = positions.viewMut();

    for (std::size_t index = 0; index < count; ++index) {
      const auto name = listed.names[ranked[index].name].of(text);
      const auto marks = marked.subspan(index * positions_each, std::min<std::size_t>(wanted.size(), positions_each));

      if (!wanted.empty()) {
        static_cast<void>(matcher.score(name, wanted, marks));
      }

      matches.atMut(index) = {.path = name, .kind = PathKind::file, .positions = wanted.empty() ? std::span<const std::uint16_t>{} : std::span<const std::uint16_t>{marks}};
    }

    client->connection.send(PathResults{.request_id = query->request_id, .root = pane.core.cwd.view(), .scanned = static_cast<std::uint32_t>(listed.names.size()), .complete = true, .truncated = truncated, .matches = matches.view().first(count)});
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::handle(std::uint64_t identity, const CompleteClipboardDesktop& message) {
    Lender lender{*this, identity};

    // How much more the terminal reads follows what its clients took of its frames.
    dispatch::Entry<"panes", resources::panes::Paste>::run(lender, message, [this](PaneRef<TerminalBody> pane) {
      media_.updateReadInterest(pane);
    });
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  template <typename Message>
  void Runtime<Poller, Background>::submitBackground(Background& background, const ClientSession& client, const Message& message, RequestContext context) {
    if constexpr (std::same_as<Message, OpenEditor>) {
      if (client.editor_source != 0) {
        throw RequestError{FailureCode::resource_limit, "An editor request is already pending"};
      }
    }

    background.submit(client.id, message, context);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  bool Runtime<Poller, Background>::isHistoryRequest(ClientTag tag) noexcept {
    return dispatch::Entries::thread(tag) == dispatch::Thread::history;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::collectBackground() {
    TELAR_TRACE("runtime.collectBackground");
    session_.collect();
    observations_.collect(model_, agents_);
    media_.collect(model_, clients_, panes_);
    descents_.collect(clients_, model_.panes);
    answerDeferredReports();
    metrics_.collect();
    monitor_.collect([&](std::uint64_t identity, const auto& message) {
      if (auto* client = clients_.find(identity)) {
        client->connection.send(message);
      }
    });

    runtime_clipboard_.collect(clients_);
    workspace_git_.collect(model_, Clock::now());
    shell_git_.collect([&](const ShellGitResult& result) {
      auto pane = asTerminal(findPane(model_.panes, {.id = result.pane, .generation = result.generation}));
      if (pane && !pane->body.shell_state.remote && !(pane->core.git == result.summary)) {
        // The branch the commands the pane runs from now carry into the history.
        if (pane->core.git.branch.view() != result.summary.branch.view() && pane->body.observer) {
          const auto branch = result.summary.repository ? result.summary.branch.view() : std::string_view{};

          pane->body.observer->bytes(ObservationKind::branch, byteView(branch), ds::none);
        }

        pane.getMut().core.git = result.summary;
        ++pane.getMut().core.git_revision;
      }
    });

    completion_.collect([&](const auto& result) {
      Lender lender{*this, 0};

      dispatch::Entry<"completion", resources::completion::DeliverWords>::run(lender, result, announcer());
    },
        [&](const auto& result) {
          Lender lender{*this, 0};

          dispatch::Entry<"completion", resources::completion::DeliverWords>::run(lender, result, announcer());
        });

    worktrees_.collectDetected(model_.worktrees, model_.panes);
    agent_files_.collect(agents_);
    descriptions_.collect(agents_);
    if (const auto failures = background_.takeHistoryFailures()) {
      limits_.report(LimitReach{.name = "history.command_persistence", .noun = "failed events", .requested = failures, .route = "history"});
    }

    background_.collectWorktrees([&](const resources::worktrees::WorktreeProbeResult& result) {
      worktrees_.observed(model_.worktrees, result);
    });

    review_.collect([&](resources::review::ReviewResult& result) {
      Lender lender{*this, 0};

      dispatch::Entry<"review", resources::review::DeliverResults>::run(lender, result);
    });

    background_.collect([&](std::uint64_t client_id, ClientTag request_tag, std::span<const Byte> payload) {
      deliverBackgroundReply(client_id, request_tag, payload);
    });

    deliverHistoryChanges();
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::deliverHistoryChanges() {
    if constexpr (requires { background_.collectHistoryChanges([](const auto&) {}); }) {
      Lender lender{*this, 0};

      background_.collectHistoryChanges([&](const auto& change) {
        dispatch::Entry<"history", resources::history::PublishChanges>::run(lender, change);
      });
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::followMoves(std::uint64_t client_id, ClientTag request_tag, std::span<const Byte> payload) noexcept {
    std::size_t count = 0;

    try {
      count = file_moves_.answered(client_id, payload, request_tag == ClientTag::undo_file_changes);
    } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): a move no editor could be told of leaves its buffer where the file was, as a move made outside telar does
    }

    if (count == 0) {
      return;
    }

    resources::panes::Editors{panes_, model_.panes}.follow(file_moves_, count);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::deliverBackgroundReply(std::uint64_t client_id, ClientTag request_tag, std::span<const Byte> payload) {
    // Before the client is looked for: the files moved whether or not it is still here.
    if ((request_tag == ClientTag::change_files || request_tag == ClientTag::undo_file_changes) && file_moves_.waiting()) {
      followMoves(client_id, request_tag, payload);
    }

    if (request_tag == ClientTag::create_nvim_pane) {
      Lender lender{*this, 0};

      dispatch::Entry<"workspaces", resources::workspaces::OpenEditor>::run(lender, resources::editor::Answered{.client = client_id, .payload = payload});
      return;
    }

    if (request_tag == ClientTag::report_agent_command) {
      if (payload.front() == static_cast<Byte>(ServerTag::request_failed)) {
        limits_.report(LimitReach{.name = "history.command_persistence", .noun = "failed commands", .route = "history"});
      }

      return;
    }

    auto* client = clients_.find(client_id);
    if (client == nullptr || client->connection.flags().closing) {
      return;
    }

    try {
      if (payload.front() == static_cast<Byte>(ServerTag::editor_opened)) {
        deliverEditorReply(model_.panes, *client, payload);
      } else {
        const auto tag = static_cast<ServerTag>(payload.front());
        if (tag == ServerTag::history_results || tag == ServerTag::history_output || tag == ServerTag::history_stats_result || tag == ServerTag::history_command_stats || tag == ServerTag::history_workspaces || tag == ServerTag::command_suggestion) {
          client->connection.trySendPayload(payload);
        } else {
          client->connection.sendPayload(payload);
        }

        // An import sends its batches one after another on one connection, each once the last
        // is answered; any other history request is a control client's last.
        if (client->role == ClientRole::control && isHistoryRequest(request_tag) && request_tag != ClientTag::import_history) {
          client->connection.flagsMut().closing = true;
        }

        if (request_tag == ClientTag::open_editor) {
          client->editor_source = 0;
        }
      }

      updateWriteInterest(poller_, *client);
    } catch (...) {
      dropClient(client_id);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::deliverEditorReply(const PaneStore& panes, ClientSession& client, std::span<const Byte> payload) {
    constexpr std::size_t decode_scratch_bytes = 256;
    ds::Array<Byte, decode_scratch_bytes> scratch{};
    DecodeStorage storage{scratch.viewMut()};
    auto reply = Codec::decode<EditorOpened>(payload, storage);
    const auto* source = livePane(panes, {.id = client.editor_source, .generation = client.editor_generation});
    const auto* target = livePane(panes, {.id = reply.pane_id, .generation = reply.pane_generation});
    if (source == nullptr ||
        (reply.outcome == EditorOutcome::opened && (target == nullptr || target->location.workspace.id != source->location.workspace.id || target->location.tab_id != source->location.tab_id))) {
      reply.outcome = EditorOutcome::failed;
    }

    client.editor_source = 0;
    client.connection.send(reply);
  }

  // What a terminal needs between events: its clipboard requests advanced, its shell observed
  // when it changes the terminal without printing, its repository followed and its exit recorded.
  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::refreshPane(PaneRef<TerminalBody> pane, Clock::time_point now, bool poll_panes) {
    try {
      if (resources::Clipboard::advance(clients_, pane, now) && !pane.core.output_closed) {
        panes_.flushInput(pane);
        media_.updateReadInterest(pane);
      }
    } catch (const std::exception&) {
      panes_.failOutput(pane);
    }

    // A program can change the terminal without printing, as `read -s` does; one that
    // prints is observed as it reads.
    if (poll_panes && !pane.core.exit_status && pane.body.shell_state.phase != ShellPhase::prompt) {
      pane.body.observeShell();
    }

    followRepository(pane, shell_git_);
    if (pane.core.exit_status && pane.core.output_closed && !pane.core.exit_observed) {
      pane.body.observer->shellExit(*pane.core.exitCode());
      pane.core.exit_observed = true;
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::refreshPane(PaneRef<ExplorerBody> /*pane*/, Clock::time_point /*now*/, bool /*poll_panes*/) noexcept {}

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::refreshPane(PaneRef<NvimBody> pane, Clock::time_point /*now*/, bool /*poll_panes*/) {
    relay(pane);
    // What the editor queued outside a request of a client, as its theme is, is written now.
    if (pane.body.hasInput()) {
      panes_.flushEditor(pane);
    }

    const auto& screen = pane.body.editor.screen();

    // The pane's directory is the one Neovim last said it works in.
    if (pane.body.directory_at != screen.directoryAt()) {
      pane.body.directory_at = screen.directoryAt();
      if (!screen.directory().empty() && pane.core.cwd.view() != screen.directory()) {
        pane.core.cwd.assign(screen.directory());
        ++pane.core.cwd_revision;
      }
    }

    // A Neovim the editor could not attach to has nothing to show: its pane ends.
    if (pane.body.editor.state() == NvimState::failed && !pane.core.close_requested) {
      panes_.failEditor(pane);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::followRepository(PaneRef<TerminalBody> pane, ShellGitService& shell_git) {
    // A remote shell's repository is not on this host: forget the local one it left.
    if (pane.body.shell_state.remote && (pane.core.git.repository || !pane.core.git_directory.view().empty())) {
      pane.core.git = {};
      pane.core.git_directory.assign(std::string_view{});
      ++pane.core.git_revision;
    }

    // Back at the prompt after a command, or in another directory: read its repository.
    if (!pane.body.shell_zones || pane.body.shell_state.remote || pane.body.shell_state.phase != ShellPhase::prompt) {
      return;
    }

    // The zones are read and the repository's directory written apart, as Rust splits a borrow of a pane.
    const auto& zones = *pane.body.shell_zones;
    auto& git_directory = pane.core.git_directory;
    const auto directory = zones.directory();
    if (pane.core.git_commands != pane.body.shell_state.commands || git_directory.view() != directory) {
      pane.core.git_commands = pane.body.shell_state.commands;
      git_directory.assign(directory);
      shell_git.request(pane.core.id, pane.core.generation, directory);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::refreshServices(Clock::time_point now) {
    try {
      observations_.refresh(model_, agents_);
      answerDeferredReports();
      resources::panes::Terminals<decltype(panes_)> terminals{panes_, model_.panes};

      agents_.refresh(terminals, clients_, client_layouts_);
      agent_files_.tick(agents_, now);
      descriptions_.tick(agents_);
    } catch (const std::bad_alloc&) { // NOLINT(bugprone-empty-catch): a service that runs out of memory tries again on the next wake
    } catch (const RequestError&) {   // NOLINT(bugprone-empty-catch): a service that runs out of capacity tries again on the next wake
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::addMonitorRoots(resources::MonitorWork& work) const {
    // Each pane's shell, and whether an agent runs in the pane now.
    for (const auto* pane : model_.panes.items()) {
      if (work.root_count == work.roots.size()) {
        break;
      }

      if (pane == nullptr || pane->exit_status || pane->process_id <= 0) {
        continue;
      }

      const auto* agent = agents_.find(pane->id, pane->generation);
      const auto working = agent != nullptr && agent->status != AgentStatus::done && agent->status != AgentStatus::failed;

      work.roots.atMut(work.root_count++) = {.process = pane->process_id, .pane_id = pane->id, .agent = working};
    }

    // The windows and commands connected to the runtime are telar's processes too.
    for (const auto* client : clients_.items()) {
      if (work.client_count == work.clients.size()) {
        break;
      }

      if (client != nullptr && client->peer_identity) {
        work.clients.atMut(work.client_count++) = client->peer_identity->pid;
      }
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  std::chrono::nanoseconds Runtime<Poller, Background>::serveClient(std::size_t slot, Clock::time_point now) {
    auto timeout = std::chrono::nanoseconds::max();
    const auto* listed = clients_.items()[slot];
    if (listed == nullptr) {
      return timeout;
    }

    const auto identity = listed->id;

    if (listed->connection.flags().closing && !listed->connection.hasOutput()) {
      dropClient(identity);
      return timeout;
    }

    try {
      if (listed->connection.flags().closing) {
        auto& closing = requireClient(clients_, identity);

        closing.connection.write(ResponseProjection{memory_, model_});
        updateWriteInterest(poller_, closing);
        return timeout;
      }

      if (listed->connection.flags().buffered_requests && !listed->connection.flags().read_paused) {
        receive(identity);
        timeout = std::chrono::nanoseconds::zero();
      }

      if (resources::panes::SearchText::advance(model_.panes, requireClient(clients_, identity))) {
        timeout = std::chrono::nanoseconds::zero();
      }

      timeout = std::min(timeout, writeClient(identity, now));
      updateWriteInterest(poller_, requireClient(clients_, identity));
    } catch (const std::exception&) {
      dropClient(identity);
    }

    return timeout;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  std::chrono::nanoseconds Runtime<Poller, Background>::publish(Clock::time_point now) {
    TELAR_TRACE("runtime.publish");
    admissions_.expire(now);
    media_.collect(model_, clients_, panes_);
    // The longest a wake waits, and how soon it comes again while executions run.
    constexpr auto idle_wait = std::chrono::milliseconds{100};
    constexpr auto execution_wait = std::chrono::milliseconds{10};
    std::chrono::nanoseconds timeout = std::chrono::milliseconds{std::min<std::int64_t>(idle_wait.count(), dispatch::Entries::nearest_interval)};

    // The listener's rest is shorter than the longest wait: the next publish ends it.
    if (listener_resting_ && listener_.waitDescriptor() >= 0) {
      poller_.readInterest(listener_.descriptor(), Polled::template token<resources::clients::Listener>(0), true);
      listener_resting_ = false;
    }

    // Panes are polled for what changes without a sound on a beat, not on every wake: output
    // from any pane wakes the loop, and asking each of them would cost syscalls per pane.
    const bool poll_panes = now >= next_pane_poll_;
    if (poll_panes) {
      next_pane_poll_ = now + pane_poll_interval;
    }

    timeout = std::min(timeout, std::chrono::duration_cast<std::chrono::nanoseconds>(next_pane_poll_ - now));
    const bool reap = std::exchange(children_exited_, false) || poll_panes;

    for (auto* stored : model_.panes.items()) {
      if (stored == nullptr) {
        continue;
      }

      // SIGCHLD says a child exited; a closed output usually means it did. The beat catches a
      // child whose signal went to no one, such as one reaped while a test drives the loop.
      if (!stored->exit_status && (reap || stored->output_closed)) {
        stored->exit_status = reapProcess(*stored);
        model_.panes.revision += static_cast<std::uint64_t>(stored->exit_status.hasValue());
      }

      visitPaneAs(*stored, [&](auto kind) {
        refreshPane(kind, now, poll_panes);
      });
    }

    if (executions_.refresh(model_)) {
      timeout = std::min(timeout, std::chrono::nanoseconds{execution_wait});
    }

    refreshServices(now);

    // Periodic entries run on every wake, which comes at least as often as the nearest asks.
    dispatch::Entries::intervals([&]<typename Entry> {
      Lender lender{*this, 0};

      Entry::run(lender, now);
    });

    {
      Lender lender{*this, 0};

      dispatch::Entry<"panes", resources::panes::ReapExited>::run(lender, announcer());
    }

    timeout = std::min(timeout, session_.tick(model_, client_layouts_, agents_, now));
    timeout = std::min(timeout, metrics_.tick(now));
    timeout = std::min(timeout, monitor_.tick(now, [this](resources::MonitorWork& work) {
      addMonitorRoots(work);
    }));

    timeout = std::min(timeout, workspace_git_.tick(model_, now));
    {
      resources::panes::Editors<decltype(panes_)> editors{panes_, model_.panes};

      review_.askFinishedTurns(reviewSight(), editors, clients_);
    }

    deliverQueued();

    for (std::size_t slot = 0; slot < clients_.items().size(); ++slot) {
      timeout = std::min(timeout, serveClient(slot, now));
    }

    media_.start(model_, clients_, panes_);
    return timeout;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  std::chrono::nanoseconds Runtime<Poller, Background>::writeClient(std::uint64_t identity, Clock::time_point now) {
    StateProjection state{workspaces_, agents_, metrics_, client_layouts_, proxy_};
    const auto result = ClientDelivery{memory_, model_}.write(requireClient(clients_, identity), state, now);
    if (result.detach_pane) {
      panes_.release(model_, clients_, {.client = identity, .pane = *result.detach_pane});
    }

    return result.timeout;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::updateWriteInterest(Polled& poller, ClientSession& client) {
    const bool enabled = client.connection.hasOutput();
    if (enabled != client.connection.flags().write_interest) {
      poller.writeInterest(client.connection.descriptor(), Polled::template token<resources::clients::Connection>(client.event_identity), enabled);
      client.connection.flagsMut().write_interest = enabled;
    }

    const bool readable = !client.connection.flags().read_paused;
    if (readable != client.connection.flags().read_interest) {
      poller.readInterest(client.connection.descriptor(), Polled::template token<resources::clients::Connection>(client.event_identity), readable);
      client.connection.flagsMut().read_interest = readable;
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::answerDeferredReports() {
    const auto due = deferred_reports_.due(clients_, model_.panes, agents_, ObservationTime::now());

    for (const auto identity : due.ids()) {
      auto* client = clients_.find(identity);
      if (client == nullptr) {
        continue;
      }

      ds::Vec<Byte, ConcurrentMemory> payload{memory_};

      deferred_reports_.open(*client, payload);
      Frames frames{memory_};

      client->connection.exchange(frames);
      bool answered = false;
      bool failed_dispatch = false;

      try {
        if (!client->connection.flags().closing) {
          DecodeStorage storage{frames.decode.viewMut()};

          dispatch(identity, std::span<const Byte>{payload}, storage);
          answered = true;
        }
      } catch (...) {
        failed_dispatch = true;
      }

      if (auto* current = clients_.find(identity)) {
        if (failed_dispatch) {
          current->connection.closeImmediately();
        }

        current->connection.exchange(frames);
        DeferredReports<Agents>::close(*current, payload);
        if (answered) {
          updateWriteInterest(poller_, *current);
        }
      }
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Runtime<Poller, Background>::stop() noexcept {
    admissions_.clear();
    session_.finish(model_, client_layouts_, agents_);
    for (std::size_t slot = 0; slot < clients_.items().size(); ++slot) {
      auto* client = clients_.items()[slot];
      if (client == nullptr) {
        continue;
      }

      const auto identity = client->id;

      try {
        client->connection.send(RuntimeStopping{});
        client->connection.write(ResponseProjection{memory_, model_});
      } catch (...) { // NOLINT(bugprone-empty-catch): the goodbye is best effort; the client is dropped either way
      }

      dropClient(identity);
    }

    for (auto* pane : model_.panes.items()) { // NOLINT(misc-const-correctness): the pane's session is finished through its shared observer, a mutation tbc sees through the pane
      if (pane != nullptr) {
        signalProcess(*pane, SIGTERM);
        if (const auto terminal = asTerminal(pane)) {
          terminal->body.observer->finishSession();
        }
      }
    }

    observations_.finish(model_);
    media_.finish(model_);
  }

  template class Runtime<dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries>, RuntimeBackground>;

}
