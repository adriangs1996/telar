module telar.runtime.resources.completion.suggestions;

import std;

namespace telar::runtime::resources::completion {

  Suggestions::Suggestions(ConcurrentMemory& memory, suggestions::SuggestionOptions options)
      : engine_(memory, options) {}

  bool Suggestions::available() const noexcept {
    return engine_.available();
  }

  void Suggestions::idle() noexcept {
    engine_.idle();
  }

  void Suggestions::stop() noexcept {
    engine_.stop();
  }

}
