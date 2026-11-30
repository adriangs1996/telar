export module telar.config.core;

import std;
import telar.tbc;
import telar.lua;
import telar.platform.paths;
import telar.base.diagnostics;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

export {
  namespace telar::runtime {

    struct GraphicsLimits {
      static constexpr std::size_t kibibyte = 1024;
      static constexpr std::size_t mebibyte = kibibyte * kibibyte;
      static constexpr std::size_t maximum_pane_bytes = 256 * mebibyte;
      static constexpr std::size_t maximum_global_bytes = 512 * mebibyte;
      static constexpr std::size_t payload_bytes = 64 * kibibyte;
      static constexpr std::size_t recommended_chunk_bytes = 3072;
      static constexpr std::size_t maximum_chunks_per_image = maximum_pane_bytes / 2 / recommended_chunk_bytes;

      std::size_t pane_bytes = maximum_pane_bytes;
      std::size_t global_bytes = maximum_global_bytes;

      [[nodiscard]] constexpr std::size_t screenBytes() const noexcept {
        return pane_bytes / 2;
      }
    };

  }
}

// Interface: telar_config/limit_notices.cppm
export {
  namespace telar::runtime::config {

    // The notices view the names of the limits they are told about, in region `a`: each name, noun
    // and route is a string literal.
    //
    // Send, as Rust's `unsafe impl Send` would say: a client's generation is read on a worker and
    // handed whole to the window.
    // - entries_ are limit reaches whose views are of literals, static storage that outlives every
    //   thread, as every add in lib/config, the window's readers and the components' picks passes; count_ is an integer.
    // Sync is left undeclared: only Send is asked of it.
    class [[tbc::send]] LimitNotices {
    public:
      void add(tbc::ref_a<LimitReach> reach) noexcept;
      [[nodiscard]] std::span<const LimitReach> entries() const noexcept;
      void print() const noexcept;

    private:
      static constexpr std::size_t capacity = 16;

      tbc::val_a<ds::Array<LimitReach, capacity>> entries_{};
      std::size_t count_ = 0;
    };

  }
}

// Interface: telar_config/value_constraints.cppm
export {
  namespace telar::runtime::config {

    void optionalChoice(const lua::Value& value, std::initializer_list<std::string_view> choices);
    void optionalWholeNumber(const lua::Value& value, double minimum, double maximum);
    void optionalUtf8Text(const lua::Value& value, std::size_t maximum_bytes);

    template <typename Number>
    using Bounds = lua::Bounds<Number>;

    // The position of the value in `names`, if the value is present.
    [[nodiscard]] ds::Option<std::size_t> optionalChoiceIndex(const lua::Value& value, std::span<const std::string_view> names);

    // The value of `name` in `names` as an enum whose values follow the table. Stays in the
    // interface because it is a template over the caller's enum; the lookup is out of line.
    template <typename Enum, std::size_t Count>
    [[nodiscard]] [[tbc::generic]] ds::Option<Enum> optionalChoice(const lua::Value& value, const ds::Array<std::string_view, Count>& names) {
      const auto index = optionalChoiceIndex(value, names);

      return index ? ds::Option{static_cast<Enum>(*index)} : ds::none;
    }

    [[nodiscard]] ds::Option<double> optionalNumber(const lua::Value& value, Bounds<double> bounds);

    // A whole number within the bounds, if the value is present.
    [[nodiscard]] ds::Option<double> optionalWholeValue(const lua::Value& value, Bounds<double> bounds);

    // Stays in the interface because it is a template over the caller's integer type.
    template <typename Integer>
    [[nodiscard]] [[tbc::generic]] ds::Option<Integer> optionalWhole(const lua::Value& value, Bounds<double> bounds) {
      const auto number = optionalWholeValue(value, bounds);

      return number ? ds::Option{static_cast<Integer>(*number)} : ds::none;
    }

    [[nodiscard]] ds::Option<bool> optionalBoolean(const lua::Value& value);

  }
}

