module telar.runtime.resources.agents.report;

import telar.runtime.agent_observation.snapshot;
import telar.base.diagnostics;

namespace telar::runtime::resources::agents {

  void Report::tooManyTasks(resources::Limits& limits) {
    limits.report(LimitReach{.name = "agents.max_tasks", .noun = "tasks", .value = AgentProgress::task_capacity, .requested = AgentProgress::task_capacity + 1, .route = "agents"});
  }

}
