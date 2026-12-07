export module telar.runtime.resources.worktrees;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.limits;
import telar.runtime.resources.worktrees.detection;
import telar.runtime.resources.worktrees.git_probe;
import telar.runtime.state.memory.client_layouts;
import telar.base.ds;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources {

  // What the worktrees' git says of them, and the checkouts panes enter, each found on a thread
  // of its own; the worktrees' table is the runtime's memory.
  class Worktrees {
  public:
    static constexpr std::string_view owner = "worktrees";
    static constexpr dispatch::Place place = dispatch::Place::memory;

    explicit Worktrees(Limits& limits);

    // Asks for what the git of the worktree checked longest ago says, once its interval passed,
    // one worktree at a time: `pass` hands the probe to the workers, false when they are full. Not inlined:
    // publish() calls it on every wake, and its locals in publish()'s frame would span stack
    // pages that each cost a page fault after a pane's fork() (see Connection::read).
    template <typename Pass>
    [[gnu::noinline]] [[tbc::generic]] inline void observe(const runtime::Worktrees& worktrees, Pass& pass) {
      if (observing_) {
        return;
      }

      const auto now = std::chrono::steady_clock::now();
      const Worktree* selected = nullptr;

      for (const auto* entry : worktrees.items()) {
        if (entry == nullptr || entry->state == WorktreeState::gone) {
          continue;
        }

        const auto interval = entry->command_state == CommandState::running && entry->probe_failures < 2 ? std::chrono::seconds{5} : std::chrono::seconds{30};
        if (now - entry->checked_at < interval) {
          continue;
        }

        if (selected == nullptr || selected->checked_at > entry->checked_at) {
          selected = entry;
        }
      }

      if (selected == nullptr) {
        return;
      }

      worktrees::WorktreeProbeRequest request{};

      request.identity = selected->id;
      request.path.assign(selected->path);
      request.base = selected->base;
      if (pass(request)) {
        observing_ = selected->id;
      }
    }

    // Keeps what a worktree's git said.
    void observed(runtime::Worktrees& worktrees, const worktrees::WorktreeProbeResult& result);

    // Notes a worktree's command that exited and a worktree's workspace that closed.
    static void refresh(runtime::Worktrees& worktrees, const PaneStore& panes, const WorkspaceStore& workspaces) noexcept;

    // Registers the checkouts the panes entered, which the detection's thread found.
    void detect(runtime::Worktrees& worktrees, const PaneStore& panes);

    // Registers what the detection's thread found since.
    void collectDetected(runtime::Worktrees& worktrees, const PaneStore& panes);

    // What signals that the detection found a checkout.
    [[nodiscard]] int detectionDescriptor() const noexcept;

  private:
    ds::Option<std::uint64_t> observing_;
    Limits& limits_;
    worktrees::Detection<worktrees::WorktreeDetectionProbe> detection_;
  };

  namespace worktrees {

    // The worktrees as an agent's report names one: lent by the loop with the table and the
    // workspaces' revision, which a worktree registered changes, as resources::Clients lends the
    // sessions.
    class Checkouts {
    public:
      Checkouts(tbc::mut_a<runtime::Worktrees> worktrees, tbc::mut_a<std::uint64_t> workspace_revision) noexcept;

      // The worktree `cwd` is in; else the checkout at `path` an agent of `pane` said it works in,
      // registered as an external worktree of the pane's workspace; else 0. `branch` names it, or
      // the last part of its path.
      std::uint64_t resolve(const Pane& pane, std::string_view cwd, std::string_view path, std::string_view branch);

      // The worktree `identity` names; a request for another is refused.
      [[nodiscard]] const Worktree& require(std::uint64_t identity);

      // Notes that worktree `identity` runs, in `pane` of `workspace`, the program `label` names.
      void launched(std::uint64_t identity, std::uint64_t workspace, std::uint64_t pane, std::string_view label);

      // Forgets worktree `identity`.
      void forget(std::uint64_t identity);

    private:
      tbc::mut_a<runtime::Worktrees> worktrees_;
      tbc::mut_a<std::uint64_t> workspace_revision_;
    };

  }

}

export namespace telar::runtime::resources::worktrees {

  // The worker that detects the worktrees the panes are in answered.
  struct WorktreesDetected {};

}
