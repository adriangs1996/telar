export module telar.runtime.resources.editor.forget_client;

import telar.runtime.dispatch;
import telar.runtime.resources.editor.opening;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::editor {

  // An editor a client that left was opening is no longer its to wait for.
  struct ForgetClient {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::ClientDropped>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Opening>>;

    static void run(Opening& opening, const state::memory::events::ClientDropped& event) noexcept;
  };

}
