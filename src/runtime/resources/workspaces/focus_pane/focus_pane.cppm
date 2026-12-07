export module telar.runtime.resources.workspaces.focus_pane;

import telar.runtime.dispatch;
import telar.wire.layout;

export namespace telar::runtime::resources::workspaces {

  // Asks a window to focus a pane, and hears that it did.
  struct FocusPane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RequestPaneFocus>, telar::CompletePaneFocus>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
