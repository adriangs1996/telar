module telar.runtime.resources.editor.forget_client;

namespace telar::runtime::resources::editor {

  void ForgetClient::run(Opening& opening, const state::memory::events::ClientDropped& event) noexcept {
    opening.forget(event.client);
  }

}
