module telar.runtime.resources.limits.report;

namespace telar::runtime::resources::limits {

  void Report::run(state::memory::Limits& reached, resources::Limits& limits, state::memory::ClientSession& client, const telar::ReportLimit& message) {
    limits.receive(reached, client, message);
  }


}
