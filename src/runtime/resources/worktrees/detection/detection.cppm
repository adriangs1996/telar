module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.worktrees.detection;

import std;
import telar.tbc;
import telar.runtime.workers.request_worker;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.monitor;
import telar.runtime.agents.observation.processor;
import telar.runtime.resources.worktrees.git_probe;
import telar.wire.vocabulary;
import telar.wire.worktrees;
import telar.runtime.terminal.control;
import telar.client;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/worktree_detection_service.cppm
export {
  namespace telar::runtime {

    // Kept whole: tests instantiate it with their own fake Probe (worktree_detection_test's GatedWorktreeDetector).
    template <WorktreeDetector Probe>
    class [[tbc::generic]] WorktreeDetectionService {
    public:
      // The probe is built in place on its worker from the arguments.
      template <typename... Arguments>
      inline explicit WorktreeDetectionService(Arguments&&... probe)
          : worker_(std::in_place, std::forward<Arguments>(probe)...) {}

      // Not inlined: publish() calls it on every wake, and its locals in publish()'s frame would span stack
      // pages that each cost a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] inline void tick(RuntimeModel& model) {
        collect(model);
        if (pending_) {
          return;
        }

        for (auto* pane : model.panes.items()) {
          if (pane == nullptr || pane->worktree_checked_cwd == pane->cwd_revision) {
            continue;
          }

          pane->worktree_checked_cwd = pane->cwd_revision;
          if (pane->exit_status || pane->location.workspace.kind != WorkspaceLocation::Kind::workspace || !pane->cwd.view().starts_with('/') || model.worktrees.containing(pane->cwd) != nullptr) {
            continue;
          }

          WorktreeDetectionRequest request{.pane = pane->id, .generation = pane->generation, .cwd_revision = pane->cwd_revision};

          request.cwd.assign(pane->cwd);
          if (worker_.submit(request)) {
            pending_ = true;
          } else {
            pane->worktree_checked_cwd.reset();
          }

          return;
        }
      }

      inline void collect(RuntimeModel& model) {
        worker_.collect([&](const WorktreeDetectionResult& result) {
          pending_ = false;
          const auto* pane = findPane(model.panes, {.id = result.pane, .generation = result.generation});
          if (pane == nullptr || pane->cwd_revision != result.cwd_revision || result.root_length == 0 || result.root_length > pane->cwd.size() || pane->location.workspace.kind != WorkspaceLocation::Kind::workspace) {
            return;
          }

          try {
            const auto registered = model.worktrees.registerEntry(RegisterWorktree{
                .source = model.worktrees.sourceFor(pane->location.workspace.id),
                .origin = WorktreeOrigin::external,
                .path = std::string_view{pane->cwd}.substr(0, result.root_length),
                .branch = result.branch.view(),
            });

            model.workspace_revision += registered.created;
          } catch (const RequestError&) { // NOLINT(bugprone-empty-catch): a checkout the catalog refuses stays unlisted, as one never detected
          }
        });
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

    private:
      ObservationWorker<Probe> worker_;
      bool pending_ = false;
    };

  }
}
