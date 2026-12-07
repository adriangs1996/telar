module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.server.workers;

import std;
import telar.runtime.dispatch;
import telar.runtime.dispatch.entry_table;
import telar.tbc;

import telar.runtime.history.event;
import telar.runtime.workers.request_worker;
import telar.runtime.resources.worktrees.git_probe;

import telar.runtime.resources.history;
import telar.runtime.workers.background_executor;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.wire.nvim;
import telar.wire.files;
import telar.wire.history;
import telar.runtime.terminal.control;
#if (TELAR_DIAGNOSTICS)
#endif

import telar.runtime.resources.files;
import telar.runtime.resources.files.touches;

import telar.base.memory.allocators;
import telar.config.runtime;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.base.ds;
import telar.runtime.resources.search.paths;
import telar.runtime.server.worker_lane;
import telar.runtime.resources.editor.remote_editor;
import telar.runtime.resources.editor.provision;
import telar.runtime.resources.search.text_search;
import telar.runtime.resources.completion.suggestions;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/background_service.cppm
export {
#if TELAR_DIAGNOSTICS
#endif

  namespace telar::runtime {

    // The history's workers' face: it decodes each request and runs its entry on the history
    // (resources::History), on the writer's thread or, through HistoryReadLane, the reader's.
    class BackgroundService {
    public:
      using InternalRequest = HistoryEvent;

      explicit BackgroundService(ConcurrentMemory& memory, const char* history_path, const HistoryFilters& filters = defaultHistoryFilters());

      void process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context = {});

      void processInternal(const InternalRequest& request);

      bool acceptsInternal(const HistoryEventView& event) const noexcept;

      // The writer's queue emptied: what it gathered commits now.
      void drained() noexcept;

      // Its writes on one thread, its reads on another: what a pool asks before either starts.
      void separateLanes() noexcept;

      // Signalled once changes are committed for the clients that watch.
      [[nodiscard]] int changesDescriptor() const noexcept;

      // A read the reader lane answers.
      void read(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
      void warm() noexcept;

      // The changes committed since, oldest first, in place of what `out` held.
      void takeChanges(ds::Vec<HistoryChanged, ConcurrentMemory>& out);

      void idle() noexcept;

#if TELAR_DIAGNOSTICS
      HistoryMetrics historyMetrics() const noexcept;
#endif

    private:
      static constexpr std::size_t decode_capacity = std::size_t{128} * 1024;
      resources::History history_;
      ds::Vec<Byte, ConcurrentMemory> read_decode_;
      ds::Vec<Byte, ConcurrentMemory> decode_;
    };

  }
}

// Interface: runtime/history_read_lane.cppm
export {
  namespace telar::runtime {

    // The history's reads, on a worker of their own: a query never waits behind a write, nor a
    // write behind a query.
    class HistoryReadLane {
    public:
      explicit HistoryReadLane(BackgroundService& service) noexcept;

      void process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context = {});

      void idle() noexcept;

    private:
      BackgroundService& service_;
    };

  }
}

