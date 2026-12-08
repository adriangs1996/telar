module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.agents.observations;

import std;
import telar.tbc;

import telar.runtime.agent_observation.snapshot;
import telar.runtime.workers.request_worker;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.process_probe;

import telar.runtime.host.process_table;
import telar.sys.process;
import telar.wire.monitor;

import telar.runtime.agent_observation.pane_observer.processor;

import telar.wire.vocabulary;
import telar.platform.primitives;
import telar.runtime.diagnostics.line;
import telar.runtime.terminal.control;
import telar.base.diagnostics;
import telar.base.memory.allocators;
import telar.config.runtime;
import telar.platform.events;
import telar.runtime.agent_observation.description_generator;
import telar.runtime.shell_events.event;
import telar.platform.process;

namespace telar::runtime {
  using namespace state::memory;
}

// observation_service
export {
  namespace telar::runtime::resources::agents {

    template <typename Agents>
    concept AgentObservationSink = requires(Agents& agents, Pane& pane, AgentSignal signal, ObservationTime time) {
      { agents.find(pane.id, pane.generation) } -> std::convertible_to<const Agent*>;
      { agents.observeScreen(pane, signal, time) } -> std::same_as<void>;
      { agents.observeProcess(pane, ProcessProbeResult{}) } -> std::same_as<void>;
    };

    template <typename Limits>
    concept ObservationLimitSink = requires(Limits& limits, const LimitReach& reach) {
      { limits.report(reach) } -> std::same_as<void>;
    };

    // Observes pane screens and processes on a worker. The model and the agents are lent to each call.
    // Kept whole: tests instantiate it with their own fakes (observation_test's UnusedAgents and DirectoryOnlyProbe).
    template <typename Agents, ObservationLimitSink Limits, PaneProcessProbe Probe, HistoryEventSink History>
      requires AgentObservationSink<Agents>
    class [[tbc::generic]] Observations {
      using Processor = ObservationProcessor<Probe, History>;

    public:
      inline explicit Observations(Limits& limits, const AgentManifests& manifests, Probe& probe, History& history)
          : limits_(limits),
            worker_(std::in_place, manifests, probe, history) {}

      // Not inlined: publish() calls it on every wake, and its locals in publish()'s frame would span stack
      // pages that each cost a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] inline void refresh(RuntimeModel& model, Agents& agents) {
        collect(model, agents);
        if (pending_) {
          return;
        }

        typename Processor::Request request;

        enqueueRetired(model, request);
        const auto panes = model.panes.items();
        const bool sole = model.panes.size() == 1;
        const auto now = std::chrono::steady_clock::now();

        for (std::size_t visited = 0; visited < panes.size() && request.count < request.entries.size(); ++visited) {
          const auto slot = next_slot_++ % panes.size();
          // What a terminal prints is read for the agent in it; another kind of pane prints nothing.
          auto* const pane = panes[slot];
          if (pane == nullptr || !asTerminal(pane)) {
            continue;
          }

          enqueue(request, agents, *pane, sole, now);
          if (request.count == request.entries.size()) {
            break;
          }
        }

        if (request.count != 0) {
          pending_ = worker_.submit(request);
        }
      }

      inline void observe(RuntimeModel& model, Agents& agents, std::uint64_t pane_id) {
        collect(model, agents);
        auto* found = model.panes.find(pane_id);
        if (pending_ || found == nullptr || !asTerminal(found)) {
          return;
        }

        typename Processor::Request request;

        enqueue(request, agents, *found, model.panes.size() == 1, std::chrono::steady_clock::now());
        if (request.count != 0) {
          pending_ = worker_.submit(request);
        }
      }

      inline void collect(RuntimeModel& model, Agents& agents) {
        if (!pending_) {
          return;
        }

        worker_.collect([&](const Processor::Result& result) {
          apply(model, agents, result);
        });
      }

      inline void finish(RuntimeModel& model) noexcept {
        for (;;) {
          worker_.wait([&](const Processor::Result& result) {
            pending_ = false;
            for (const auto& entry : std::span{result.entries}.first(result.count)) {
              entry.observer->complete();
            }
          });

          typename Processor::Request request;

          for (auto* stored : model.panes.items()) {
            const auto pane = asTerminal(stored);
            if (!pane || !pane->body.observer->seal()) {
              continue;
            }

            request.entries.atMut(request.count++).observer = pane->body.observer;
            if (request.count == request.entries.size()) {
              break;
            }
          }

          enqueueRetired(model, request);
          if (request.count == 0) {
            return;
          }

          pending_ = worker_.submit(request);
        }
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

    private:
      inline void apply(RuntimeModel& model, Agents& agents, const Processor::Result& result) {
        pending_ = false;
        for (const auto& entry : std::span{result.entries}.first(result.count)) {
          entry.observer->complete();
        }

        for (const auto& entry : std::span{result.entries}.first(result.count)) {
          TELAR_DIAGNOSTIC(model.metrics.observation.merge(entry.screen.metrics));
          if (entry.screen.failed) {
            limits_.report(LimitReach{.name = "history.observation_failures", .noun = "failed observations", .route = "history"});
          }

          applyEntry(model, agents, entry);
        }
      }

      // Applies one pane's observation, unless the pane is gone or exited since it was taken.
      inline static void applyEntry(RuntimeModel& model, Agents& agents, const Processor::ResultEntry& entry) {
        auto* found = findPane(model.panes, {.id = entry.pane, .generation = entry.generation});
        auto pane = asTerminal(found);
        if (!pane || pane->core.exit_status) {
          return;
        }

        if (entry.process_recheck) {
          pane.getMut().core.process_recheck_running = false;
          ++pane.getMut().core.process_rechecks;
        }

        pane.getMut().body.shell_markers = entry.screen.shell_markers && !entry.screen.failed;
        if (pane->core.input_revision == entry.input_revision) {
          pane.getMut().body.needs_foreground_observation = entry.screen.needs_foreground;
        }

        const auto directory = entry.observer->observedDirectory();
        if (pane->core.cwd_revision == entry.cwd_revision && !directory.empty() && pane->core.cwd != directory) {
          pane.getMut().core.cwd.assign(directory);
          ++pane.getMut().core.cwd_revision;
        }

        // Whether the observation still describes the pane's process, asked once: it reads the
        // terminal's foreground group with a system call.
        const bool current = entry.process_result && (entry.process_result->inspected || entry.process_result->ports_inspected) && observes(*pane, *entry.process_result);

        if (entry.process_result && entry.process_result->inspected) {
          TELAR_DIAGNOSTIC(diagnostics::accumulate(model.metrics.agent_process_inspections));
          TELAR_DIAGNOSTIC(diagnostics::accumulate(model.metrics.agent_process_misses, entry.process_result->provider == AgentProvider::unknown));
          model.panes.revision += current && applyProcess(agents, pane.getMut().core, *entry.process_result);
        }

        if (entry.process_result && entry.process_result->ports_inspected) {
          model.panes.revision += current && applyPorts(pane.getMut().core, *entry.process_result);
        }

        if (entry.screen.signal) {
          agents.observeScreen(pane.getMut().core, *entry.screen.signal, entry.screen.time);
        }
      }

      // The request shares the observers of region `a`.
      inline static void enqueueRetired(tbc::mut_a<RuntimeModel> model, tbc::mut_a<typename Processor::Request> request) noexcept {
        auto* link = &model.retired_observers;

        while (*link && request.count < request.entries.size()) {
          auto& observer = **link;
          if (observer.idle()) {
            auto next = std::move(observer.retiredNextMut());

            *link = std::move(next);
            --model.retired_observer_count;
            continue;
          }

          if (observer.seal()) {
            request.entries.atMut(request.count++).observer = *link;
          }

          link = &observer.retiredNextMut();
        }
      }

      // A sole pane discovers its foreground group on the worker; others read it here. A program's
      // listening ports are read again every `ports_interval`, output or not.
      inline void enqueue(tbc::mut_a<typename Processor::Request> request, const Agents& agents, tbc::mut_a<Pane> core, bool sole, std::chrono::steady_clock::time_point now) {
        PaneRef<TerminalBody> pane{.core = core, .body = *core.asMut<TerminalBody>()};

        if (const auto drop = pane.body.observer->takeDrop()) {
          limits_.report(*drop);
        }

        const bool probe_process = !pane.core.exit_status;
        // An agent's card shows no ports, so its pane is not read for them.
        const auto* agent = agents.find(pane.core.id, pane.core.generation);
        const bool ports_due = probe_process && agent == nullptr && !pane.core.foreground_shell && now - pane.core.ports_checked >= ports_interval;
        if (!pane.body.observer->seal(probe_process && (pane.core.process_recheck_requested || ports_due))) {
          return;
        }

        request.entries.atMut(request.count++) = {.pane = pane.core.id, .generation = pane.core.generation, .provider = AgentProvider::unknown, .observer = pane.body.observer, .probe_process = probe_process};
        auto& entry = request.entries.atMut(request.count - 1);

        entry.input_revision = pane.core.input_revision;
        entry.process_request = {pane.core.id, pane.core.generation, pane.core.cwd_revision, pane.core.process_id, 0};
        entry.process_request.cache = pane.core.process_cache;
        if (agent != nullptr) {
          entry.provider = agent->provider;
          entry.tracked_agent = true;
        }

        if (probe_process) {
          entry.process_request.discover_foreground = sole;
          if (!entry.process_request.discover_foreground) {
            entry.process_request.foreground = pane.body.process->foregroundProcessGroup().valueOr(0);
          }

          entry.process_request.recheck = pane.core.process_recheck_requested;
          entry.process_request.ports = ports_due;
          pane.core.process_recheck_running = pane.core.process_recheck_requested;
          pane.core.process_recheck_requested = false;
          if (ports_due) {
            pane.core.ports_checked = now;
          }
        }
      }

      inline static bool observes(PaneRef<TerminalBody> pane, const ProcessProbeResult& observation) {
        return pane.core.generation == observation.request.generation && !pane.core.exit_status && pane.core.process_id == observation.request.root && pane.body.process->foregroundProcessGroup().valueOr(0) == observation.request.foreground;
      }

      // Whether the pane list changed, for an observation of the pane's current process.
      inline static bool applyPorts(Pane& pane, const ProcessProbeResult& observation) {
        if (pane.listening_ports == observation.ports) {
          return false;
        }

        pane.listening_ports = observation.ports;

        return true;
      }

      // Whether the pane list changed, for an observation of the pane's current process.
      inline static bool applyProcess(Agents& agents, Pane& pane, const ProcessProbeResult& observation) {
        pane.process_cache = observation.cache;
        bool listed = false;

        if (!observation.name.view().empty() && pane.foreground.view() != observation.name.view()) {
          pane.foreground = observation.name;
          ++pane.foreground_revision;
          listed = true;
        }

        // A command pane execs its program in place of the launching shell, so the root holding the
        // terminal is an idle shell only while it still runs one.
        const auto shell = observation.request.foreground == observation.request.root && !loginShellScript(pane.foreground.view()).empty();
        if (listed || pane.foreground_group != observation.request.foreground || pane.foreground_shell != shell) {
          // The ports belonged to the previous program; the next observation reads the new one's.
          pane.foreground_since = std::chrono::steady_clock::now();
          pane.foreground_group = observation.request.foreground;
          pane.foreground_shell = shell;
          pane.listening_ports = {};
          pane.ports_checked = {};
          listed = true;
        }

        agents.observeProcess(pane, observation);

        return listed;
      }

      static constexpr std::chrono::seconds ports_interval{2};

      Limits& limits_;
      ObservationWorker<Processor> worker_;
      std::size_t next_slot_ = 0;
      bool pending_ = false;
    };

  }
}

export namespace telar::runtime::resources::agents {

  // The observations' worker answered.
  struct Observed {};

  // The observations as the agents' entries call them, with the model the composition binds.
  template <typename Service>
  struct Observing {
    tbc::mut_a<Service> service;
    tbc::mut_a<RuntimeModel> model;
  };

}
