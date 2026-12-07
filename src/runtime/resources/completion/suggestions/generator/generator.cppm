export module telar.runtime.resources.completion.suggestions.generator;

import std;
import telar.tbc;

import telar.runtime.transport.connection;
import telar.platform.process;
import telar.wire.editor;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.base.ds;

// Interface: suggestions/engine.cppm
export {
  namespace telar::runtime::resources::completion::suggestions {

    // Send and Sync, as Rust's `unsafe impl` would say: the options go to the suggestions' worker,
    // and the runtime's thread asks whether they name an agent while it runs.
    // - arguments views texts its caller keeps unchanged until the worker holding the options is
    //   joined, the server's engine arguments, as Rust's `&'a [&'a str]` is Send and Sync; the
    //   span and its views are standard types the rule does not see into (D9).
    // - timeout and idle_timeout are counts.
    struct [[tbc::send]] [[tbc::sync]] SuggestionOptions {
      static constexpr std::chrono::milliseconds default_timeout{30'000};
      static constexpr std::chrono::milliseconds default_idle_timeout{300'000};

      std::span<const std::string_view> arguments;
      std::chrono::milliseconds timeout = default_timeout;
      std::chrono::milliseconds idle_timeout = default_idle_timeout;
    };

    class Generator {
    public:
      // No place: the agent's process, which only the suggestions' worker talks to, is neither the
      // loop's memory nor a disk.
      static constexpr std::string_view owner = "completion";

      explicit Generator(ConcurrentMemory& memory, SuggestionOptions options);

      bool available() const noexcept;
      void stop() noexcept;
      void idle() noexcept;
      void suggest(const SuggestCommand& request, std::string_view prompt, EncodedReply<ConcurrentMemory>& reply);

    private:
      using Clock = std::chrono::steady_clock;

      struct Timeout : std::exception {};

      struct Rejected : std::exception {};

      // Starts the agent when it is not running and hands it the prompt, until it settles.
      void ask(std::string_view prompt);

      // The command the agent's last answer holds.
      std::string_view answer();

      // Whether a record of the agent says it settled; one that refuses the prompt throws.
      static bool settles(std::string_view line);

      static std::string_view extract(std::string_view text) noexcept;
      void poll(bool writing);
      void write(std::string_view bytes);
      void nextLine();

      static constexpr std::size_t maximum_record = std::size_t{64} * 1024;
      ConcurrentMemory& memory_;
      SuggestionOptions options_;
      ds::Option<PipeProcess> process_;
      ByteQueue<ConcurrentMemory> input_;
      ds::String<ConcurrentMemory> line_;
      ds::String<ConcurrentMemory> text_;
      ds::String<ConcurrentMemory> encoded_;
      Clock::time_point deadline_;
      Clock::time_point last_used_;
      std::atomic<bool> stopping_{false};
    };

  }
}

// Interface: suggestions/prompt.cppm
export {
  namespace telar::runtime::resources::completion::suggestions {

    // What a suggestion is asked from: the pane's working directory, its last screen rows and what
    // the user asked for.
    struct SuggestionContext {
      std::string_view cwd;
      std::string_view screen;
      std::string_view request;
    };

    tbc::val_a<ds::String<ConcurrentMemory>> suggestionPrompt(tbc::mut_a<ConcurrentMemory> memory, SuggestionContext context);

  }
}
