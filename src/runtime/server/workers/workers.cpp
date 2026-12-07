module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.server.workers;

import telar.runtime.dispatch;
import telar.runtime.dispatch.entry_table;
import telar.base.ds;
import telar.platform.primitives;
import telar.runtime.resources.search.paths;
import telar.runtime.resources.completion.suggestions;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime {

  namespace {
    // An editor's request and a search of text decode a few paths and short fields.
    constexpr std::size_t editor_decode_bytes = 1024;
    // A suggestion request decodes a prompt and a few short fields.
    constexpr std::size_t suggestion_decode_bytes = 1024;
    // The operations of the largest ChangeFiles, decoded.
    constexpr std::size_t file_decode_bytes = std::size_t{16} * 1024;
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::BackgroundPool(ConcurrentMemory& memory, History& history, Paths& paths, Editor& editor, Suggestions& suggestions)
      : path_service_(paths),
        suggestion_service_(suggestions),
#if TELAR_DIAGNOSTICS
        history_service_(history),
#endif
        history_service_ref_((history.separateLanes(), history)),
        history_changes_(memory),
        history_(memory, history),
        history_reader_(history),
        history_reads_(memory, history_reader_),
        editor_lane_(memory, editor, editor_decode_bytes),
        editor_(memory, editor_lane_),
        suggestion_lane_(memory, suggestions, suggestion_decode_bytes),
        suggestions_(memory, suggestion_lane_),
        file_service_(memory),
        file_lane_(memory, file_service_, file_decode_bytes),
        files_(memory, file_lane_),
        worktrees_(std::in_place, memory) {
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  ds::Array<int, background_worker_count> BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::descriptors() const noexcept {
    return {history_.descriptor(), history_reads_.descriptor(), history_service_ref_.changesDescriptor(), path_service_.descriptor(), editor_.descriptor(), suggestions_.descriptor(), files_.descriptor(), worktrees_.descriptor()};
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  Paths& BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::paths() noexcept {
    return path_service_;
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  bool BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::suggestionsAvailable() const noexcept {
    return suggestion_service_.available();
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  bool BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::editorBusy() noexcept {
    return editor_.pending();
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  bool BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::recordHistory(const HistoryEventView& event) noexcept {
    // A command a pane finished names the files it touched.
    if (event.kind == HistoryEventKind::command_finished) {
      constexpr std::int64_t second_ms = 1000;

      noteTouch({
          .pane = event.session.pane,
          .actor = event.command.author == HistoryAuthor::agent ? TouchActor::agent : TouchActor::user,
          .text = event.command.command,
          .directory = event.command.directory,
          .seconds = static_cast<std::uint64_t>(std::max<std::int64_t>(0, event.finished_at_ms) / second_ms),
      });
    }

    try {
      history_.submitInternal(event);
      return true;
    } catch (...) {
      history_submission_failures_.fetch_add(1, std::memory_order_relaxed);
      return false;
    }
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  void BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::noteTouch(const resources::files::TouchNote& note) noexcept {
    file_service_.touches().note(note);
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  std::uint64_t BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::takeHistoryFailures() noexcept {
    return history_submission_failures_.exchange(0, std::memory_order_relaxed) + history_.takeInternalFailures();
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  bool BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::observeWorktree(const resources::worktrees::WorktreeProbeRequest& request) {
    return worktrees_.submit(request);
  }

  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  void BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::cancel(std::uint64_t client) noexcept {
    history_.cancel(client);
    history_reads_.cancel(client);
    path_service_.cancel(client);
    editor_.cancel(client);
    suggestions_.cancel(client);
    files_.cancel(client);
  }

#if TELAR_DIAGNOSTICS
  template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees>
  HistoryMetrics BackgroundPool<History, Paths, Editor, Suggestions, Worktrees>::historyMetrics() const noexcept
    requires requires(const History& service) { service.historyMetrics(); }
  {
    auto snapshot = history_service_.historyMetrics();

    snapshot.queue = history_.queueMetrics();
    snapshot.query_submissions = history_queries_;
    snapshot.query_refusals = history_query_failures_;
    return snapshot;
  }
#endif

  BackgroundService::BackgroundService(ConcurrentMemory& memory, const char* history_path, const HistoryFilters& filters)
      : history_(memory, history_path, filters),
        read_decode_(memory),
        decode_(memory) {
    decode_.resize(decode_capacity);
    read_decode_.resize(decode_capacity);
  }

  void BackgroundService::process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    TELAR_TRACE("background_service.process");
    history_.sample();
    const auto tag = static_cast<ClientTag>(payload.front());
    const auto run = [&]<typename Entry, typename Message> {
      DecodeStorage storage{decode_.viewMut()}; // NOLINT(misc-const-correctness): the workers' branch decodes into it

      if constexpr (Entry::thread == dispatch::Thread::history) {
        history_.execute<Entry>(Codec::decode<Message>(payload, storage), reply, context);
      } else {
        throw RequestError{FailureCode::invalid_request, "Unknown background request"};
      }
    };

    // A request the loop took first comes to the entry it passed it to.
    const bool known = dispatch::Entries::passed(tag, run) || dispatch::Entries::request(tag, run);
    if (!known) {
      throw RequestError{FailureCode::invalid_request, "Unknown background request"};
    }
  }

  void BackgroundService::processInternal(const InternalRequest& request) {
    const auto event = request.view();
    if (event.kind != HistoryEventKind::command_finished) {
      history_.record(request);
      return;
    }

    // A command's end is announced, here on the history's thread, to the entries that keep it.
    const state::memory::events::CommandFinished finished{.event = event};

    history_.record([&](resources::History& history) {
      dispatch::DiskResult<> done;

      dispatch::Entries::announce<state::memory::events::CommandFinished>([&]<typename Entry> {
        if (const auto kept = Entry::run(history, finished); !kept) {
          done = kept;
        }
      });

      return done;
    });
  }

  bool BackgroundService::acceptsInternal(const HistoryEventView& event) const noexcept {
    return history_.accepts(event);
  }

  void BackgroundService::drained() noexcept {
    history_.commit();
  }

  void BackgroundService::separateLanes() noexcept {
    history_.separateLanes();
  }

  int BackgroundService::changesDescriptor() const noexcept {
    return history_.changesDescriptor();
  }

  void BackgroundService::takeChanges(ds::Vec<HistoryChanged, ConcurrentMemory>& out) {
    history_.takeChanges(out);
  }

  void BackgroundService::read(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    TELAR_TRACE("background_service.read");
    const bool known = dispatch::Entries::request(static_cast<ClientTag>(payload.front()), [&]<typename Entry, typename Message> {
      if constexpr (Entry::thread == dispatch::Thread::history && HistoryRead<Message>) {
        DecodeStorage storage{read_decode_.viewMut()};

        history_.execute<Entry>(Codec::decode<Message>(payload, storage), reply, context);
      } else {
        throw RequestError{FailureCode::invalid_request, "Not a history read"};
      }
    });
    if (!known) {
      throw RequestError{FailureCode::invalid_request, "Unknown background request"};
    }
  }

  void BackgroundService::warm() noexcept {
    history_.warm();
  }

  void BackgroundService::idle() noexcept {
    history_.maintain();
  }

  HistoryReadLane::HistoryReadLane(BackgroundService& service) noexcept
      : service_(service) {}

  void HistoryReadLane::process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    service_.read(payload, reply, context);
  }

  void HistoryReadLane::idle() noexcept {
    service_.warm();
  }

#if TELAR_DIAGNOSTICS
  HistoryMetrics BackgroundService::historyMetrics() const noexcept {
    return history_.historyMetrics();
  }
#endif

  template class BackgroundPool<BackgroundService, resources::search::Paths<ConcurrentMemory>, EditorService, resources::completion::Suggestions>;

  EditorService::EditorService(ConcurrentMemory& memory, std::string_view data_home, std::string_view configuration)
      : editor_(memory),
        provision_(memory, data_home, configuration),
        search_(memory) {}

}
