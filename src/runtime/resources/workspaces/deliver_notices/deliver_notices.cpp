module telar.runtime.resources.workspaces.deliver_notices;

namespace telar::runtime::resources::workspaces {

  void DeliverNotices::run(resources::Workspaces& workspaces, resources::Clients& clients, std::chrono::steady_clock::time_point /*now*/) {
    workspaces.deliverNotices(clients.sessions());
  }

}
