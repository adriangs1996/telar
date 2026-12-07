export module telar.runtime.resources.panes.read_text;

import telar.runtime.dispatch;
import telar.wire.content;

export namespace telar::runtime::resources::panes {

  // Reads a pane's text.
  struct ReadText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReadPane>, telar::ReadPaneRows>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