// Interface: telar_config/ui_value_constraints.cppm
export {
  namespace telar::runtime::config {

    void printableUiText(const lua::Value& source, std::string_view text, bool allow_tab = false);
    tbc::val_a<std::string_view> fittedUiText(tbc::val_a<std::string_view> text, tbc::val_b<LimitReach> reach, tbc::mut_b<LimitNotices> limits);
    bool equalUiName(std::string_view left, std::string_view right) noexcept;
    void uiIcon(const lua::Value& value);
    void uiMark(const lua::Value& value);
    void hexadecimalColor(const lua::Value& value);

  }
}

// Interface: telar_config/agents/provider.cppm
export {
  namespace telar::runtime {

    struct ProviderDescription {
      std::string_view name;
      std::string_view display_name;
      std::string_view placeholder;
      AgentAttachmentMarkers attachments;
      ds::Array<std::string_view, 2> process_names;
    };

    ProviderDescription describeProvider(AgentProvider provider) noexcept;
    AgentProvider builtinProviderFromExecutable(std::string_view name) noexcept;
    AgentProvider providerNamed(std::string_view name) noexcept;

  }
}

// Interface: telar_config/integration_provider.cppm
export {
  namespace telar::runtime::config {

    // Where an agent keeps the hook settings telar installs, which the CLI writes and the runtime
    // reads back to tell whether a shared agent server reports through them.
    struct IntegrationProvider {
      std::string_view name;
      const char* environment = nullptr;
      std::string_view home_directory;
      std::string_view environment_suffix;
      std::string_view file;
      std::span<const std::string_view> events;
      std::span<const std::string_view> worktree_events;
      // Events whose entries are hooks themselves, where the others wrap them in a group.
      std::span<const std::string_view> flat_events;
      std::string_view timeout;
      bool flat_hooks = false;
      // The settings' member that holds the events: Antigravity names each block of hooks, so telar's is its own.
      std::string_view hooks_key = "hooks";
      // The tools a group of hooks applies to, when the agent wants them named.
      std::string_view matcher;
      // The agent refuses the tool a hook fails or times out on, so telar's hook always succeeds.
      bool fail_open = false;
      std::string_view launch_note;

      static IntegrationProvider describe(AgentProvider provider);

      // The path lives in the memory it is written to, region `a`.
      [[tbc::unchecked("environment is null or a NUL-terminated string")]] tbc::val_a<ds::String<Memory>> root(tbc::mut_a<Memory> memory, const EnvironmentSource& source, bool legacy = false) const;

    private:
      static constexpr auto claude_events = ds::Array<std::string_view, 10>{"SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop", "StopFailure", "Notification", "SessionEnd", "CwdChanged"};
      static constexpr auto claude_worktree_events = ds::Array<std::string_view, 2>{"WorktreeCreate", "WorktreeRemove"};
      static constexpr auto codex_events = ds::Array<std::string_view, 9>{"SessionStart", "UserPromptSubmit", "PermissionRequest", "PreToolUse", "PostToolUse", "Stop", "Interrupt", "SubagentStop", "SessionEnd"};
      static constexpr auto cursor_events = ds::Array<std::string_view, 7>{"sessionStart", "beforeSubmitPrompt", "preToolUse", "postToolUse", "postToolUseFailure", "stop", "sessionEnd"};
      static constexpr auto antigravity_events = ds::Array<std::string_view, 5>{"SessionStart", "PreInvocation", "PreToolUse", "PostToolUse", "Stop"};
      static constexpr auto antigravity_flat_events = ds::Array<std::string_view, 3>{"SessionStart", "PreInvocation", "Stop"};
    };

  }
}

// The allocator IntegrationProvider::root is built for, in core.cpp.
namespace telar::runtime::config {

}

// Interface: telar_config/local_modules.cppm
export {
  namespace telar::runtime::config {

    using LocalModules = lua::LocalModules<lua::ModuleDomain::configuration>;

  }
}
