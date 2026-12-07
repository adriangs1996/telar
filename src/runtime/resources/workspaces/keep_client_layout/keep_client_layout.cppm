export module telar.runtime.resources.workspaces.keep_client_layout;

import telar.runtime.dispatch;
import telar.wire.layout;

export namespace telar::runtime::resources::workspaces {

  // Keeps a window's layout of the workspaces.
  struct KeepClientLayout {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::UpdateClientLayout>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
