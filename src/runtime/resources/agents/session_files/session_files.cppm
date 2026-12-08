module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.agents.session_files;

import std;
import telar.tbc;

import telar.runtime.agent_observation.snapshot;
import telar.runtime.workers.request_worker;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.wire.monitor;

import telar.wire.vocabulary;
import telar.platform.primitives;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// agent_file_service
export {
  namespace telar::runtime::resources::agents {

    template <typename Agents>
    concept SessionFileObserver = requires(Agents& agents, const SessionFileResult& result, std::chrono::steady_clock::time_point now) {
      { agents.nextSessionFile(now) } -> std::same_as<ds::Option<SessionFileRequest>>;
      { agents.completeSessionFile(result, now) } -> std::same_as<void>;
    };

    // Reads agents' session files on a worker; the agents are lent to each call.
    // Kept whole: Agents is resources::Agents, from a module that imports this one.
    template <ConcurrentAllocator Memory, SessionFileObserver Agents>
    class [[tbc::generic]] SessionFiles {
    public:
      inline explicit SessionFiles(Memory& memory)
          : worker_(std::in_place, memory) {}

      // Not inlined: publish() calls it on every wake, and its locals in publish()'s frame would span stack
      // pages that each cost a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] inline void tick(Agents& agents, std::chrono::steady_clock::time_point now) {
        collect(agents);
        if (!pending_) {
          if (const auto request = agents.nextSessionFile(now)) {
            pending_ = worker_.submit(*request);
          }
        }
      }

      inline void collect(Agents& agents) {
        if (!pending_) {
          return;
        }

        worker_.collect([&](const SessionFileResult& result) {
          pending_ = false;
          agents.completeSessionFile(result, std::chrono::steady_clock::now());
        });
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

    private:
      ObservationWorker<SessionFileReader<Memory>> worker_;
      bool pending_ = false;
    };

  }
}

export namespace telar::runtime::resources::agents {

  // The worker that reads the agents' session files answered.
  struct SessionFilesRead {};

}
