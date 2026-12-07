export module telar.runtime.resources.completion.words;

import std;
import telar.sys.posix;

import telar.git;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.runtime.workers.request_worker;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.base.ds;
import telar.tbc;

// The values a completion spec leaves to the runtime, found where the shell runs: commands on
// its PATH, the repository's branches, the hosts in the SSH configuration and the targets of
// the makefile in its directory. Read on a worker, so a slow file system never stalls panes.
export namespace telar::runtime::resources::completion {

  struct WordRequest {
    static constexpr std::size_t prefix_bytes = 256;
    static constexpr std::size_t path_bytes = 8192;

    std::uint64_t client = 0;
    std::uint64_t request = 0;
    CompletionProvider provider = CompletionProvider::command;
    FixedText<prefix_bytes> prefix;
    FixedText<PATH_MAX> directory;
    FixedText<PATH_MAX> home;
    FixedText<path_bytes> path;
    // The shell whose builtins and keywords count as commands, and the aliases and functions
    // it reported; without them a missing command cannot be told from an unreported one.
    IntegratedShell shell = IntegratedShell::none;
    tbc::val_a<std::shared_ptr<const ds::String<ConcurrentMemory>>> names;
    // Asks for the completion spec of the command `prefix` names instead of words, and the
    // digest of the spec the client already holds.
    bool spec = false;
    std::uint64_t known_digest = 0;
    // A shell on another host, which `ssh` reached: what it runs and what its aliases stand for
    // are not this host's to tell, so a spec is offered for any command named.
    bool remote = false;
  };

  struct Word {
    tbc::val_a<ds::String<ConcurrentMemory>> text;
    tbc::val_a<ds::String<ConcurrentMemory>> description;

    bool operator==(const Word&) const = default;
    auto operator<=>(const Word&) const = default;
  };

  // Built on the worker's thread and dropped on the runtime's, so its text lives in memory both
  // can reach, region `a`.
  struct WordResult {
    explicit WordResult(tbc::mut_a<ConcurrentMemory> memory);

    std::uint64_t client = 0;
    std::uint64_t request = 0;
    tbc::val_a<ds::Vec<Word, ConcurrentMemory>> words;
    bool truncated = false;
    // For a spec request: the command, whether a spec describes it where the shell runs, and
    // the spec when the client does not hold it already.
    bool spec = false;
    tbc::val_a<ds::String<ConcurrentMemory>> command;
    CommandSpecState spec_state = CommandSpecState::unavailable;
    std::uint64_t digest = 0;
    tbc::val_a<ds::String<ConcurrentMemory>> source;
    // The words an alias stands for, when the command is one.
    tbc::val_a<ds::String<ConcurrentMemory>> expansion;
  };

  // The completion specs telar ships, by the command they describe.
  std::span<const std::pair<std::string_view, std::string_view>> shippedSpecs() noexcept;

  // What a host `ssh` reached printed for a provider, where its files and programs are: the
  // file the provider reads (the makefile, or the nearest justfile, package.json or compose
  // file), the references or remotes git lists, the count of stashes, the processes ps lists,
  // or, for commands, the programs on its PATH a line each.
  struct HostSource {
    CompletionProvider provider = CompletionProvider::command;
    std::string_view prefix;
    // The remote shell, whose builtins are commands too.
    IntegratedShell shell = IntegratedShell::none;
    std::string_view text;
  };

  // Adds the words `source` offers that start with its prefix, read as this host's own are, and
  // sorted, bounded and each once as the reader's; false when some were left out.
  bool hostWords(tbc::mut_a<ConcurrentMemory> memory, const HostSource& source, tbc::mut_a<ds::Vec<Word, ConcurrentMemory>> words);

  class WordReader {
  public:
    using Request = WordRequest;
    using Result = WordResult;

    static constexpr std::size_t maximum_words = 256;
    static constexpr std::size_t maximum_file = std::size_t{1024} * 1024;
    static constexpr std::size_t maximum_entries = 65536;

    // User specs come from `completions` in the configuration directory the runtime resolved.
    // What it reads and returns lives in `memory`, which must outlive the reader and its results.
    explicit WordReader(tbc::mut_a<ConcurrentMemory> memory, std::string_view configuration_directory = {});

    tbc::val_a<Result> observe(const Request& request) noexcept;

    void stop() noexcept;

  private:
    // The words the request's provider offers that start with its prefix, sorted but for processes.
    void collect(const Request& request, tbc::mut_a<Result> result);

    // The spec of the command the request names, when the shell runs it: the user's own from
    // the completions directory when it compiles, else the one telar ships.
    void spec(const Request& request, tbc::mut_a<Result> result);

    // The user's spec for `name`, from the completions directory beside the configuration;
    // empty when there is none or it does not compile.
    tbc::val_a<ds::String<ConcurrentMemory>> userSpec(std::string_view name);

    tbc::mut_a<ConcurrentMemory> memory_;
    tbc::val_a<ds::String<ConcurrentMemory>> completions_;
    tbc::val_a<git::StatusReader> git_;
    // Whether each user spec, by digest, compiled: a spec is compiled once, not per request.
    tbc::val_a<ds::Map<std::uint64_t, bool, ConcurrentMemory>> compiled_;
  };

  // One query at a time; later ones wait in order, at most a few per client.
  class Words {
  public:
    static constexpr std::size_t waiting_per_client = 4;

    explicit Words(tbc::mut_a<ConcurrentMemory> memory, std::string_view configuration_directory = {});

    // The service keeps the request, and the names it shares, until its turn comes. A client
    // with as many waiting as it keeps makes room: the id of its oldest waiting request, which
    // will not be answered and the caller fails, comes back.
    [[nodiscard]] ds::Option<std::uint64_t> request(tbc::holds<const WordRequest&, tbc::lt::a> request);

    // The consumer is the caller's type; the queue's collect is a template over it too.
    template <typename Consumer>
    [[tbc::generic]] inline void collect(Consumer&& consume) {
      queue_.collect(worker_, std::forward<Consumer>(consume));
    }

    int descriptor() const noexcept;

  private:
    tbc::val_a<ObservationWorker<WordReader>> worker_;
    tbc::val_a<SerialQueue<WordRequest>> queue_;
  };

}
