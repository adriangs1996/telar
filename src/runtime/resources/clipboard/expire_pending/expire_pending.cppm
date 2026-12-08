export module telar.runtime.resources.clipboard.expire_pending;

import std;
import telar.runtime.dispatch;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.clipboard.attachment_staging;
import telar.runtime.state.memory.clients;

export namespace telar::runtime::resources::clipboard {

  // Drops the runtime clipboard reads and the staged attachments nobody claimed in time.
  struct ExpirePending {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<HostClipboard<>>, dispatch::Writes<AttachmentStaging>, dispatch::Reads<state::memory::Clients>>;

    static void run(HostClipboard<>& host, AttachmentStaging& staging, const state::memory::Clients& clients, std::chrono::steady_clock::time_point now) noexcept;
  };

}
