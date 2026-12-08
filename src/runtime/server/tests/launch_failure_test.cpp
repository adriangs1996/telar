#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include "telar_base/diagnostics/config.hpp"
#include <cassert>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <pthread.h>
#include <sqlite3.h>
#include <sys/types.h>
#include <unistd.h>
#if (TELAR_DIAGNOSTICS)
#include <sys/stat.h>
#endif
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <fcntl.h>
#include <limits.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <sys/wait.h>
#if (defined(__APPLE__))
#include <sys/event.h>
#endif
#if (defined(__linux__))
#include <climits>
#endif
#if (defined(__linux__))
#include <sched.h>
#endif
#if (defined(__linux__))
#include <sys/epoll.h>
#endif
#if (defined(__linux__))
#include <sys/syscall.h>
#endif
#include <dirent.h>
#include <ghostty/vt.h>
#include <new>
#include <sys/stat.h>

import std;
import telar.runtime.dispatch.entry_table;
import telar.runtime.dispatch;
import telar.base.memory.allocators;

import telar.runtime.terminal.control;
import telar.testing;
import telar.runtime.workers.request_worker;
import telar.runtime.server.workers;
import telar.runtime.resources.panes;
import telar.platform.error;
import telar.platform.fs;
import telar.platform.process;
import telar.wire.vocabulary;
import telar.runtime.shell_events.event;
import telar.runtime.resources.history.database;
import telar.runtime.sqlite;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.host.event_loop;
import telar.base.ds;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;
  using namespace telar::runtime::resources::history;

  namespace {

    template <typename Worker>
    struct QueuedHistory {
      Worker& worker;
      unsigned submissions = 0;
      bool accepting = true;

      bool recordHistory(const HistoryEventView& event) noexcept {
        ++submissions;
        if (!accepting) {
          return false;
        }

        try {
          worker.submitInternal(event);
          return true;
        } catch (...) {
          return false;
        }
      }
    };

    struct FailingPoller : NativeEventLoop<ConcurrentMemory> {
      explicit FailingPoller(ConcurrentMemory& memory, RuntimeModel& model)
          : NativeEventLoop<ConcurrentMemory>(memory),
            model(model) {}

      void watch(int descriptor, std::uint64_t token) {
        NativeEventLoop<ConcurrentMemory>::watch(descriptor, token);
        for (const auto* stored : model.panes.items()) {
          const auto pane = asTerminal(stored);
          if (pane && pane->body.process->descriptor() == descriptor) {
            process = pane->body.process->processId();
            break;
          }
        }

        this->descriptor = descriptor;
        if (fail) {
          throw SystemError{"Injected event registration failure", ENOMEM};
        }
      }

      void remove(int descriptor) noexcept {
        ++removals;
        NativeEventLoop<ConcurrentMemory>::remove(descriptor);
      }

      RuntimeModel& model;
      pid_t process = -1;
      int descriptor = -1;
      unsigned removals = 0;
      bool fail = true;
    };

    void checkLaunchRollback(ConcurrentMemory& memory, BackgroundService& service) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Limits limits;
      FailingPoller failing{memory, model};
      dispatch::Polled<FailingPoller, dispatch::Entries> poller{failing};
      RequestWorker worker{memory, service};
      QueuedHistory history{worker};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/launch-failure.sock"}, history};
      constexpr TabLocation location{.workspace = {.id = 7}, .tab_id = 11};
      constexpr TerminalSize size{80, 24, 0, 0};
      constexpr ds::Array<std::string_view, 1> arguments{"/bin/cat"};
      const Launch launch{.cwd = "/", .arguments = arguments};
      auto workspace = ds::makeBox<Workspace>(memory, memory, WorkspaceSpec{.id = location.workspace.id, .path = "/workspace with spaces", .name = "Failure fixture"});

      model.workspaces.insert(location.workspace.id, std::move(workspace));

      for (const bool accepting : {true, false}) {
        history.accepting = accepting;
        bool failed = false;

        try {
          panes.launch(model, {.location = location, .size = size}, launch);
        } catch (const SystemError& error) {
          failed = error.code() == ENOMEM;
        }

        check(failed && model.panes.size() == 0);
        check(failing.process > 0 && ::waitpid(failing.process, nullptr, WNOHANG) == -1 && errno == ECHILD);
        check(::fcntl(failing.descriptor, F_GETFD) == -1 && errno == EBADF);
        check(history.submissions == failing.removals);
      }

      check(history.submissions == 2 && model.panes.next_generation == 3);
      history.accepting = true;
      failing.fail = false;
      const auto pane = panes.launch(model, {.location = location, .size = size}, launch);

      check(model.panes.size() == 1 && pane.core.generation == 3 && history.submissions == 2);
      const auto retained_process = pane.body.process->processId();
      Command command{memory, launch};
      bool registration_failed = false;

      try {
        panes.launch(model, {.location = location, .size = size}, command, pane.core.id);
      } catch (const std::bad_alloc&) {
        registration_failed = true;
      }

      check(registration_failed && history.submissions == 3 && model.panes.size() == 1);
      check(telar::runtime::requireTerminal(model.panes, pane.core.id).body.process->processId() == retained_process && ::kill(retained_process, 0) == 0);
      panes.remove(model, clients, pane.core.id);

      constexpr ds::Array<std::string_view, 1> missing{"/nonexistent/telar-launch-test"};
      bool missing_rejected = false;

      try {
        panes.launch(model, {.location = location, .size = size}, Launch{.cwd = "/", .arguments = missing});
      } catch (const std::exception&) {
        missing_rejected = true;
      }

      check(missing_rejected && history.submissions == 3 && model.panes.size() == 0);
    }

    template <ConcurrentAllocator Memory>
    void checkLaunchPersistence(Memory& memory) {
      TemporaryDirectory directory{"/tmp/telar-launch-history-XXXXXX"};
      const auto path = std::string{directory.path()} + "/history.sqlite";

      {
        BackgroundService service{memory, path.c_str()};

        checkLaunchRollback(memory, service);
      }

      SqliteConnection database{path.c_str(), DatabaseAccess::read_only};
      Statement row{database, "SELECT pane_id, pane_generation, location_kind, location_id, tab_id, workspace_path, shell, started_at_ms, failed_at_ms, phase, cause FROM launch_attempt ORDER BY id"};

      check(row.next());
      check(row.integer(0) == 1 && row.integer(1) == 1 && row.integer(2) == 0 && row.integer(3) == 7 && row.integer(4) == 11);
      check(row.text(5) == "/workspace with spaces" && row.text(6) == "/bin/cat");
      check(row.integer(7) > 0 && row.integer(8) >= row.integer(7));
      check(row.integer(9) == static_cast<std::int64_t>(LaunchPhase::output_actor) && row.text(10) == "SystemResources");
      check(row.next() && row.integer(0) == 3 && row.integer(1) == 4);
      check(row.integer(9) == static_cast<std::int64_t>(LaunchPhase::pane_registration) && row.text(10) == "OutOfMemory");
      check(row.integer(7) > 0 && row.integer(8) >= row.integer(7));
      check(!row.next());
      Statement sessions{database, "SELECT COUNT(*) FROM session"};

      check(sessions.next() && sessions.integer(0) == 0);
    }

    template <ConcurrentAllocator Memory>
    void checkLaunchEventOwnership(Memory& memory) {
      SqliteConnection database{":memory:"};

      migrateHistory(database);
      LaunchHistoryWriter writer{database};

      for (const auto phase : {LaunchPhase::pane_registration, LaunchPhase::wait_actor, LaunchPhase::output_actor}) {
        std::string workspace = "/retained/workspace";
        std::string shell = "/retained/shell";
        std::string cause = "RetainedFailureCause";
        const auto identity = static_cast<unsigned>(phase) + 1;
        HistoryEvent owned{memory, HistoryEventView{.kind = HistoryEventKind::launch_failed, .session = {.pane = identity, .started_at_ms = 100, .workspace_path = workspace, .shell = shell}, .finished_at_ms = 200, .failure = {identity, phase, cause}}};

        workspace.assign("modified");
        shell.assign("modified");
        cause.assign("modified");
        writer.persist(owned.view());
      }

      Statement rows{database, "SELECT phase, workspace_path, shell, cause FROM launch_attempt ORDER BY phase"};

      for (std::int64_t phase = 0; phase < 3; ++phase) {
        check(rows.next() && rows.integer(0) == phase);
        check(rows.text(1) == "/retained/workspace" && rows.text(2) == "/retained/shell" && rows.text(3) == "RetainedFailureCause");
      }

      check(!rows.next());
    }

  }

  void testLaunchFailures() {
    SystemAllocator system;
    BudgetAllocator budget{system, 64 * 1024 * 1024};
    SynchronizedAllocator synchronized{budget};
    MemoryAdapter adapter{synchronized};
    ConcurrentMemory& memory = adapter;

    checkLaunchPersistence(memory);
    checkLaunchEventOwnership(memory);
    check(budget.liveBytes() == 0);
  }

  const telar::testing::Case case_launch_failures{"launch_failure.launch_failures", testLaunchFailures};

}
