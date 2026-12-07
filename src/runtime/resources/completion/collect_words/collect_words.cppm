export module telar.runtime.resources.completion.collect_words;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.completion;

export namespace telar::runtime::resources::completion {

  // Hands the words found on to completion/deliver_words.
  struct CollectWords {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<WordsFound>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Completion>>;

    template <typename Announce>
    [[tbc::generic]] inline static void run(resources::Completion& completion, WordsFound /*source*/, std::uint64_t /*identity*/, const Event& /*event*/, const Announce& announce) {
      completion.collect(announce, announce);
    }
  };

}
