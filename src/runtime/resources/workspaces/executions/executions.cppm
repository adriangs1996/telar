module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.workspaces.executions;

import std;
import telar.tbc;
import telar.sys.process;
import telar.platform.net;
import telar.platform.paths;
import telar.base.ds;
import telar.platform.primitives;
import telar.sys.posix;
import telar.base.diagnostics;
import telar.base.memory.allocators;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.event_loop;

import telar.platform.process;

export import :execution;
import telar.wire.vocabulary;
import telar.wire.execution;
import telar.wire.nvim;
import telar.runtime.terminal.control;
import telar.runtime.state.memory.slot_store;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/execution_service.cppm
export {
  namespace telar::runtime::resources::workspaces {

    // The pipes of an execution: its output, its errors and its input.
    struct ExecutionOutput {};

    struct ExecutionError {};

    struct ExecutionInput {};

  }
}

export {
  namespace telar::runtime {

    template <EventLoop Poller>
    class [[tbc::generic]] ExecutionService {
    public:
      explicit ExecutionService(tbc::mut_a<ConcurrentMemory> memory, tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits);

      ~ExecutionService();

      ExecutionService(const ExecutionService&) = delete;
      ExecutionService& operator=(const ExecutionService&) = delete;
      ExecutionService(ExecutionService&&) = delete;
      ExecutionService& operator=(ExecutionService&&) = delete;

      void request(RuntimeModel& model, ClientSession& client, const ExecutionRequest& request);

      // An output, error or input pipe of execution `identity` is ready.
      template <typename Source>
      void event(std::uint64_t identity, const Event& event);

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
      tbc::mut_a<ConcurrentMemory> memory_;
      tbc::mut_a<Poller> poller_;
      tbc::mut_a<resources::Limits> limits_;
      tbc::val_a<SlotStore<Execution<ConcurrentMemory>, capacity, ConcurrentMemory>> executions_;
      std::uint64_t administration_ = 0;
    };

    template <EventLoop Poller>
    inline ExecutionService<Poller>::ExecutionService(tbc::mut_a<ConcurrentMemory> memory, tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits)
        : memory_(memory),
          poller_(poller),
          limits_(limits),
          executions_(memory) {}

    template <EventLoop Poller>
    ExecutionService<Poller>::~ExecutionService() {
      for (auto* execution : executions_.items()) {
        if (execution != nullptr) {
          unwatch(poller_, *execution);
        }
      }
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::request(RuntimeModel& model, ClientSession& client, const ExecutionRequest& request) {
      TELAR_TRACE("execution.request");
      if (request.action == ExecutionAction::list) {
        list(client, request);
        return;
      }

      auto* execution = find(request.execution_id);
      const bool started = execution == nullptr;

      if (execution == nullptr) {
        if (request.action != ExecutionAction::start) {
          throw RequestError{FailureCode::invalid_request, "ExecutionNotFound"};
        }

        execution = &start(model, client.id, request);
      }

      if (request.action == ExecutionAction::start && !execution->matches(request)) {
        throw RequestError{FailureCode::invalid_request, "ExecutionIdentityConflict"};
      }

      switch (request.action) {
      case ExecutionAction::input:
        receiveInput(*execution, client.id, request);
        break;
      case ExecutionAction::eof:
        execution->eof = true;
        break;
      case ExecutionAction::cancel:
        if (execution->process) {
          execution->process->signal(SIGKILL);
        }

        break;
      case ExecutionAction::forget:
        if (execution->state != ExecutionState::exited && execution->state != ExecutionState::failed) {
          throw RequestError{FailureCode::invalid_request, "ExecutionStillRunning"};
        }

        break;
      case ExecutionAction::start:
      case ExecutionAction::status:
      case ExecutionAction::list:
        break;
      }

      flushInput(poller_, *execution);
      send(client, *execution, request, started);
      if (request.action == ExecutionAction::forget) {
        unwatch(poller_, *execution);
        executions_.erase(execution->token);
      }
    }

    template <EventLoop Poller>
    template <typename Source>
    inline void ExecutionService<Poller>::event(std::uint64_t identity, const Event& event) {
      auto* execution = executions_.find(identity);
      if (execution == nullptr || !execution->process) {
        return;
      }

      auto& process = execution->process.getMut();

      if constexpr (std::same_as<Source, resources::workspaces::ExecutionInput>) {
        if (event.descriptor == process.input()) {
          flushInput(poller_, *execution);
        }

        return;
      }

      constexpr bool standard_output = std::same_as<Source, resources::workspaces::ExecutionOutput>;
      const int descriptor = standard_output ? process.output() : process.error();
      if (event.descriptor != descriptor) {
        return;
      }

      constexpr std::size_t read_chunk_bytes = std::size_t{16} * 1024;
      ds::Array<Byte, read_chunk_bytes> bytes; // NOLINT(cppcoreguidelines-pro-type-member-init): the read fills what it returns; zeroing 16 KiB on every output event is work no read needs
      [[tbc::unsafe("read writes at most bytes.size() bytes into bytes")]] const auto count = ::read(descriptor, bytes.dataMut(), bytes.size());
      if (count > 0) {
        (standard_output ? execution->output : execution->error).append(std::span{bytes}.first(static_cast<std::size_t>(count)));
        return;
      }

      if (count < 0 && socketWouldBlock(sys::lastError())) {
        return;
      }

      poller_.remove(descriptor);
      if (standard_output) {
        process.closeOutput();
      } else {
        process.closeError();
      }
    }

    template <EventLoop Poller>
    inline bool ExecutionService<Poller>::refresh(RuntimeModel& model) noexcept {
      bool running = false;

      for (auto* execution : executions_.items()) {
        if (execution == nullptr || execution->state != ExecutionState::running) {
          continue;
        }

        auto& process = execution->process.getMut();
        if (process.output() >= 0 || process.error() >= 0) {
          running = true;
          continue;
        }

        const auto status = process.reap();
        if (!status) {
          running = true;
          continue;
        }

        execution->exit_code = shellExitCode(*status);
        execution->state = ExecutionState::exited;
        execution->eof = true;
        execution->input_owner.reset();
        closeInput(poller_, *execution);
      }

      releaseAdministration(model);
      return running;
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::disconnect(std::uint64_t client_id) {
      for (auto* execution : executions_.items()) {
        if (execution != nullptr && execution->input_owner == client_id) {
          execution->input_owner.reset();
          execution->eof = true;
          flushInput(poller_, *execution);
        }
      }
    }

    template <EventLoop Poller>
    inline Execution<ConcurrentMemory>* ExecutionService<Poller>::find(std::uint64_t identity) const noexcept {
      for (auto* execution : executions_.items()) {
        if (execution != nullptr && execution->id == identity) {
          return execution;
        }
      }

      return nullptr;
    }

    template <EventLoop Poller>
    inline Execution<ConcurrentMemory>& ExecutionService<Poller>::start(RuntimeModel& model, std::uint64_t client_id, const ExecutionRequest& request) {
      if (executions_.size() == capacity) {
        limits_.report(LimitReach{.name = "executions.capacity", .noun = "retained executions", .value = capacity, .requested = capacity + 1});
        throw RequestError{FailureCode::resource_limit, "ExecutionLimitReached"};
      }

      const auto token = executions_.nextId();
      const auto workspace_id = request.workspace_id == 0 ? administration(model) : request.workspace_id;
      const auto* workspace = model.workspaces.find(workspace_id);
      if (workspace == nullptr) {
        throw RequestError{FailureCode::invalid_request, "WorkspaceNotFound"};
      }

      const std::string_view cwd = request.cwd.empty() ? std::string_view{workspace->path} : request.cwd;
      auto execution = ds::makeBox<Execution<ConcurrentMemory>>(memory_, memory_, token, request, workspace_id, cwd);

      execution.getMut().input_owner = request.stdin_open ? ds::Option{client_id} : ds::none;
      try {
        if (execution->process) {
          poller_.watch(execution->process->output(), Poller::template token<resources::workspaces::ExecutionOutput>(token));
          poller_.watch(execution->process->error(), Poller::template token<resources::workspaces::ExecutionError>(token));
        }
      } catch (...) {
        unwatch(poller_, execution.getMut());
        throw;
      }

      executions_.insert(token, std::move(execution));
      auto* stored = executions_.find(token);
      if (stored == nullptr) {
        throw RequestError{FailureCode::internal, "ExecutionMissing"};
      }

      return *stored;
    }

    template <EventLoop Poller>
    inline std::uint64_t ExecutionService<Poller>::administration(RuntimeModel& model) {
      if (model.workspaces.find(administration_) != nullptr) {
        return administration_;
      }

      // HOME as it is now, copied as Rust's env::var does: any later call may replace the environment.
      const auto value = process_environment.lookup("HOME");
      if (!value.starts_with('/')) {
        throw RequestError{FailureCode::invalid_request, "DestinationHomeUnavailable"};
      }

      const ds::String<ConcurrentMemory> home{memory_, value};

      const auto identity = model.workspaces.nextId();
      auto workspace = ds::makeBox<Workspace>(memory_, memory_, WorkspaceSpec{.id = identity, .path = home.view(), .name = "Administration"});

      model.workspaces.insert(identity, std::move(workspace));
      administration_ = identity;
      ++model.workspace_revision;
      return identity;
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::releaseAdministration(RuntimeModel& model) noexcept {
      if (administration_ == 0) {
        return;
      }

      for (const auto* execution : executions_.items()) {
        if (execution != nullptr && execution->workspace == administration_ && execution->state == ExecutionState::running) {
          return;
        }
      }

      const auto* workspace = model.workspaces.find(administration_);
      if (workspace != nullptr && workspace->tabs.empty()) {
        model.workspaces.erase(administration_);
        ++model.workspace_revision;
      }

      administration_ = 0;
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::receiveInput(Execution<ConcurrentMemory>& execution, std::uint64_t client_id, const ExecutionRequest& request) {
      if (execution.input_owner != client_id) {
        throw RequestError{FailureCode::invalid_request, "ExecutionInputOwned"};
      }

      if (request.input_offset > execution.input_written) {
        throw RequestError{FailureCode::invalid_request, "ExecutionInputGap"};
      }

      if (request.input_offset < execution.input_written) {
        if (request.bytes.size() > execution.input_written - request.input_offset) {
          throw RequestError{FailureCode::invalid_request, "ExecutionInputOverlap"};
        }

        return;
      }

      if (execution.eof) {
        throw RequestError{FailureCode::invalid_request, "ExecutionInputClosed"};
      }

      if (request.bytes.size() > Execution<ConcurrentMemory>::input_capacity - execution.input.size()) {
        throw RequestError{FailureCode::invalid_request, "ExecutionBusy"};
      }

      execution.input.append(request.bytes);
      execution.input_written += request.bytes.size();
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::flushInput(Poller& poller, Execution<ConcurrentMemory>& execution) {
      if (!execution.process || execution.process->input() < 0) {
        return;
      }

      if (!execution.input.empty()) {
        const auto bytes = execution.input.readable();
        [[tbc::unsafe("bytes is the queue's readable span, and write reads at most bytes.size() bytes of it")]] const auto count = ::write(execution.process->input(), bytes.data(), bytes.size());
        if (count > 0) {
          execution.input.consume(static_cast<std::size_t>(count));
        } else if (count < 0 && !socketWouldBlock(sys::lastError())) {
          execution.eof = true;
          execution.input.clear();
        }
      }

      if (execution.eof && execution.input.empty()) {
        closeInput(poller, execution);
        return;
      }

      const bool needed = !execution.input.empty();
      if (needed != execution.write_interest) {
        poller.writeInterest(execution.process->input(), Poller::template token<resources::workspaces::ExecutionInput>(execution.token), needed);
        execution.write_interest = needed;
      }
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::closeInput(Poller& poller, Execution<ConcurrentMemory>& execution) noexcept {
      if (execution.process && execution.process->input() >= 0) {
        poller.remove(execution.process->input());
        execution.process.getMut().closeInput();
        execution.write_interest = false;
      }
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::unwatch(Poller& poller, Execution<ConcurrentMemory>& execution) noexcept {
      if (!execution.process) {
        return;
      }

      for (const int descriptor : {execution.process->input(), execution.process->output(), execution.process->error()}) {
        if (descriptor >= 0) {
          poller.remove(descriptor);
        }
      }
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::send(ClientSession& client, const Execution<ConcurrentMemory>& execution, const ExecutionRequest& request, bool started) {
      const auto state = started && execution.state == ExecutionState::running ? ExecutionState::starting : execution.state;
      ds::Array<Byte, ExecutionReply::maximum_output_bytes> output; // NOLINT(cppcoreguidelines-pro-type-member-init): the stream's read writes the bytes it returns, so zeroing 4 KiB per reply is work no read needs
      ds::Array<Byte, ExecutionReply::maximum_output_bytes> error;  // NOLINT(cppcoreguidelines-pro-type-member-init): the stream's read writes the bytes it returns, so zeroing 4 KiB per reply is work no read needs
      const auto output_offset = std::max(request.stdout_offset, execution.output.retainedOffset());
      const auto error_offset = std::max(request.stderr_offset, execution.error.retainedOffset());
      // Output older than the retained megabyte is gone; report that limit.
      if (output_offset != request.stdout_offset || error_offset != request.stderr_offset) {
        limits_.report(LimitReach{.name = "executions.retained_bytes", .noun = "bytes per stream", .value = Execution<ConcurrentMemory>::retained_capacity, .requested = std::max(execution.output.total(), execution.error.total())});
      }

      client.connection.send(ExecutionReply{
          .request_id = request.request_id,
          .execution_id = execution.id,
          .workspace_id = execution.workspace,
          .stdout_offset = output_offset,
          .stderr_offset = error_offset,
          .stdout_total = execution.output.total(),
          .stderr_total = execution.error.total(),
          .input_offset = execution.input_written,
          .input_available = Execution<ConcurrentMemory>::input_capacity - execution.input.size(),
          .state = state,
          .exit_code = execution.exit_code,
          .stdin_open = !execution.eof,
          .failure = byteView(execution.failure_name),
          .stdout_bytes = execution.output.read(output_offset, output.viewMut()),
          .stderr_bytes = execution.error.read(error_offset, error.viewMut()),
      });
    }

    template <EventLoop Poller>
    inline void ExecutionService<Poller>::list(ClientSession& client, const ExecutionRequest& request) {
      const Execution<ConcurrentMemory>* selected = nullptr;

      for (const auto* execution : executions_.items()) {
        if (execution != nullptr && execution->id > request.execution_id && (selected == nullptr || execution->id < selected->id)) {
          selected = execution;
        }
      }

      ExecutionReply reply{.request_id = request.request_id, .state = ExecutionState::exited};

      if (selected != nullptr) {
        reply.execution_id = selected->id;
        reply.workspace_id = selected->workspace;
        reply.state = selected->state;
        reply.exit_code = selected->exit_code;
      }

      client.connection.send(reply);
    }

  }
}
