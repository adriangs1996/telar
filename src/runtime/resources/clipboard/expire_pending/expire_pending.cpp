module telar.runtime.resources.clipboard.expire_pending;

namespace telar::runtime::resources::clipboard {

  void ExpirePending::run(HostClipboard<>& host, AttachmentStaging& staging, const state::memory::Clients& clients, std::chrono::steady_clock::time_point now) noexcept {
    host.expire(clients, now);
    staging.expire(clients, now);
  }

}
