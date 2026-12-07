module;
#include "telar_base/diagnostics/config.hpp"

module telar.runtime.resources.history;

import std;
import telar.base.diagnostics;
import telar.platform.error;

namespace telar::runtime::resources {

  History::History(ConcurrentMemory& memory, const char* path, const HistoryFilters& filters)
      : filters_(filters)
#if TELAR_DIAGNOSTICS
        ,
        storage_(memory, path)
#endif
  {
    try {
      database_.emplace(memory, path, filters);
    } catch (const SystemError&) {
      throw;
    } catch (const RequestError& error) {
      if (error.code() != FailureCode::internal) {
        throw;
      }
    } catch (...) { // NOLINT(bugprone-empty-catch): a history that cannot open leaves no database; its filters stand in for it
    }

    sample();
  }

  void History::record(const HistoryEvent& event) {
    record([&](History& history) {
      return history.database_.getMut().record(event.view());
    });
  }

  bool History::accepts(const HistoryEventView& event) const noexcept {
    if (database_) {
      return database_->accepts(event);
    }

    return event.kind != HistoryEventKind::command_finished || filters_.recordsPane(event.command.command, event.command.directory);
  }

  void History::commit() noexcept {
    if (database_) {
      // A batch that cannot commit is lost as a crash would lose it; the next one starts afresh.
      static_cast<void>(database_.getMut().flush());
    }

    signalChanges();
  }

  void History::separateLanes() noexcept {
    lanes_ = true;
    if (database_) {
      database_.getMut().separateLanes();
    }
  }

  int History::changesDescriptor() const noexcept {
    return changed_.descriptor();
  }

  void History::signalChanges() noexcept {
    changed_.notify();
  }

  void History::takeChanges(ds::Vec<HistoryChanged, ConcurrentMemory>& out) {
    changed_.drain();
    if (database_) {
      database_.getMut().takeChanges(out);
      return;
    }

    out.clear();
  }

  void History::warm() noexcept {
    if (database_) {
      // An index that cannot load leaves the queries to SQL.
      static_cast<void>(database_.getMut().warm());
    }
  }

  void History::maintain() noexcept {
    sample();
    if (database_) {
      // Maintenance that fails is tried again on the next idle.
      static_cast<void>(database_.getMut().maintain(wallMilliseconds()));

      // Without lanes the one worker also keeps the index warm.
      if (!lanes_) {
        warm();
      }
    }

    signalChanges();
  }

  void History::sample() noexcept {
    TELAR_DIAGNOSTIC(storage_.sample(diagnostics::FileStorage<ConcurrentMemory>::Clock::now()));
  }

#if TELAR_DIAGNOSTICS
  HistoryMetrics History::historyMetrics() const noexcept {
    auto snapshot = counters_.snapshot(database_.hasValue());

    snapshot.sqlite_bytes = storage_.bytes();
    return snapshot;
  }
#endif

}
