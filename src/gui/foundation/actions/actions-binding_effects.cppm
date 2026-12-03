export module telar.gui.foundation.actions:binding_effects;

import std;

import telar.config.client;
import telar.base.memory.containers;
import telar.wire.vocabulary;
import :action;
import :binding;
import telar.base.ds;

// Interface: config/callback.cppm
export {
  namespace telar::gui::inline foundation::inline actions {

    using runtime::config::BindingContext;

    struct BindingEffects {
      static constexpr std::size_t maximum_effects = 16;
      ds::Array<BindingAction, maximum_effects> actions{};
      std::size_t length = 0;
      std::size_t dropped = 0;
    };

    struct InputExpression {
      enum class Kind : std::uint8_t {
        consume,
        forward,
        keys,
        paste,
      };

      static constexpr std::size_t maximum_keys = 16;
      static constexpr std::size_t maximum_paste_bytes = 4096;
      Kind kind = Kind::consume;
      ds::Array<KeyChord, maximum_keys> keys{};
      std::size_t length = 0;
      runtime::FixedText<maximum_paste_bytes> paste;
    };

  }
}

// Interface: config/action_descriptions.cppm
export {
  namespace telar::gui::inline foundation::inline actions {

    struct NotificationActionDescription {
      runtime::FixedText<max_notification_title_bytes> title;
      runtime::FixedText<max_notification_message_bytes> message;
      NotificationLevel level = NotificationLevel::info;
      std::uint32_t duration_ms = default_notification_duration_ms;
      NotificationTarget target;
    };

    struct DefinitionActionDescription {
      enum class Kind : std::uint8_t {
        panel,
        pick,
      };
      Kind kind = Kind::panel;
      std::uint8_t index = 0;
    };

    struct PluginActionDescription {
      std::uint64_t plugin = 0;
      std::uint64_t action = 0;
    };

    using NamedActionDescription = std::variant<DefinitionActionDescription, PluginActionDescription>;

    // Send, as Rust's `unsafe impl Send` would say, for the std::variant the rule does not see
    // into (D9): it keeps its index and the one alternative it holds in its own storage, with no
    // pointer and nothing shared, so it moves whole to the thread that takes it.
    // - NotificationActionDescription is fixed text, an enumeration, an integer and a target of
    //   values; DefinitionActionDescription an enumeration and an integer; PluginActionDescription
    //   two integers. Each is Send. An alternative added here must be Send too.
    // Sync is left undeclared: only Send is asked of it.
    struct [[tbc::send]] ExtendedActionDescription : std::variant<NotificationActionDescription, DefinitionActionDescription, PluginActionDescription> {
      using variant::variant;
    };

  }
}
