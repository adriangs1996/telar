module telar.runtime.resources.worktrees;

import telar.base.text.utf8;
import telar.wire.worktrees;
import telar.base.diagnostics;
import telar.runtime.workspaces.git_status;

namespace telar::runtime::resources {

  namespace {

    // Applies a measured probe of a worktree's checkout; whether what clients show of it changed.
    bool applyMeasurement(Worktree& entry, const worktrees::WorktreeProbeResult& result) noexcept {
      entry.probe_failures = 0;
      const bool pending = result.dirty || result.files != 0 || result.ahead != 0;

      entry.had_changes |= pending;
      const auto state = !pending && entry.had_changes ? WorktreeState::integrated : WorktreeState::active;
      const bool changed = entry.state != state || entry.diff_added != result.added || entry.diff_removed != result.removed || entry.diff_files != result.files || entry.commits_ahead != result.ahead;

      entry.state = state;
      entry.diff_added = result.added;
      entry.diff_removed = result.removed;
      entry.diff_files = result.files;
      entry.commits_ahead = result.ahead;
      return changed;
    }

  }

  Worktrees::Worktrees(Limits& limits)
      : limits_(limits) {}

  void Worktrees::observed(runtime::Worktrees& worktrees, const worktrees::WorktreeProbeResult& result) {
    if (observing_ != result.identity) {
      return;
    }

    observing_.reset();
    auto* entry = worktrees.find(result.identity);
    if (result.timeout != worktrees::GitProbeTimeout::none && (entry == nullptr || entry->probe_failures == 0)) {
      const auto timeout = result.timeout == worktrees::GitProbeTimeout::status ? git_status_timeout : worktrees::git_distance_timeout;
      const auto* const name = result.timeout == worktrees::GitProbeTimeout::status ? "gitstatus.status_timeout" : "gitstatus.base_distance_timeout";

      limits_.report(LimitReach{.name = name, .noun = "milliseconds", .value = static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(timeout).count())});
    }

    if (entry == nullptr) {
      return;
    }

    entry->checked_at = std::chrono::steady_clock::now();
    bool changed = false;

    if (!result.present) {
      changed = entry->state != WorktreeState::gone;
      entry->state = WorktreeState::gone;
    } else {
      if (!result.branch.view().empty() && result.branch.view() != entry->branch.view()) {
        entry->branch = result.branch;
        changed = true;
      }

      if (entry->base.view().empty() && !result.base.view().empty()) {
        entry->base = result.base;
        changed = true;
      }

      if (result.measured) {
        changed |= applyMeasurement(*entry, result);
      } else {
        entry->probe_failures = std::min(entry->probe_failures + 1, 2U);
      }
    }

    if (changed) {
      worktrees.changed();
    }
  }

  void Worktrees::refresh(runtime::Worktrees& worktrees, const PaneStore& panes, const WorkspaceStore& workspaces) noexcept {
    bool changed = false;

    for (auto* entry : worktrees.items()) {
      if (entry == nullptr) {
        continue;
      }

      if (entry->command_pane) {
        const auto* pane = panes.find(*entry->command_pane);
        if (pane != nullptr && pane->exit_status) {
          entry->command_exit = *pane->exitCode();
          entry->command_state = CommandState::exited;
          entry->command_pane.reset();
          changed = true;
        }
      }

      if (entry->workspace && workspaces.find(*entry->workspace) == nullptr) {
        entry->workspace.reset();
        changed = true;
      }
    }

    if (changed) {
      worktrees.changed();
    }
  }

  void Worktrees::detect(runtime::Worktrees& worktrees, const PaneStore& panes) {
    detection_.tick(worktrees, panes);
  }

  void Worktrees::collectDetected(runtime::Worktrees& worktrees, const PaneStore& panes) {
    detection_.collect(worktrees, panes);
  }

  int Worktrees::detectionDescriptor() const noexcept {
    return detection_.descriptor();
  }

  worktrees::Checkouts::Checkouts(tbc::mut_a<runtime::Worktrees> worktrees, tbc::mut_a<std::uint64_t> workspace_revision) noexcept
      : worktrees_(worktrees),
        workspace_revision_(workspace_revision) {}

  std::uint64_t worktrees::Checkouts::resolve(const Pane& pane, std::string_view cwd, std::string_view path, std::string_view branch) { // NOLINT(bugprone-easily-swappable-parameters): the pane's directory, then the worktree's path and branch, as git reports them
    if (const auto* worktree = worktrees_.containing(cwd)) {
      return worktree->id;
    }

    if (path.empty()) {
      return 0;
    }

    const auto name = branch.empty() ? path.substr(path.rfind('/') + 1) : branch;
    const auto result = worktrees_.registerEntry(RegisterWorktree{.source = worktrees_.sourceFor(pane.location.workspace.id), .created_by = pane.id, .origin = WorktreeOrigin::external, .path = path, .branch = name});

    ++workspace_revision_;
    return result.worktree;
  }

  const Worktree& worktrees::Checkouts::require(std::uint64_t identity) {
    const auto* entry = worktrees_.find(identity);
    if (entry == nullptr) {
      throw RequestError{FailureCode::worktree_not_found, "worktree not found"};
    }

    return *entry;
  }

  void worktrees::Checkouts::launched(std::uint64_t identity, std::uint64_t workspace, std::uint64_t pane, std::string_view label) { // NOLINT(bugprone-easily-swappable-parameters): the worktree, then the workspace and the pane it launched in
    constexpr std::size_t command_label_bytes = 48;
    auto* current = worktrees_.find(identity);
    if (current == nullptr) {
      throw RequestError{FailureCode::worktree_not_found, "worktree not found"};
    }

    current->workspace = workspace;
    current->command_pane = pane;
    current->command_state = CommandState::running;
    current->command_exit = 0;
    current->command_label.assign(utf8Prefix(label.substr(label.rfind('/') + 1), command_label_bytes));
    ++workspace_revision_;
  }

  void worktrees::Checkouts::forget(std::uint64_t identity) {
    worktrees_.remove(identity);
    ++workspace_revision_;
  }

}
