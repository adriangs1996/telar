module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.agents.descriptions;

import std;
import telar.runtime.dispatch;
import telar.tbc;

import telar.runtime.shell_events.event;
import telar.runtime.workers.request_worker;

import telar.runtime.resources.history;
import telar.wire.vocabulary;
#if (TELAR_DIAGNOSTICS)
#endif

import telar.runtime.agent_observation.description_generator;

import telar.base.memory.allocators;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/description_service.cppm
export {
  namespace telar::runtime::resources::agents {

    template <typename Agents>
    concept DescriptionObserver = requires(Agents& agents, const DescriptionResult& result) {
      { agents.enableDescriptions(true) } noexcept -> std::same_as<void>;
      { agents.nextDescription() } -> std::same_as<ds::Option<DescriptionRequest>>;
      { agents.completeDescription(result) } -> std::same_as<ds::Option<HistorySessionTitle>>;
    };

    // Generates session descriptions on a worker; the agents it describes are lent to each call.
    // Kept whole: Agents is resources::Agents, from a module that imports this one.
    template <ConcurrentAllocator Memory, DescriptionObserver Agents, HistoryEventSink History>
    class [[tbc::generic]] Descriptions {
    public:
      inline explicit Descriptions(Memory& memory, History& history, const DescriptionOptions& options)
          : history_(history) {
        if (!options.arguments.empty()) {
          worker_.emplace(std::in_place, memory, options);
        }
      }

      [[nodiscard]] inline bool enabled() const noexcept {
        return worker_.hasValue();
      }

      // Not inlined: publish() calls it on every wake, and its locals in publish()'s frame would span stack
      // pages that each cost a page fault after a pane's fork() (see SqliteConnection::read).
      [[gnu::noinline]] inline void tick(Agents& agents) {
        if (!worker_) {
          return;
        }

        collect(agents);
        if (!pending_) {
          if (auto request = agents.nextDescription()) {
            pending_ = worker_.getMut().submit(*request);
          }
        }
      }

      inline void collect(Agents& agents) {
        if (!pending_) {
          return;
        }

        worker_.getMut().collect([&](const DescriptionResult& result) {
          pending_ = false;
          if (const auto title = agents.completeDescription(result)) {
            history_.recordHistory(HistoryEventView{.kind = HistoryEventKind::session_title, .session = {}, .title = *title});
          }
        });
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_ ? worker_->descriptor() : -1;
      }

    private:
      History& history_;
      ds::Option<ObservationWorker<DescriptionGenerator<Memory>>> worker_;
      bool pending_ = false;
    };

  }
}

export namespace telar::runtime::resources::agents {

  // The worker that describes the agents' work answered.
  struct Described {};

}
