module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.workspaces.git;

import std;
import telar.runtime.dispatch;
import telar.tbc;

import telar.runtime.workers.request_worker;

import telar.wire.vocabulary;
import telar.wire.editor;
import telar.wire.files;
import telar.platform.primitives;
#if (TELAR_DIAGNOSTICS)
#endif

import telar.runtime.workspaces.git_probe;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.base.diagnostics;
import telar.runtime.workspaces.git_status;
import telar.base.ds;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/workspace_git_service.cppm
export {
  namespace telar::runtime {

    // Kept whole: tests instantiate it with their own fake Probe (workspace_git_test's ControlledGitProbe).
    template <WorkspaceGitObserver Probe>
    class [[tbc::generic]] WorkspaceGitService {
    public:
      using Clock = std::chrono::steady_clock;
      static constexpr auto probe_interval = std::chrono::seconds{5};

      // The probe is built in place on its worker from the arguments.
      template <typename... Arguments>
      inline explicit WorkspaceGitService(resources::Limits& limits, Arguments&&... probe)
          : limits_(limits),
            worker_(std::in_place, std::forward<Arguments>(probe)...) {}

      // Not inlined: publish() calls it on every wake, and its locals in publish()'s frame would span stack
      // pages that each cost a page fault after a pane's fork() (see SqliteConnection::read).
      [[gnu::noinline]] inline std::chrono::nanoseconds tick(RuntimeModel& model, Clock::time_point now) {
        collect(model, now);
        if (pending_) {
          return probe_interval;
        }

        if (now < next_check_ && checked_revision_ == model.workspaceRevision()) {
          return next_check_ - now;
        }

        const Workspace* oldest = nullptr;

        next_check_ = now + probe_interval;
        checked_revision_ = model.workspaceRevision();
        for (const auto* workspace : model.workspaces.items()) {
          if (workspace == nullptr) {
            continue;
          }

          const auto due = workspace->git_checked_at + probe_interval;

          next_check_ = std::min(next_check_, due);
          if (due <= now && (oldest == nullptr || workspace->git_checked_at < oldest->git_checked_at)) {
            oldest = workspace;
          }
        }

        if (oldest != nullptr) {
          WorkspaceGitRequest request{.identity = oldest->id};

          request.path.assign(oldest->path);
          if (worker_.submit(request)) {
            pending_ = oldest->id;
          }

          return probe_interval;
        }

        return next_check_ - now;
      }

      inline void collect(RuntimeModel& model, Clock::time_point now) {
        worker_.collect([&](const WorkspaceGitResult& result) {
          if (pending_ != result.identity) {
            return;
          }

          pending_.reset();
          next_check_ = now;
          auto* workspace = model.workspaces.find(result.identity);
          if (workspace == nullptr) {
            return;
          }

          if (result.timed_out && !workspace->git_timed_out) {
            limits_.report(LimitReach{.name = "gitstatus.status_timeout", .noun = "milliseconds", .value = std::chrono::duration_cast<std::chrono::milliseconds>(git_status_timeout).count()});
          }

          workspace->git_timed_out = result.timed_out;
          workspace->git_checked_at = now;
          const auto branch = result.present ? result.branch.view() : std::string_view{};
          const bool dirty = result.present && result.dirty.valueOr(workspace->git_dirty);
          if (workspace->git_branch.view() != branch || workspace->git_dirty != dirty) {
            workspace->git_branch.assign(branch);
            workspace->git_dirty = dirty;
            ++model.workspace_revision;
          }
        });
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

    private:
      resources::Limits& limits_;
      ObservationWorker<Probe> worker_;
      ds::Option<std::uint64_t> pending_;
      Clock::time_point next_check_;
      std::uint64_t checked_revision_ = 0;
    };

  }
}

export namespace telar::runtime::resources::workspaces {

  // The worker that reads the workspaces' repositories answered.
  struct GitRead {};

}
