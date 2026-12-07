export module telar.runtime.resources.agents.collect_session_files;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.agents;
import telar.runtime.resources.agents.session_files;

export namespace telar::runtime::resources::agents {

  // Applies what the agents' session files said to the agents.
  struct CollectSessionFiles {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<SessionFilesRead>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::agents::SessionFiles>>, dispatch::Writes<resources::Agents>>;

    template <typename Files>
    [[tbc::generic]] inline static void run(Files& files, resources::Agents& agents, SessionFilesRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      files.collect(agents);
    }
  };

}
