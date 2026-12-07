module telar.runtime.resources.completion.deliver_words;

import telar.base.ds;

namespace telar::runtime::resources::completion {

  void DeliverWords::send(state::memory::ClientSession& client, ConcurrentMemory& memory, std::uint64_t request, std::span<const Word> found, bool truncated) {
    ds::Vec<CompletionWord, ConcurrentMemory> words{memory};

    words.reserve(found.size());
    for (const auto& word : found) {
      words.push({.text = word.text.view(), .description = word.description.view()});
    }

    client.connection.send(CompletionWords{.request_id = request, .truncated = truncated, .words = words.view()});
  }

  RequestFailed DeliverWords::exhausted(std::uint64_t request) noexcept {
    return {.request_id = request, .code = FailureCode::resource_limit, .message = "Runtime memory or capacity limit reached"};
  }

}
