export module telar.runtime.resources.clipboard.stage_attachment;

import telar.runtime.dispatch;
import telar.runtime.resources.clipboard.attachment_staging;
import telar.runtime.state.memory.clients;
import telar.wire.clipboard;

export namespace telar::runtime::resources::clipboard {

  // Stages a file a client attaches, for a pane to paste.
  struct StageAttachment {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::StageAttachment>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<AttachmentStaging>, dispatch::Reads<state::memory::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(AttachmentStaging& staging, const state::memory::Clients& clients, state::memory::ClientSession& client, const telar::StageAttachment& message);
  };

}
