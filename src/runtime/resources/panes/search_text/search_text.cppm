export module telar.runtime.resources.panes.search_text;

import telar.runtime.dispatch;
import telar.wire.content;

export namespace telar::runtime::resources::panes {

  // Searches a pane's text.
  struct SearchText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::SearchPane>, dispatch::Control<telar::SearchPaneRows>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
