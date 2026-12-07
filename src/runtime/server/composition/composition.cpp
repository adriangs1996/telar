module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.server.composition;

import telar.runtime.resources.clients.delivery;

import telar.runtime.resources.workspaces.open_editor;
import telar.wire.clients;
import telar.sys.process;
import telar.platform.process;
import telar.platform.paths;
import telar.plugins;
import telar.runtime.terminal.text_reader;
import telar.base.text.utf8;
import telar.base.ds;
import telar.runtime.resources.limits;
import telar.runtime.resources.monitor;
import telar.runtime.resources.clipboard;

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
  Composition<Poller, Background>::Composition(ConcurrentMemory& memory, Poller& poller, Background& background, const RuntimeOptions& options, ProxyClientConfiguration proxy)
      : memory_(memory),
        poller_(poller),
        background_(background),
        proxy_(proxy),
        model_(memory, options.graphics),
        clients_(memory),
        attachments_(options.attachments),
        // A fresh start sets the previous session aside once it owns the socket, so a start that finds
        // a runtime running leaves that runtime's session alone, and before it listens, so a client
        // that finds the socket finds the session set aside.
        admissions_(poller_, limits_, options.socket, [&memory, &options] {
          if (options.fresh && !options.session.path.empty()) {
            state::disk::FileStore<ConcurrentMemory>::setAside(memory, options.session.path);
          }
        }),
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
    for (const int descriptor : background_.descriptors()) {
      poller_.watch(descriptor, Polled::template token<resources::clients::Replied>(0));
    }

    if (session_.descriptor() >= 0) {
      poller_.watch(session_.descriptor(), Polled::template token<dispatch::Finished>(0));
    }

    poller_.watch(observations_.descriptor(), Polled::template token<resources::agents::Observed>(0));
    poller_.watch(media_.descriptor(), Polled::template token<resources::panes::MediaProcessed>(0));
    poller_.watch(descents_.descriptor(), Polled::template token<resources::panes::DescentsChecked>(0));
    poller_.watch(metrics_.descriptor(), Polled::template token<resources::monitor::MetricsRead>(0));
    poller_.watch(monitor_.descriptor(), Polled::template token<resources::monitor::ProcessesRead>(0));
    poller_.watch(runtime_clipboard_.descriptor(), Polled::template token<resources::clipboard::ClipboardRead>(0));
    poller_.watch(workspace_git_.descriptor(), Polled::template token<resources::workspaces::GitRead>(0));
    poller_.watch(shell_git_.descriptor(), Polled::template token<resources::panes::RepositoryRead>(0));
    poller_.watch(review_.descriptor(), Polled::template token<resources::review::Reviewed>(0));
    for (const auto descriptor : completion_.descriptors()) {
      poller_.watch(descriptor, Polled::template token<resources::completion::WordsFound>(0));
    }

    poller_.watch(worktrees_.detectionDescriptor(), Polled::template token<resources::worktrees::WorktreesDetected>(0));
    poller_.watch(agent_files_.descriptor(), Polled::template token<resources::agents::SessionFilesRead>(0));
    if (descriptions_.descriptor() >= 0) {
      poller_.watch(descriptions_.descriptor(), Polled::template token<resources::agents::Described>(0));
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Composition<Poller, Background>::run() {
    IgnoreCaptureEvents captures;

    run(captures);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  bool Composition<Poller, Background>::deliver(const Event& event) {
    return Loop{*this}.route(event);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  std::chrono::nanoseconds Composition<Poller, Background>::wake(Clock::time_point now) {
    return std::min(Loop{*this}.wake(now), session_.tick(model_, client_layouts_, agents_, now));
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Composition<Poller, Background>::finished() {
    session_.collect();
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  bool Composition<Poller, Background>::stopping() const noexcept {
    return shutdown_.requested;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  template <typename Message>
  bool Composition<Poller, Background>::admit(std::uint64_t identity, const Message& message, std::span<const Byte> payload) {
    auto& client = requireClient(clients_, identity);
    if (client.role == ClientRole::undecided) {
      if constexpr (std::same_as<Message, RequestRuntimeState>) {
        client.role = message.interactive ? ClientRole::interactive : ClientRole::control;
      } else {
        client.role = dispatch::Entries::control(static_cast<ClientTag>(payload.front())) ? ClientRole::control : ClientRole::interactive;
      }
    }

    const auto reporter = resources::agents::reporterOf(model_.manifests, message);
    if (!reporter) {
      return true;
    }

    const auto decision = deferred_reports_.evaluate(model_.panes, agents_, requireClient(clients_, identity), *reporter, payload);
    if (decision == resources::agents::ReportDecision::rejected) {
      std::uint64_t request_id = 0;

      if constexpr (requires { message.request_id; }) {
        request_id = message.request_id;
      }

      requireClient(clients_, identity).connection.send(RequestFailed{.request_id = request_id, .code = FailureCode::foreign_process, .message = "The report belongs to another agent"});
      return false;
    }

    if (decision == resources::agents::ReportDecision::deferred) {
      // A report that cannot wait for its pane to be observed is dropped.
      try {
        observations_.observe(model_, agents_, reporter->pane);
      } catch (...) {
        auto& deferred = requireClient(clients_, identity);

        deferred_reports_.cancel(deferred);
        deferred.deferred_report.payload.clear();
        throw;
      }

      return false;
    }

    return true;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  template <typename Message>
  void Composition<Poller, Background>::submit(std::uint64_t identity, const Message& message) {
    const auto& client = requireClient(clients_, identity);

    submitBackground(background_, client, message, RequestContext{.persistent_client = client.role == ClientRole::interactive});
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Composition<Poller, Background>::fail(std::uint64_t identity, const RequestFailed& failure) {
    if (auto* client = clients_.find(identity)) {
      client->connection.send(failure);
    }
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Composition<Poller, Background>::reach(const LimitReach& limit) {
    limits_.report(limit);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  diagnostics::RuntimeCounters& Composition<Poller, Background>::counters() noexcept {
    return model_.metrics;
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  template <typename Message>
  void Composition<Poller, Background>::submitBackground(Background& background, const ClientSession& client, const Message& message, RequestContext context) {
    if constexpr (std::same_as<Message, OpenEditor>) {
      if (client.editor_source != 0) {
        throw RequestError{FailureCode::resource_limit, "An editor request is already pending"};
      }
    }

    background.submit(client.id, message, context);
  }

  template <EventLoop Poller, typename Background>
    requires BackgroundExecutor<Background, ConcurrentMemory>
  void Composition<Poller, Background>::stop() noexcept {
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
        client->connection.write(resources::clients::ResponseProjection{memory_, model_});
      } catch (...) { // NOLINT(bugprone-empty-catch): the goodbye is best effort; the client is dropped either way
      }

      Loop{*this}.announce(state::memory::events::ClientUnreachable{.client = identity});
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

  template class Composition<dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries>, RuntimeBackground>;

}
