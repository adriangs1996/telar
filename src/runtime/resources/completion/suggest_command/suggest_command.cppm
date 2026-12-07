export module telar.runtime.resources.completion.suggest_command;

import telar.runtime.dispatch;
import telar.wire.editor;

export namespace telar::runtime::resources::completion {

  // Suggests the rest of a pane's command.
  struct SuggestCommand {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::SuggestCommand>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
