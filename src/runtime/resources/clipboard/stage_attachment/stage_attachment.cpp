module telar.runtime.resources.clipboard.stage_attachment;

import std;

namespace telar::runtime::resources::clipboard {

  void StageAttachment::run(AttachmentStaging& staging, const state::memory::Clients& clients, state::memory::ClientSession& client, const telar::StageAttachment& message) {
    staging.stage(clients, client, message);
  }

}
