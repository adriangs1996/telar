export module telar.runtime.resources.completion.complete_words;

import telar.runtime.dispatch;
import telar.wire.editor;

export namespace telar::runtime::resources::completion {

  // Completes the words of a pane's line, and a command's spec.
  struct CompleteWords {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CompleteWords, telar::RequestCommandSpec>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
