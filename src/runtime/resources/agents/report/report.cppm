export module telar.runtime.resources.agents.report;

import telar.runtime.dispatch;
import telar.wire.agents;

export namespace telar::runtime::resources::agents {

  // Takes an agent's report of what it is and does.
  struct Report {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReportAgent>, dispatch::Control<telar::ReportAgentTitle>, dispatch::Control<telar::ReportAgentSession>, dispatch::Control<telar::ReportAgentProgress>, dispatch::Control<telar::ReportAgentCommand>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
