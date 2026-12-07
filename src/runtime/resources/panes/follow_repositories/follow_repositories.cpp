module telar.runtime.resources.panes.follow_repositories;

import telar.base.ds;
import telar.runtime.agent_observation.pane_observer.processor;
import telar.wire.vocabulary;

namespace telar::runtime::resources::panes {

  void FollowRepositories::run(ShellGitService& shell_git, state::memory::Panes& panes, RepositoryRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
    shell_git.collect([&](const ShellGitResult& result) {
      auto pane = asTerminal(findPane(panes, {.id = result.pane, .generation = result.generation}));
      if (!pane || pane->body.shell_state.remote || pane->core.git == result.summary) {
        return;
      }

      if (pane->core.git.branch.view() != result.summary.branch.view() && pane->body.observer) {
        const auto branch = result.summary.repository ? result.summary.branch.view() : std::string_view{};

        pane->body.observer->bytes(ObservationKind::branch, byteView(branch), ds::none);
      }

      pane.getMut().core.git = result.summary;
      ++pane.getMut().core.git_revision;
    });
  }

}