// Interface: runtime/background_pool.cppm
export {
  namespace telar::runtime {

    // The workers a background pool runs, one descriptor each: the history's writes, its reads and
    // its changes, paths, editors, suggestions, files and worktrees.
    inline constexpr std::size_t background_worker_count = 8;

    // A history request that only reads, which the history's reader answers while its writer
    // writes.
    template <typename Message>
    concept HistoryRead = std::same_as<Message, QueryHistory> || std::same_as<Message, ReadHistoryOutput> || std::same_as<Message, HistoryStatsQuery> || std::same_as<Message, QueryHistoryCommandStats> || std::same_as<Message, QueryHistoryWorkspaces>;

    // A request on the files of the machine, which the files worker answers.
    template <typename Message>
    concept FileRequest = std::same_as<Message, ListDirectory> || std::same_as<Message, MeasureDirectory> || std::same_as<Message, QueryChanges> || std::same_as<Message, QueryWorktrees> || std::same_as<Message, InspectFile> || std::same_as<Message, ChangeFiles> ||
                          std::same_as<Message, UndoFileChanges> || std::same_as<Message, CommitChanges> || std::same_as<Message, LocateHome> ||
                          std::same_as<Message, ReadFile> || std::same_as<Message, WriteFile> || std::same_as<Message, EndFileWrite> || std::same_as<Message, QueryTouches>;

    // The workers behind history, paths, editors, suggestions, files and worktrees, which the runtime's
    // services and their own workers share: each queue it holds is synchronized, and what it hands a
    // consumer lives for the callback. The files service is the pool's own: nothing else asks it.
    //
    // Send and Sync, as Rust's `unsafe impl` would say, when its services are: the runtime's thread
    // owns it and calls every method, and the observation worker records history through it.
    // - recordHistory is all another thread calls. It notes the touch in the files service's
    //   touches, which lock their own mutex, submits the event to history_, which asks the
    //   service's const acceptsInternal and then queues under the worker's mutex, and counts a
    //   failure in history_submission_failures_, which is atomic.
    // - the workers lock their own queues and join their threads before the pool's members go.
    //   Each worker's service is that worker's thread's, but for what the service's own comment
    //   says its owner calls beside it: file_service_ is the files worker's but for its touches,
    //   and history_reader_ the reader's.
    // - the service references are written by the constructor alone; history_changes_ and the
    //   diagnostic counts are the runtime thread's alone.
    template <typename History, typename Paths, typename Editor, typename Suggestions, typename Worktrees = resources::worktrees::GitProbe>
    class [[tbc::shared]] [[tbc::send]] [[tbc::sync]] BackgroundPool {
    public:
      explicit BackgroundPool(ConcurrentMemory& memory, History& history, Paths& paths, Editor& editor, Suggestions& suggestions);

      ds::Array<int, background_worker_count> descriptors() const noexcept;

      bool suggestionsAvailable() const noexcept;

      bool editorBusy() noexcept;

      // Kept here: the message is any of the protocol's, an open set no unit can instantiate ahead.
      template <typename Message>
      [[tbc::generic]] inline void submit(std::uint64_t client, const Message& message, const RequestContext& context = {}) {
        if constexpr (std::same_as<Message, OpenEditor> || std::same_as<Message, FindText> || std::same_as<Message, NvimConfiguration> || std::same_as<Message, CreateNvimPane>) {
          // A search of text is a child process to wait for, as asking an editor is. A
          // configuration and the Neovim of a new pane share the worker: one prepared after a
          // configuration was taken starts on it.
          editor_.submit(client, message, context);
        } else if constexpr (std::same_as<Message, SuggestCommand>) {
          suggestions_.submit(client, message, context);
        } else if constexpr (FileRequest<Message>) {
          files_.submit(client, message, context);
        } else if constexpr (std::same_as<Message, QueryHistory>) {
          try {
            history_reads_.submit(client, message, context);
            TELAR_DIAGNOSTIC(++history_queries_);
          } catch (...) {
            TELAR_DIAGNOSTIC(++history_query_failures_);
            throw;
          }
        } else if constexpr (HistoryRead<Message>) {
          history_reads_.submit(client, message, context);
        } else {
          history_.submit(client, message, context);
        }
      }

      // Kept here: the consumer is the caller's callable, an open set no unit can instantiate ahead.
      template <typename Consumer>
      [[tbc::generic]] inline void collect(const Consumer& consumer) {
        history_.collect(consumer);
        history_reads_.collect(consumer);
        path_service_.collect(consumer);
        editor_.collect(consumer);
        suggestions_.collect(consumer);
        files_.collect(consumer);
      }

      // The index of paths, which the loop asks first and which answers on its own threads.
      [[nodiscard]] Paths& paths() noexcept;

      // Kept here: the consumer is the caller's callable, an open set no unit can instantiate ahead.
      template <typename Consumer>
      [[tbc::generic]] inline void collectHistoryChanges(const Consumer& consume) {
        history_service_ref_.takeChanges(history_changes_);
        for (const auto& change : history_changes_.view()) {
          consume(change);
        }
      }

      bool recordHistory(const HistoryEventView& event) noexcept;
      // Something a pane did that may have touched files, for the explorer's files to keep.
      void noteTouch(const resources::files::TouchNote& note) noexcept;

      std::uint64_t takeHistoryFailures() noexcept;

      // Whether the history's workers answer request `tag`.
      [[nodiscard]] [[tbc::hot_path]] static inline bool answersHistory(ClientTag tag) noexcept {
        return dispatch::Entries::thread(tag) == dispatch::Thread::history;
      }

      bool observeWorktree(const resources::worktrees::WorktreeProbeRequest& request);

      // Kept here: the consumer is the caller's callable, an open set no unit can instantiate ahead.
      template <typename Consumer>
      [[tbc::generic]] inline void collectWorktrees(Consumer&& consume) {
        worktrees_.collect(std::forward<Consumer>(consume));
      }

      void cancel(std::uint64_t client) noexcept;

#if TELAR_DIAGNOSTICS
      HistoryMetrics historyMetrics() const noexcept
        requires requires(const History& service) { service.historyMetrics(); };
#endif

    private:
      Paths& path_service_;
      Suggestions& suggestion_service_;
#if TELAR_DIAGNOSTICS
      History& history_service_;
      std::uint64_t history_queries_ = 0;
      std::uint64_t history_query_failures_ = 0;
#endif
      History& history_service_ref_;
      ds::Vec<HistoryChanged, ConcurrentMemory> history_changes_;
      RequestWorker<ConcurrentMemory, History> history_;
      HistoryReadLane history_reader_;
      RequestWorker<ConcurrentMemory, HistoryReadLane> history_reads_;
      WorkerLane<Editor> editor_lane_;
      RequestWorker<ConcurrentMemory, WorkerLane<Editor>> editor_;
      WorkerLane<Suggestions> suggestion_lane_;
      RequestWorker<ConcurrentMemory, WorkerLane<Suggestions>> suggestions_;
      resources::Files file_service_;
      WorkerLane<resources::Files> file_lane_;
      RequestWorker<ConcurrentMemory, WorkerLane<resources::Files>> files_;
      ObservationWorker<Worktrees> worktrees_;
      std::atomic<std::uint64_t> history_submission_failures_{0};
    };

    template <typename History, typename Paths, typename Editor, typename Suggestions>
    BackgroundPool(ConcurrentMemory& memory, History& history, Paths& paths, Editor& editor, Suggestions& suggestions) -> BackgroundPool<History, Paths, Editor, Suggestions>;

  }
}

