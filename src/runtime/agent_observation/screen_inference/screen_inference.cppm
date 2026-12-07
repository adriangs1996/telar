export module telar.runtime.agent_observation.screen_inference;

import std;
import telar.tbc;

import telar.config.runtime;

import telar.runtime.terminal.text_reader;
import telar.wire.vocabulary;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.runtime.host.session_host;
import telar.base.memory.containers;
import telar.base.ds;

// Interface: agents/prompt_budget.cppm
export {
  namespace telar::runtime {

    class PromptBudget {
    public:
      bool spend(std::uint64_t sender, std::uint64_t target, std::chrono::steady_clock::time_point now) noexcept;

    private:
      struct Pair {
        std::uint64_t sender = 0;
        std::uint64_t target = 0;
        std::chrono::steady_clock::time_point started;
        unsigned count = 0;
      };

      static constexpr std::chrono::seconds window{60};
      static constexpr unsigned prompts_per_window = 8;
      static constexpr std::size_t pair_capacity = 32;
      ds::Array<Pair, pair_capacity> pairs_{};
    };

  }
}

// Interface: agents/resume.cppm
export {
  namespace telar::runtime {

    // The limits of a resumed agent's session id and title.
    inline constexpr std::size_t agent_resume_session_bytes = 64;
    inline constexpr std::size_t agent_resume_title_bytes = 96;

    struct AgentResume {
      AgentProvider provider = AgentProvider::unknown;
      FixedText<agent_resume_session_bytes> session;
      FixedText<agent_resume_title_bytes> title;
      AgentTitleSource title_source = AgentTitleSource::telar;
      bool in_pane = false;
    };

    bool hexadecimal(char value) noexcept;
    bool validResumeSession(AgentProvider provider, std::string_view value) noexcept;

    // The arguments view the session and the caller's array.
    tbc::val_a<std::span<const std::string_view>> resumeArguments(tbc::ref_a<AgentResume> resume, tbc::mut_a<ds::Array<std::string_view, 4>> arguments) noexcept;

  }
}

// Interface: agents/screen_observation.cppm
export {
  namespace telar::runtime {

    struct AgentScreenObservation {
      ds::Option<AgentStatus> status;
      bool restored_draft = false;
      bool identity_confirmed = false;
    };

    std::uint32_t cellCodepoint(const ScreenCell& cell) noexcept;

    struct AgentScreenRow {
      static constexpr std::size_t capacity = 1024;
      ds::Array<char, capacity> bytes{};
      std::size_t length = 0;
      std::uint32_t first = 0;
      std::size_t column = 0;

      [[nodiscard]] std::string_view text() const noexcept;
    };

    // What the agent readers look at in a screen.
    struct AgentScreenView {
      std::span<const ScreenCell> cells;
      std::span<const Byte> row_flags;
      std::uint16_t cols = 0;
      std::uint16_t rows = 0;
      Cursor cursor{};
    };

    AgentScreenView agentScreenView(const Screen& screen) noexcept;

    class AgentScreenReader {
    public:
      explicit AgentScreenReader(const Terminal& terminal, const AgentManifests& manifests = builtinManifests());

      AgentScreenReader(AgentScreenView screen, std::string_view title, const AgentManifests& manifests) noexcept;

      [[nodiscard]] AgentScreenObservation observe(AgentProvider provider) const noexcept;
      [[nodiscard]] ds::Option<AgentSignal> signal(AgentProvider provider) const noexcept;

    private:
      [[nodiscard]] std::span<const ScreenCell> rowCells(std::size_t row) const noexcept;
      [[nodiscard]] AgentScreenRow row(std::size_t index) const noexcept;
      [[nodiscard]] AgentScreenObservation claude() const noexcept;
      // Whether Claude's prompt sits just left of the visible cursor.
      [[nodiscard]] bool cursorAtClaudePrompt() const noexcept;
      static bool codexStatus(const AgentScreenRow& row) noexcept;
      // Whether Codex shows an approval it waits for.
      [[nodiscard]] bool codexApproval(const AgentManifest& manifest) const noexcept;
      [[nodiscard]] AgentScreenObservation codex() const noexcept;
      [[nodiscard]] AgentScreenObservation cursor() const noexcept;
      [[nodiscard]] AgentScreenObservation antigravity() const noexcept;

      static constexpr std::uint32_t claude_prompt = 0x276f;
      AgentScreenView screen_;
      std::string_view title_;
      const AgentManifests& manifests_;
    };

    bool hasIdleScreen(AgentProvider provider) noexcept;

  }
}

// Interface: agents/screen_inference.cppm
export {
  namespace telar::runtime {

    class AgentScreenSample {
    public:
      // The text of the screen's last `row_limit` rows with text, wrapped rows joined.
      std::string_view capture(AgentScreenView screen, std::size_t row_limit = std::numeric_limits<std::size_t>::max()) noexcept;

    private:
      bool prepend(std::string_view bytes) noexcept;
      [[nodiscard]] std::string_view text() const noexcept;

      static constexpr std::size_t capacity = std::size_t{16} * 1024;
      ds::Array<char, capacity> bytes_{};
      std::size_t start_ = bytes_.size();
    };

    class AgentScreenInference {
    public:
      // What the screen says, once per change; a signal of unknown status when the screen stops
      // showing what it said.
      ds::Option<AgentSignal> observe(Terminal& terminal, const AgentManifests& manifests, AgentProvider provider);

      // Forgets what the screen said; a screen the reset lost waits for the agent's composer.
      void reset(bool lost_screen = true) noexcept;

    private:
      ds::Option<AgentSignal> infer(const AgentScreenReader& reader, AgentScreenView screen, const AgentManifests& manifests, AgentProvider provider);
      // What the screen says for the provider, before the signal is deduplicated.
      ds::Option<AgentSignal> screenSignal(const AgentScreenReader& reader, AgentScreenView screen, const AgentManifests& manifests, AgentProvider provider);
      // Whether a composer's signal waits for the work that brings the composer back.
      bool composerLost(const ds::Option<AgentSignal>& signal) noexcept;

      AgentScreenSample sample_;
      ds::Option<AgentSignal> last_signal_;
      bool composer_lost_ = false;
    };

  }
}
