module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.panes.executions;

import std;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.event_loop;

import telar.platform.process;

export import :execution;
import telar.wire.vocabulary;
import telar.wire.execution;
import telar.wire.nvim;
import telar.runtime.terminal.control;
import telar.runtime.host.stream_read_buffer;
import telar.runtime.state.memory.slot_store;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/execution_service.cppm
export {
  namespace telar::runtime {

    template <EventLoop Poller>
    class ExecutionService {
    public:
      explicit ExecutionService(ConcurrentMemory& memory, Poller& poller, resources::Limits& limits);

      ~ExecutionService();

      ExecutionService(const ExecutionService&) = delete;
      ExecutionService& operator=(const ExecutionService&) = delete;
      ExecutionService(ExecutionService&&) = delete;
      ExecutionService& operator=(ExecutionService&&) = delete;

      void request(RuntimeModel& model, ClientSession& client, const ExecutionRequest& request);

      void event(const Event& event);

      bool refresh(RuntimeModel& model) noexcept;

      void disconnect(std::uint64_t client_id);

    private:
      [[nodiscard]] Execution<ConcurrentMemory>* find(std::uint64_t identity) const noexcept;

      Execution<ConcurrentMemory>& start(RuntimeModel& model, std::uint64_t client_id, const ExecutionRequest& request);

      std::uint64_t administration(RuntimeModel& model);

      void releaseAdministration(RuntimeModel& model) noexcept;

      void receiveInput(Execution<ConcurrentMemory>& execution, std::uint64_t client_id, const ExecutionRequest& request);

      static void flushInput(Poller& poller, Execution<ConcurrentMemory>& execution);

      static void closeInput(Poller& poller, Execution<ConcurrentMemory>& execution) noexcept;

      static void unwatch(Poller& poller, Execution<ConcurrentMemory>& execution) noexcept;

      // The reply to the request that started an execution says `starting`,
      // before the spawning thread confirms the child; later replies report it
      // running.
      void send(ClientSession& client, const Execution<ConcurrentMemory>& execution, const ExecutionRequest& request, bool started = false);

      void list(ClientSession& client, const ExecutionRequest& request);

      static constexpr std::size_t capacity = 32;
      ConcurrentMemory& memory_;
      Poller& poller_;
      resources::Limits& limits_;
      SlotStore<Execution<ConcurrentMemory>, capacity, ConcurrentMemory> executions_;
      std::uint64_t administration_ = 0;
    };

    extern template class ExecutionService<NativeEventLoop<ConcurrentMemory>>;

  }
}
