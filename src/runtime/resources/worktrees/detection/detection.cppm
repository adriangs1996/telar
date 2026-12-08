module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.worktrees.detection;

import std;
import telar.tbc;
import telar.base.ds;
import telar.runtime.workers.request_worker;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.monitor;
import telar.runtime.agent_observation.pane_observer.processor;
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
  namespace telar::runtime::resources::worktrees {

    // Kept whole: tests instantiate it with their own fake Probe (worktree_detection_test's GatedWorktreeDetector).
    template <WorktreeDetector Probe>
    class [[tbc::generic]] Detection {
    public:
      // The probe is built in place on its worker from the arguments.
      template <typename... Arguments>
      inline explicit Detection(Arguments&&... probe)
          : worker_(std::in_place, std::forward<Arguments>(probe)...) {}

      // Not inlined: publish() calls it on every wake, and its locals in publish()'s frame would span stack
      // pages that each cost a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] inline void tick(runtime::Worktrees& worktrees, const PaneStore& panes) {
        collect(worktrees, panes);
        if (pending_) {
          return;
        }

        const auto items = panes.items();

        for (std::size_t slot = 0; slot < items.size(); ++slot) {
          const auto* pane = items[slot];
          auto& checked = checked_.atMut(slot);

          if (pane == nullptr || (checked.pane == pane->id && checked.revision == pane->cwd_revision)) {
            continue;
          }

          checked = {.pane = pane->id, .revision = pane->cwd_revision};
          if (pane->exit_status || pane->location.workspace.kind != WorkspaceLocation::Kind::workspace || !pane->cwd.view().starts_with('/') || worktrees.containing(pane->cwd) != nullptr) {
            continue;
          }

          WorktreeDetectionRequest request{.pane = pane->id, .generation = pane->generation, .cwd_revision = pane->cwd_revision};

          request.cwd.assign(pane->cwd);
          if (worker_.submit(request)) {
            pending_ = true;
          } else {
            checked = {};
          }

          return;
        }
      }

      inline void collect(runtime::Worktrees& worktrees, const PaneStore& panes) {
        worker_.collect([&](const WorktreeDetectionResult& result) {
          pending_ = false;
          const auto* pane = findPane(panes, {.id = result.pane, .generation = result.generation});
          if (pane == nullptr || pane->cwd_revision != result.cwd_revision || result.root_length == 0 || result.root_length > pane->cwd.size() || pane->location.workspace.kind != WorkspaceLocation::Kind::workspace) {
            return;
          }

          try {
            worktrees.registerEntry(RegisterWorktree{
                .source = worktrees.sourceFor(pane->location.workspace.id),
                .origin = WorktreeOrigin::external,
                .path = std::string_view{pane->cwd}.substr(0, result.root_length),
                .branch = result.branch.view(),
            });
          } catch (const RequestError&) { // NOLINT(bugprone-empty-catch): a checkout the catalog refuses stays unlisted, as one never detected
          }
        });
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

    private:
      // The cwd revision each slot of the pane table was last looked at for, with its pane: a
      // slot a new pane takes is looked at again.
      struct Checked {
        std::uint64_t pane = 0;
        std::uint64_t revision = 0;
      };

      ObservationWorker<Probe> worker_;
      ds::Array<Checked, PaneStore::capacity> checked_{};
      bool pending_ = false;
    };

  }
}
