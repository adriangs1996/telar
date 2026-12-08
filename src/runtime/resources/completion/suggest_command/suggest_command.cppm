export module telar.runtime.resources.completion.suggest_command;

import telar.runtime.dispatch;
import telar.runtime.resources.completion.suggestions.generator;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.editor;

export namespace telar::runtime::resources::completion {

  // Suggests the rest of a pane's command, from the prompt BuildPrompt built of its screen.
  struct SuggestCommand {
    using Triggers = dispatch::Triggers<dispatch::OnPassed<telar::SuggestCommand>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<suggestions::Generator>>;

    static void run(suggestions::Generator& generator, const telar::SuggestCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
  };

}
