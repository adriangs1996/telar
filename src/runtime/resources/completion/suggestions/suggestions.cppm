export module telar.runtime.resources.completion.suggestions;

import std;
import telar.runtime.workers.background_executor;
import telar.runtime.resources.completion.suggestions.generator;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.base.memory.allocators;

// Interface: runtime/suggestion_service.cppm
export {
  namespace telar::runtime::resources::completion {

    class Suggestions {
    public:
      explicit Suggestions(ConcurrentMemory& memory, suggestions::SuggestionOptions options);

      bool available() const noexcept;

      void process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context = {});

      void idle() noexcept;

      void stop() noexcept;

    private:
      suggestions::Generator engine_;
    };

  }
}
