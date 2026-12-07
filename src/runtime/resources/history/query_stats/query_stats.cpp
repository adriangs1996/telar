module telar.runtime.resources.history.query_stats;

namespace telar::runtime::resources::history {

  void QueryStats::run(Database& database, const telar::HistoryStatsQuery& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.stats(request, reply);
  }

  void QueryStats::run(Database& database, const telar::QueryHistoryCommandStats& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.commandStats(request, reply);
  }

}
