export module telar.runtime.resources.completion;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.completion.shell_words;
import telar.runtime.resources.completion.words;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.editor;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources {

  // The words a line completes with: this host's own (files, commands, branches…), its shell's,
  // and a remote host's through the connection its ssh shares, each found on threads of their own.
  class Completion {
  public:
    static constexpr std::string_view owner = "completion";
    static constexpr dispatch::Place place = dispatch::Place::memory;

    Completion(tbc::mut_a<ConcurrentMemory> memory, tbc::val_a<std::string_view> configuration_directory, tbc::holds<const completion::ShellCompletionOptions&, tbc::lt::a> shell, tbc::holds<const completion::ShellCompletionOptions&, tbc::lt::a> remote);

    // Asks for the words of a terminal's line. A shell's request let go to make room comes back,
    // to be answered with no words: it may be another client's.
    [[nodiscard]] ds::Option<completion::ShellCompletionAsked> completeWords(tbc::holds<const PaneStore&, tbc::lt::a> panes, state::memory::ClientSession& client, const CompleteWords& request);

    // Asks for the spec of a command a terminal's line names.
    void requestSpec(tbc::holds<const PaneStore&, tbc::lt::a> panes, state::memory::ClientSession& client, const RequestCommandSpec& request);

    // What signals that words were found.
    [[nodiscard]] ds::Array<int, 3> descriptors() const noexcept;

    // Hands the words found to `words`, and a shell's to `shell`. Kept here: the consumers are the
    // caller's callables.
    template <typename Words, typename Shell>
    [[tbc::generic]] inline void collect(const Words& words, const Shell& shell) {
      words_.collect(words);
      shell_words_.collect(shell);
      remote_entries_.collect(shell);
    }

  private:
    [[nodiscard]] ds::Option<completion::ShellCompletionAsked> askRemote(const TerminalBody& pane, state::memory::ClientSession& client, const CompleteWords& request);

    tbc::val_a<completion::WordRequest> makeWordRequest(const state::memory::ClientSession& client, std::uint64_t request_id, CompletionProvider provider, std::string_view prefix, tbc::holds<const TerminalBody&, tbc::lt::a> pane) const;

    static void failDropped(state::memory::ClientSession& client, ds::Option<std::uint64_t> dropped);

    // What it finds is kept in the runtime's memory, and its requests share the names of the
    // panes they were asked for, which that memory holds.
    tbc::view<completion::Words, tbc::lt::a> words_;
    tbc::view<completion::ShellWords, tbc::lt::a> shell_words_;
    tbc::view<completion::ShellWords, tbc::lt::a> remote_entries_;
    // The PATH the runtime started with, for a pane whose shell named none.
    std::string_view path_;
  };

}

export namespace telar::runtime::resources::completion {

  // Words were found, by the words' worker, a shell or a host `ssh` reached.
  struct WordsFound {};

}