// Interface: runtime/editor_service.cppm
export {
  namespace telar::runtime {

    class EditorService {
    public:
      // `data_home` is where Neovim is provisioned; `configuration`, the editor's configuration,
      // $XDG_CONFIG_HOME/telar/editor, the directory its Neovim reads, which a client's
      // NvimConfiguration replaces, empty to refuse one (Provision).
      explicit EditorService(ConcurrentMemory& memory, std::string_view data_home = {}, std::string_view configuration = {});

      // The editors it reuses, which an entry declared it writes.
      template <typename Grant>
        requires std::same_as<Grant, dispatch::Writes<resources::editor::RemoteEditor>>
      [[tbc::generic]] inline resources::editor::RemoteEditor& lend() noexcept {
        return editor_;
      }

      // The Neovim editor panes start, and their configuration: on this worker, one started
      // after a configuration was taken reads it.
      template <typename Grant>
        requires std::same_as<Grant, dispatch::Writes<resources::editor::Provision>>
      [[tbc::generic]] inline resources::editor::Provision& lend() noexcept {
        return provision_;
      }

      // A search of text is a child process to wait for, as asking an editor is: it shares the
      // editor's worker.
      template <typename Grant>
        requires std::same_as<Grant, dispatch::Writes<resources::search::TextSearch>>
      [[tbc::generic]] inline resources::search::TextSearch& lend() noexcept {
        return search_;
      }

    private:
      resources::editor::RemoteEditor editor_;
      resources::editor::Provision provision_;
      resources::search::TextSearch search_;
    };

  }
}

// The runtime's pool, which names the services above.
export {
  namespace telar::runtime {

    extern template class BackgroundPool<BackgroundService, resources::search::Paths<ConcurrentMemory>, EditorService, resources::completion::Suggestions>;

  }
}
