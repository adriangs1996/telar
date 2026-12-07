export module telar.runtime.resources.panes.refresh_panes;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.panes;
import telar.runtime.resources.panes.media;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.terminal.shell_integration.git_context;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Reaps the panes whose child exited, then gives each terminal what it needs between events: its
  // clipboard requests advanced, its shell observed when it changes the terminal without
  // printing, its repository followed and its exit recorded. The loop comes back on the beat.
  struct RefreshPanes {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::refresh>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Calls<resources::Clients>, dispatch::Calls<dispatch::Of<MediaWork>>, dispatch::Calls<ShellGitService>>;

    template <typename Resource, typename Media>
    [[tbc::generic]] inline static std::chrono::nanoseconds run(Resource& resource, state::memory::Panes& panes, resources::Clients& clients, Media& media, ShellGitService& shell_git, std::chrono::steady_clock::time_point now) {
      const auto beat = resource.beat(now);

      for (auto* stored : panes.items()) {
        if (stored == nullptr) {
          continue;
        }

        // SIGCHLD says a child exited; a closed output usually means it did. The beat catches a
        // child whose signal went to no one, such as one reaped while a test drives the loop.
        if (!stored->exit_status && (beat.reap || stored->output_closed)) {
          stored->exit_status = reapProcess(*stored);
          panes.revision += static_cast<std::uint64_t>(stored->exit_status.hasValue());
        }

        if (const auto terminal = asTerminal(stored)) {
          refresh(resource, clients, media, shell_git, *terminal, now, beat.poll);
        }
      }

      return beat.next;
    }

  private:
    // Not inlined: inside the wake, its body costs every frame about 1% more instructions
    // (runtime-probe, full screens), which the call does not.
    template <typename Resource, typename Media>
    [[gnu::noinline]] [[tbc::generic]] inline static void refresh(Resource& resource, resources::Clients& clients, Media& media, ShellGitService& shell_git, PaneRef<TerminalBody> pane, std::chrono::steady_clock::time_point now, bool poll) {
      try {
        if (resources::Clipboard::advance(clients.sessions(), pane, now) && !pane.core.output_closed) {
          resource.flushInput(pane);
          media.updateReadInterest(pane);
        }
      } catch (const std::exception&) {
        resource.failOutput(pane);
      }

      // A program can change the terminal without printing, as `read -s` does; one that
      // prints is observed as it reads.
      if (poll && !pane.core.exit_status && pane.body.shell_state.phase != ShellPhase::prompt) {
        pane.body.observeShell();
      }

      followRepository(pane, shell_git);
      if (pane.core.exit_status && pane.core.output_closed && !pane.core.exit_observed) {
        pane.body.observer->shellExit(*pane.core.exitCode());
        pane.core.exit_observed = true;
      }
    }

    // The repository of the directory a pane's shell is at.
    template <typename ShellGit>
    [[tbc::generic]] inline static void followRepository(PaneRef<TerminalBody> pane, ShellGit& shell_git) {
      // A remote shell's repository is not on this host: forget the local one it left.
      if (pane.body.shell_state.remote && (pane.core.git.repository || !pane.core.git_directory.view().empty())) {
        pane.core.git = {};
        pane.core.git_directory.assign(std::string_view{});
        ++pane.core.git_revision;
      }

      // Back at the prompt after a command, or in another directory: read its repository.
      if (!pane.body.shell_zones || pane.body.shell_state.remote || pane.body.shell_state.phase != ShellPhase::prompt) {
        return;
      }

      // The zones are read and the repository's directory written apart, as Rust splits a borrow of a pane.
      const auto& zones = *pane.body.shell_zones;
      auto& git_directory = pane.core.git_directory;
      const auto directory = zones.directory();
      if (pane.core.git_commands != pane.body.shell_state.commands || git_directory.view() != directory) {
        pane.core.git_commands = pane.body.shell_state.commands;
        git_directory.assign(directory);
        shell_git.request(pane.core.id, pane.core.generation, directory);
      }
    }
  };

}
