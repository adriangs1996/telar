module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.core.execution_service;

import std;
import telar.tbc;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.event_loop;
import telar.runtime.transport.connection;

import telar.platform.process;


export import :execution;
import telar.wire.vocabulary;
import telar.wire.execution;
import telar.wire.nvim;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.runtime.host.stream_read_buffer;
import telar.config.runtime;
import telar.runtime.state.memory.slot_store;
import telar.base.ds;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/client_admission.cppm
export {
  namespace telar::runtime {

    template <EventLoop Poller>
    class ClientAdmission {
    public:
      explicit ClientAdmission(Poller& poller, resources::Limits& limits);

      ~ClientAdmission();

      ClientAdmission(const ClientAdmission&) = delete;
      ClientAdmission& operator=(const ClientAdmission&) = delete;
      ClientAdmission(ClientAdmission&&) = delete;
      ClientAdmission& operator=(ClientAdmission&&) = delete;

      void begin(std::size_t clients, FileDescriptor descriptor);

      // Generic over the caller's admission, a callable; the handshake advances in the implementation unit.
      template <typename Admit>
      [[tbc::generic]] inline void event(const Event& event, const Admit& admit) {
        auto descriptor = advance(event);
        if (!descriptor) {
          return;
        }

        try {
          admit(std::move(descriptor.getMut()));
        } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): a client the runtime cannot admit is closed with its descriptor; the others carry on
        }
      }

      void expire(std::chrono::steady_clock::time_point now) noexcept;

      void clear() noexcept;

    private:
      // Advances the handshake an event names; the descriptor of the client it accepts, if any.
      ds::Option<FileDescriptor> advance(const Event& event);

      [[nodiscard]] std::uint64_t token(std::size_t slot) const noexcept;

      void drop(std::size_t slot) noexcept;

      static constexpr std::size_t capacity = 16;
      ds::Array<ds::Option<ClientHandshake>, capacity> pending_;
      ds::Array<std::uint64_t, capacity> generations_{};
      std::size_t count_ = 0;
      Poller& poller_;
      resources::Limits& limits_;
    };

    extern template class ClientAdmission<NativeEventLoop<ConcurrentMemory>>;

  }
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
