export module telar.runtime.resources.history.query_stats;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Counts what the history holds, in all and per command.
  struct QueryStats {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::HistoryStatsQuery>, dispatch::Control<telar::QueryHistoryCommandStats>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
