export module telar.runtime.resources.completion.suggestions;

import std;
import telar.runtime.dispatch;
import telar.tbc;
import telar.runtime.resources.completion.suggestions.generator;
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

      void idle() noexcept;

      void stop() noexcept;

      // The generator an entry declared it writes.
      template <typename Grant>
        requires std::same_as<Grant, dispatch::Writes<suggestions::Generator>>
      [[tbc::generic]] inline suggestions::Generator& lend() noexcept {
        return engine_;
      }

    private:
      suggestions::Generator engine_;
    };

  }
}
