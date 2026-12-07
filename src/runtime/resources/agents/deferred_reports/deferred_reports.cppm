module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.agents.deferred_reports;

import std;
import telar.tbc;

import telar.runtime.agents.snapshot;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.process_table;
import telar.wire.monitor;

import telar.runtime.resources.worktrees.git_probe;
import telar.wire.vocabulary;
import telar.wire.agents;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.clipboard;
import telar.base.memory.allocators;
import telar.config.runtime;
import telar.platform.events;
import telar.runtime.agents.description_generator;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// deferred_reports
export {
  namespace telar::runtime::resources::agents {

    enum class ReportDecision : std::uint8_t {
      accepted,
      deferred,
      rejected,
    };

    // Kept here: the message is any of the protocol's, an open set no unit can instantiate ahead.
    template <typename Message>
    [[tbc::generic]] ds::Option<ReporterIdentity> reporterOf(const AgentManifests& manifests, const Message& message) noexcept {
      if constexpr (std::same_as<Message, ReportAgent> || std::same_as<Message, ReportAgentTitle> || std::same_as<Message, ReportAgentProgress>) {
        return ReporterIdentity{message.pane_id, message.pane_generation, message.provider};
      } else if constexpr (std::same_as<Message, ReportAgentCommand>) {
        return ReporterIdentity{message.pane_id, message.pane_generation, manifests.named(message.provider)};
      } else {
        return ds::none;
      }
    }

    template <typename Agents>
    concept ReporterAgents = requires(const Agents& agents, std::uint64_t pane, std::uint64_t generation) {
      { agents.find(pane, generation) } -> std::convertible_to<const Agent*>;
    };

    // Holds a report back until the pane's process is checked again. A held report keeps its payload in
    // its client; the runtime takes it out to replay it.
    // Kept whole: tests instantiate it with their own fake Agents (deferred_reports_test's RecordedAgents).
    template <ReporterAgents Agents>
    class [[tbc::generic]] DeferredReports {
    public:
      // The clients whose held reports are due, in the order they were held.
      struct Due {
        ds::Array<std::uint64_t, client_capacity> clients{};
        std::size_t count = 0;

        [[nodiscard]] inline std::span<const std::uint64_t> ids() const noexcept {
          return std::span{clients}.first(count);
        }
      };

      inline ReportDecision evaluate(PaneStore& panes, const Agents& agents, ClientSession& client, ReporterIdentity reporter, std::span<const Byte> payload) {
        if (reporter.provider == AgentProvider::unknown) {
          return ReportDecision::accepted;
        }

        auto* pane = &requireReporterPane(panes, client, {.id = reporter.pane, .generation = reporter.generation});

        if (accepts(agents, reporter)) {
          return ReportDecision::accepted;
        }

        const auto rejection = reportingRejection(agents, client, *pane);
        auto& report = client.deferred_report;

        if (report.answering) {
          if (report.answer_rechecked && rejection) {
            pane->rejected_reporter = rejection;
          }

          return ReportDecision::rejected;
        }

        if (rejection && pane->rejected_reporter == rejection) {
          return ReportDecision::rejected;
        }

        report.payload.clear();
        report.payload.extend({payload.begin(), payload.end()});
        report.reporter = reporter;
        report.required_recheck = pane->process_rechecks + (pane->process_recheck_running ? 2 : 1);
        report.observed = ObservationTime::now();
        report.sequence = ++sequence_;
        report.pending = true;
        client.connection.flagsMut().read_paused = true;
        pane->process_recheck_requested = true;
        ++pending_;
        return ReportDecision::deferred;
      }

      inline void cancel(ClientSession& client) noexcept {
        if (client.deferred_report.pending) {
          client.deferred_report.pending = false;
          client.connection.flagsMut().read_paused = false;
          --pending_;
        }
      }

      // Marks whether each due report's process was checked again.
      inline Due due(Clients& clients, const PaneStore& panes, const Agents& agents, ObservationTime now) const {
        Due due;

        if (pending_ == 0) {
          return due;
        }

        ds::Array<const ClientSession*, client_capacity> ready{};

        for (auto* client : clients.items()) {
          if (client == nullptr || !client->deferred_report.pending) {
            continue;
          }

          auto& report = client->deferred_report;
          const auto* pane = findPane(panes, {.id = report.reporter.pane, .generation = report.reporter.generation});
          const bool gone = pane == nullptr || pane->exit_status;
          const bool timed_out = now.nanoseconds - report.observed.nanoseconds >= report_timeout.count();
          const bool rechecked = !gone && pane != nullptr && report.rechecked(pane->process_rechecks);
          const bool accepted = !gone && accepts(agents, report.reporter);
          if (gone || timed_out || rechecked || accepted) {
            report.answer_rechecked = rechecked || accepted;
            ready.atMut(due.count++) = client;
          }
        }

        auto ordered = ready.viewMut().first(due.count);

        std::ranges::sort(ordered, [](const auto* left, const auto* right) {
          return std::bit_cast<std::int64_t>(left->deferred_report.sequence - right->deferred_report.sequence) < 0;
        });

        for (std::size_t index = 0; index < due.count; ++index) {
          if (const auto* const client = ordered[index]; client != nullptr) {
            due.clients.atMut(index) = client->id;
          }
        }

        return due;
      }

      // Releases a due report to be answered and exchanges its payload with the caller's empty one, which
      // must share the client's allocator, as Rust's `mem::swap`.
      inline void open(ClientSession& client, ds::Vec<Byte, ConcurrentMemory>& payload) noexcept { // NOLINT(bugprone-exception-escape): the payloads share the client's allocator, so the swap hands storage over without allocating
        cancel(client);
        client.deferred_report.answering = true;
        client.connection.flagsMut().read_paused = false;
        std::swap(payload, client.deferred_report.payload);
      }

      // Ends the answer and gives the payload's storage back to the client.
      inline static void close(ClientSession& client, ds::Vec<Byte, ConcurrentMemory>& payload) noexcept { // NOLINT(bugprone-exception-escape): the payloads share the client's allocator, so the swap hands storage over without allocating
        payload.clear();
        std::swap(payload, client.deferred_report.payload);
        client.deferred_report.answering = false;
      }

    private:
      inline static bool accepts(const Agents& agents, ReporterIdentity reporter) noexcept {
        const auto* agent = agents.find(reporter.pane, reporter.generation);

        return agent == nullptr || agent->evidence.accepts(reporter.provider);
      }

      inline static ds::Option<RejectedReporter> reportingRejection(const Agents& agents, const ClientSession& client, const Pane& pane) noexcept {
        const auto* agent = agents.find(pane.id, pane.generation);
        if (agent == nullptr || !agent->agent_identity || !agent->process_identity) {
          return ds::none;
        }

        const auto group = agent->process_identity->pid;
        const auto member = agent->agent_identity->pid;
        const auto root = pane.process_id;
        const auto lineage = client.verified_lineage.ancestors();

        for (std::size_t index = 0; index < lineage.size(); ++index) {
          if (lineage[index] != member && lineage[index] != group && lineage[index] != root) {
            continue;
          }

          if (index == 0 || lineage[index - 1] == member || lineage[index - 1] == group) {
            return ds::none;
          }

          return RejectedReporter{group, member, lineage[index - 1]};
        }

        return ds::none;
      }

      static constexpr std::chrono::nanoseconds report_timeout = std::chrono::seconds{2};
      std::uint64_t sequence_ = 0;
      std::size_t pending_ = 0;
    };

  }
}
