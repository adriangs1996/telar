export module telar.vocabulary;

import std;

// The plain types the wire protocol shares with the platform layer: what a process launches
// with, the size of its terminal and why a request failed. They carry no codec, so a library
// that starts processes uses them without depending on the protocol; the protocol's schemas
// describe them on the wire.
export {
  namespace telar {

    using Byte = std::uint8_t;

    // | `TerminalSize` | `cols:u16, rows:u16, cell_width_px:u16, cell_height_px:u16` |
    struct TerminalSize {
      std::uint16_t cols;
      std::uint16_t rows;
      std::uint16_t cell_width_px;
      std::uint16_t cell_height_px;

      bool operator==(const TerminalSize&) const noexcept = default;
    };

    // A pane as the runtime names it: its id, and the generation that tells apart the panes a
    // reused id has named.
    struct PaneKey {
      std::uint64_t id = 0;
      std::uint64_t generation = 0;
    };

    // What a pane is: what it shows, and how the program in it is driven. The runtime keeps what
    // every kind shares in one place and each kind's own beside it, so adding a kind adds its own
    // state and leaves the others alone.
    enum class PaneKind : Byte {
      // A program on a PTY, drawn as the terminal it writes to.
      terminal = 1,
      // A Neovim the runtime starts and is the only UI of, drawn grid by grid.
      nvim = 2,
      // The explorer of a window, standing among the panes of a tab. It runs no program: the
      // window draws it, and the runtime keeps where its windows are.
      explorer = 3,
      // An HTML document of the runtime's, standing among the panes of a tab. It runs no
      // program: the window draws the page, and every view of the document shares its state.
      html = 4,
    };

    enum class EnvironmentMode : Byte {
      inherit_runtime = 0,
      replace = 1,
    };

    struct EnvironmentEntry {
      std::string_view name;
      std::string_view value;
    };

    struct Launch {
      std::string_view cwd;
      std::uint64_t cwd_source = 0;
      std::span<const std::string_view> arguments;
      EnvironmentMode environment_mode = EnvironmentMode::inherit_runtime;
      std::span<const EnvironmentEntry> environment;
    };

    enum class FailureCode : std::uint8_t {
      pane_not_found = 1,
      invalid_request = 2,
      spawn_failed = 3,
      permission_denied = 4,
      resource_limit = 5,
      internal = 6,
      workspace_not_found = 7,
      tab_not_found = 8,
      agent_blocked = 9,
      pane_exited = 10,
      worktree_not_found = 11,
      pane_focused = 12,
      prompt_rate_limited = 13,
      agent_not_working = 14,
      interrupt_unsupported = 15,
      foreign_process = 16,
      process_not_found = 17,
      // The request is for a pane of another kind: a terminal's for an editor, or the reverse.
      unsupported_pane_kind = 18,
    };

  }

  namespace telar::runtime {

    class RequestError final : public std::exception {
    public:
      explicit RequestError(FailureCode code, const char* message) noexcept;

      [[nodiscard]] FailureCode code() const noexcept;
      [[nodiscard]] const char* what() const noexcept override;

    private:
      FailureCode code_;
      const char* message_;
    };

  }
}
