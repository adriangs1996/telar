module telar.runtime.resources.history.query_stats;

namespace telar::runtime::resources::history {

  void QueryStats::run(Access access, const telar::HistoryStatsQuery& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().stats(request, reply);
  }

  void QueryStats::run(Access access, const telar::QueryHistoryCommandStats& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().commandStats(request, reply);
  }

}
