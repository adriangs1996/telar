export module telar.runtime.resources.files.note_agent_touches;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.files.touches;
import telar.runtime.state.memory.client_layouts;
import telar.wire.files;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::files {

  // Keeps the files an agent's tool names, for who asks the explorer: the line of a tool starts
  // with its mark.
  struct NoteAgentTouches {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::AgentReported>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<PaneStore>, dispatch::Passes<TouchNote>>;

    template <typename Pass>
    [[tbc::generic]] inline static void run(const PaneStore& panes, Pass& pass, const state::memory::events::AgentReported& event) {
      if (!event.event.starts_with(tool_mark)) {
        return;
      }

      if (const auto pane = asTerminal(panes.find(event.pane))) {
        pass(TouchNote{.pane = event.pane, .actor = TouchActor::agent, .provider = event.provider, .text = event.event, .directory = std::string_view{pane->core.cwd}, .seconds = now()});
      }
    }

    // What an agent's line starts with when it names the tool it runs.
    static constexpr std::string_view tool_mark = "» ";

    // Seconds since the epoch.
    [[nodiscard]] static std::uint64_t now() noexcept;
  };

}
