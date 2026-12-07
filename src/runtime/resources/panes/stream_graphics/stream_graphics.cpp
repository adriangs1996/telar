module telar.runtime.resources.panes.stream_graphics;

namespace telar::runtime::resources::panes {

  void StreamGraphics::run(state::memory::ClientSession& client, const telar::ConfigureGraphics& request) {
    client.shared_graphics = request.shared;
    for (auto& attachment : client.attachments.viewMut()) {
      attachment.getMut().graphics.configure(request.shared);
    }
  }

  void StreamGraphics::run(state::memory::ClientSession& client, const telar::GraphicsCredit& request) {
    if (auto* attachment = client.attachmentMut(request.pane_id)) {
      attachment->graphics.returnCredit(request.bytes);
    }
  }

  void StreamGraphics::run(state::memory::ClientSession& client, const telar::RequestGraphicsSnapshot& request) {
    if (auto* attachment = client.attachmentMut(request.pane_id)) {
      attachment->graphics.requestSnapshot();
    }
  }

}
