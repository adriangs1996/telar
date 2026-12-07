module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.shell_events.event;

import std;

import telar.runtime.shell_events.command;

import telar.runtime.transport.connection;

import telar.runtime.diagnostics.operation;
import telar.native.sqlite;
import telar.wire.vocabulary;
import telar.wire.agents;
import telar.wire.history;
import telar.wire.runtime;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.base.ds;

// Interface: history/launch_failure.cppm
export {
  namespace telar::runtime {

    enum class LaunchPhase : std::uint8_t {
      pane_registration,
      wait_actor,
      output_actor,
    };

    struct LaunchFailure {
      std::uint64_t generation = 0;
      LaunchPhase phase = LaunchPhase::pane_registration;
      std::string_view cause;
    };

  }
}

// Interface: history/event.cppm
export {
  namespace telar::runtime {

    // A history session's id, as SQLite stores it.
    inline constexpr std::size_t history_session_bytes = 16;

    struct HistorySession {
      ds::Array<Byte, history_session_bytes> id{};
      std::uint64_t pane = 0;
      TabLocation location{};
      std::int64_t started_at_ms = 0;
      std::string_view workspace_path;
      std::string_view shell;
    };

    enum class HistoryEventKind : std::uint8_t {
      session_started,
      command_finished,
      session_finished,
      session_title,
      launch_failed,
      // A command began: the history keeps it running until it finishes or its session ends.
      command_started,
    };

    struct HistorySessionTitle {
      ds::Array<Byte, history_session_bytes> session{};
      FixedText<agent_report_title_bytes> title;
      AgentTitleSource source = AgentTitleSource::telar;
      AgentTitleState state = AgentTitleState::failed;
    };

    struct HistoryEventView {
      HistoryEventKind kind;
      HistorySession session;
      CapturedCommand command{};
      std::int64_t finished_at_ms = 0;
      HistorySessionTitle title{};
      LaunchFailure failure{};
    };

    class HistoryEvent {
    public:
      explicit HistoryEvent(ConcurrentMemory& memory, const HistoryEventView& event);

      [[nodiscard]] HistoryEventView view() const noexcept;

    private:
      HistoryEventView event_;
      ds::String<ConcurrentMemory> workspace_;
      ds::String<ConcurrentMemory> shell_;
      ds::String<ConcurrentMemory> command_;
      ds::String<ConcurrentMemory> directory_;
      ds::String<ConcurrentMemory> host_;
      ds::String<ConcurrentMemory> branch_;
      ds::Vec<Byte, ConcurrentMemory> output_;
      ds::String<ConcurrentMemory> cause_;
    };

    template <typename Sink>
    concept HistoryEventSink = requires(Sink& sink, const HistoryEventView& event) {
      { sink.recordHistory(event) } noexcept -> std::same_as<bool>;
    };

    struct DiscardedHistory {
      static bool recordHistory(const HistoryEventView& event) noexcept;
    };

    inline DiscardedHistory discarded_history; // NOLINT(cppcoreguidelines-avoid-non-const-global-variables): the services bind their history sink by mutable reference, and this sink that keeps nothing is their default

  }
}

// Interface: history/failure_reply.cppm
export {
  namespace telar::runtime {

    // Generic over the protocol's history messages and the reply's allocator, an open
    // set no implementation unit can instantiate ahead.
    template <typename Message, Allocator Memory>
    [[tbc::generic]] void replyHistoryFailure(const Message& request, EncodedReply<Memory>& reply, bool available) {
      if constexpr (std::same_as<Message, ReportAgentCommand>) {
        reply.send(RequestCompleted{.request_id = request.request_id});
      } else if constexpr (std::same_as<Message, ImportHistory>) {
        // The importer waits for each batch's answer, so a batch the store did not write fails
        // the import rather than counting as imported.
        reply.send(RequestFailed{.request_id = request.request_id, .code = FailureCode::internal, .message = available ? "history import failed" : "history database is unavailable"});
      } else if constexpr (std::same_as<Message, RewriteHistory>) {
        reply.send(RequestFailed{.request_id = request.request_id, .code = FailureCode::internal, .message = available ? "history rewrite failed" : "history database is unavailable"});
      } else if constexpr (std::same_as<Message, DeleteHistory> || std::same_as<Message, DeleteHistoryCommand> || std::same_as<Message, PruneHistory>) {
        reply.send(HistoryPruned{.request_id = request.request_id, .removed = 0});
      } else if constexpr (std::same_as<Message, QueryHistoryWorkspaces>) {
        // A runtime that keeps no history recorded no workspace; one whose history failed says so.
        if (available) {
          reply.send(RequestFailed{.request_id = request.request_id, .code = FailureCode::internal, .message = "history workspaces query failed"});
        } else {
          reply.send(HistoryWorkspaces{.request_id = request.request_id});
        }
      } else {
        std::string_view message = "history database is unavailable";

        if (available) {
          if constexpr (std::same_as<Message, QueryHistory>) {
            message = "history query failed";
          } else if constexpr (std::same_as<Message, ReadHistoryOutput>) {
            message = "history output read failed";
          } else {
            message = "history stats failed";
          }
        }

        reply.send(RequestFailed{.request_id = request.request_id, .code = FailureCode::internal, .message = message});
      }
    }

  }
}

// Interface: history/metrics.cppm
export {
  namespace telar::runtime {

    struct HistoryMetrics {
      bool available = false;
      diagnostics::OperationSnapshot writes{};
      diagnostics::OperationSnapshot queries{};
      diagnostics::RequestQueueSnapshot queue{};
      std::uint64_t query_submissions = 0;
      std::uint64_t query_refusals = 0;
      std::uint64_t sqlite_bytes = 0;
    };

    struct HistoryCounters {
#if TELAR_DIAGNOSTICS
      diagnostics::OperationCounters writes;
      diagnostics::OperationCounters queries;

      // Chosen at compile time from the message type, for every history request.
      template <typename Message>
      [[tbc::generic]] inline diagnostics::OperationCounters* operation() noexcept {
        if constexpr (std::same_as<Message, QueryHistory>) {
          return &queries;
        } else if constexpr (std::same_as<Message, ImportHistory> || std::same_as<Message, ReportAgentCommand>) {
          return &writes;
        } else {
          return nullptr;
        }
      }

      HistoryMetrics snapshot(bool available) const noexcept;
#endif
    };

  }
}

// Interface: history/sqlite_allocator.cppm
export {
  namespace telar::runtime {

    class SqliteAllocator {
    public:
      explicit SqliteAllocator(ConcurrentMemory& memory);
      ~SqliteAllocator();

      SqliteAllocator(const SqliteAllocator&) = delete;
      SqliteAllocator& operator=(const SqliteAllocator&) = delete;
      SqliteAllocator(SqliteAllocator&&) = delete;
      SqliteAllocator& operator=(SqliteAllocator&&) = delete;

    private:
      struct alignas(std::max_align_t) Header {
        int bytes;
      };

      static int initialize(void* context) noexcept;
      static void shutdown(void* context) noexcept;
      static void* allocate(int bytes) noexcept;
      static void deallocate(void* pointer) noexcept;
      static void* reallocate(void* pointer, int bytes) noexcept;
      static int allocationSize(void* pointer) noexcept;
      static int roundedSize(int bytes) noexcept;

      inline static std::atomic<ConcurrentMemory*> active_memory{nullptr};
      sqlite3_mem_methods previous_{};
    };

  }
}
