module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.history;

import std;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.config.runtime;
import telar.platform.primitives;
import telar.wire.history;
import telar.wire.vocabulary;

import telar.runtime.diagnostics.operation;
import telar.runtime.dispatch;
import telar.runtime.history.event;
import telar.runtime.host.signals;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.runtime.resources.history.database;

export namespace telar::runtime::resources {

  // The history: its database and the signal of what it committed, which three threads share.
  // The writer's worker calls execute for writes, record, commit and maintain; the reader's calls
  // execute for reads and warm; the database splits its members between the two
  // (history::Database). The runtime's thread calls separateLanes before either worker starts,
  // and then only accepts, which reads the filters, changesDescriptor and takeChanges, which
  // reach the pipe and the database's notices, and historyMetrics, which reads atomics.
  class History {
  public:
    explicit History(ConcurrentMemory& memory, const char* path, const HistoryFilters& filters = defaultHistoryFilters());

    // Runs a request's entry on the database; a database that is closed or fails answers that the
    // history is unavailable. Kept here: the entry is any of the history's, which the table lists.
    template <typename Entry, typename Message>
    [[tbc::generic]] inline void execute(const Message& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      TELAR_DIAGNOSTIC(diagnostics::OperationTimer timing{counters_.template operation<Message>()});
      if (database_) {
        try {
          Entry::run(*this, request, reply, context);
          return;
        } catch (const RequestError& error) {
          if (error.code() != FailureCode::internal) {
            throw;
          }
        } catch (...) { // NOLINT(bugprone-empty-catch): any other failure is answered below as the history being unavailable
        }
      }

      TELAR_DIAGNOSTIC(timing.fail());
      replyHistoryFailure(request, reply, database_.hasValue());
    }

    // A pane's event, which the writer keeps.
    void record(const HistoryEvent& event);

    // Runs `keep`, which writes an event to the database this history lends (dispatch::Access);
    // a database that is closed, or fails it, counts a failed write.
    template <typename Keep>
    [[tbc::generic]] inline void record(Keep&& keep) {
      sample();
      TELAR_DIAGNOSTIC(diagnostics::OperationTimer timing{&counters_.writes});
      if (database_) {
        try {
          keep(*this);
          return;
        } catch (...) { // NOLINT(bugprone-empty-catch): a record the database cannot write is counted below as a failed write
        }
      }

      TELAR_DIAGNOSTIC(timing.fail());
    }

    bool accepts(const HistoryEventView& event) const noexcept;

    // The writer's queue emptied: what it gathered commits now.
    void commit() noexcept;

    // Its writes on one thread, its reads on another: what a pool asks before either starts.
    void separateLanes() noexcept;

    // Signalled once changes are committed for the clients that watch.
    [[nodiscard]] int changesDescriptor() const noexcept;

    // The changes committed since, oldest first, in place of what `out` held.
    void takeChanges(ds::Vec<HistoryChanged, ConcurrentMemory>& out);

    void warm() noexcept;

    // The writer is idle: the database keeps itself, and the reader too without lanes.
    void maintain() noexcept;

    // Samples the size of the database's files, on the writer's thread.
    void sample() noexcept;

    // The database an entry borrows: dispatch::Access asks for each grant.
    template <typename Grant>
      requires std::same_as<Grant, dispatch::Writes<history::Database>>
    [[tbc::generic]] inline history::Database& lend() noexcept {
      return database_.getMut();
    }

#if TELAR_DIAGNOSTICS
    HistoryMetrics historyMetrics() const noexcept;
#endif

  private:
    void signalChanges() noexcept;

    // The caller's, which it keeps unchanged while the history lives, as the database does.
    const HistoryFilters& filters_;
    // None when the history cannot open: the filters stand in for it.
    ds::Option<history::Database> database_;
    CompletionSignal changed_;
    bool lanes_ = false;
#if TELAR_DIAGNOSTICS
    diagnostics::FileStorage<ConcurrentMemory> storage_;
#endif
    [[no_unique_address]] HistoryCounters counters_;
  };

}
