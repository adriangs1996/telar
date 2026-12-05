export module telar.gui.foundation.core:theme;

import std;

import telar.wire.vocabulary;
import telar.base.ds;

// Interface: core/background_opacity.cppm
export {
  namespace telar::gui::inline foundation::inline core {

    struct BackgroundOpacity {
      enum class Surface : std::uint8_t {
        sidebar,
        topbar,
        bottombar,
        workspace,
        pane,
      };
      static constexpr ds::Array<const char*, 5> names{"sidebar", "topbar", "bottombar", "workspace", "pane"};
      ds::Array<ds::Option<float>, names.size()> overrides{};

      [[nodiscard]] float resolve(Surface surface, float fallback) const noexcept;

      [[nodiscard]] float minimum(float fallback) const noexcept;
    };

  }
}

// Interface: core/theme_values.cppm
export {
  namespace telar::gui::inline foundation::inline core {

    enum class ThemeName : std::uint8_t {
      shade,
      vesper,
      catppuccin,
      tokyo_night,
      pierre_dark,
      pierre_dark_soft,
      kanagawa,
      kanagawa_dragon,
      terminal,
      cybervenom,
      zenburn,
      gruvbox,
      gruvbox_hard,
      dracula,
      transylvania,
      transylvania_vela,
      transylvania_sangre,
      transylvania_conde,
      transylvania_frank,
    };

    enum class Appearance : std::uint8_t {
      unknown,
      light,
      dark,
    };

    enum class PaletteRole : std::uint8_t {
      accent,
      panel_bg,
      surface0,
      surface1,
      surface_dim,
      overlay0,
      overlay1,
      text,
      subtext0,
      mauve,
      green,
      yellow,
      red,
      blue,
      teal,
      peach,
    };

    enum class SyntaxRole : std::uint8_t {
      plain,
      keyword,
      string,
      number,
      comment,
      constant,
      builtin_constant,
      builtin,
      func,
      type,
      parameter,
      property,
      namespace_name,
      operator_name,
      punctuation,
    };

    inline constexpr ds::Array theme_names{"shade", "vesper", "catppuccin", "tokyo_night", "pierre_dark", "pierre_dark_soft", "kanagawa", "kanagawa_dragon", "terminal", "cybervenom", "zenburn", "gruvbox", "gruvbox_hard", "dracula", "transylvania", "transylvania_vela", "transylvania_sangre", "transylvania_conde", "transylvania_frank"};
    inline constexpr ds::Array palette_names{"accent", "panel_bg", "surface0", "surface1", "surface_dim", "overlay0", "overlay1", "text", "subtext0", "mauve", "green", "yellow", "red", "blue", "teal", "peach"};
    inline constexpr ds::Array syntax_names{"plain", "keyword", "string", "number", "comment", "constant", "builtin_constant", "builtin", "func", "type", "parameter", "property", "namespace", "operator", "punctuation"};

    using ThemeRgb = ds::Array<Byte, 3>;

    struct TerminalThemeValues {
      ThemeRgb foreground{};
      ThemeRgb background{};
      ds::Option<ThemeRgb> cursor_color;
      ds::Option<ThemeRgb> cursor_text_color;
      static constexpr std::size_t palette_size = 16;
      ds::Array<ThemeRgb, palette_size> palette{};

      bool operator==(const TerminalThemeValues&) const = default;
    };

    struct SyntaxStyleValues {
      CellColor color;
      bool italic = false;
      bool bold = false;

      bool operator==(const SyntaxStyleValues&) const = default;
    };

    struct ThemeValues {
      ThemeName base = ThemeName::terminal;
      ds::Array<CellColor, palette_names.size()> palette{};
      TerminalThemeValues terminal;
      ds::Array<ds::Option<SyntaxStyleValues>, syntax_names.size()> syntax_styles{};

      [[nodiscard]] CellColor color(PaletteRole role) const noexcept;

      [[nodiscard]] SyntaxStyleValues syntaxStyle(SyntaxRole role) const noexcept;

      bool operator==(const ThemeValues&) const = default;
    };

    struct ThemeSelection {
      ThemeValues base;
      ds::Option<ThemeValues> light;
      ds::Option<ThemeValues> dark;

      [[nodiscard]] ThemeValues resolve(Appearance appearance, const ds::Option<ThemeValues>& locked = {}) const noexcept;
    };

  }
}

// Interface: core/color.cppm
export {
  namespace telar::gui::inline foundation::inline core {

    struct Color {
      float r = 0;
      float g = 0;
      float b = 0;
      float a = 1;

      static constexpr Color rgb(std::uint32_t rgb, float alpha = 1) noexcept {
        constexpr float channel_max = 255;
        constexpr unsigned channel_bits = 8;
        constexpr unsigned channel_mask = 255;

        return {.r = static_cast<float>((rgb >> (channel_bits * 2)) & channel_mask) / channel_max, .g = static_cast<float>((rgb >> channel_bits) & channel_mask) / channel_max, .b = static_cast<float>(rgb & channel_mask) / channel_max, .a = alpha};
      }

      bool operator==(const Color&) const = default;
    };

    // WCAG 2.x contrast ratio of two opaque colors, from 1 (equal) to 21 (black on white).
    [[nodiscard]] float contrast(Color first, Color second) noexcept;

    // `ink` as close to itself as it can stay while reading at `ratio` on the opaque `ground`:
    // unchanged when it already does, else mixed toward black or white, whichever the ground
    // lets go further.
    [[nodiscard]] Color legible(Color ink, Color ground, float ratio) noexcept;

    // Transylvania Conde's projected colors, so a window paints the default theme before its configuration loads.
    struct DefaultTheme {
      static constexpr Color background = Color::rgb(0x21222c);
      static constexpr Color foreground = Color::rgb(0xdadae0);
      static constexpr Color surface = Color::rgb(0x282a36);
      static constexpr Color elevated = Color::rgb(0x3b3e50);
      static constexpr Color border = Color::rgb(0x2e303e);
      static constexpr Color muted = Color::rgb(0x9f9fab);
      static constexpr Color accent = Color::rgb(0xb5a4d7);
      static constexpr Color selection = elevated;
      static constexpr Color cursor = Color::rgb(0xb5a4d7);
      static constexpr Color success = Color::rgb(0xaac8a3);
      static constexpr Color warning = Color::rgb(0xdfc892);
      static constexpr Color failure = Color::rgb(0xdf7f78);
      static constexpr std::size_t palette_size = 16;
      static constexpr ds::Array<Color, palette_size> palette{
          Color::rgb(0x282a36),
          Color::rgb(0xdf7f78),
          Color::rgb(0xaac8a3),
          Color::rgb(0xdfc892),
          Color::rgb(0xb5a4d7),
          Color::rgb(0xd495b2),
          Color::rgb(0x96bbca),
          Color::rgb(0xdadae0),
          Color::rgb(0x848498),
          Color::rgb(0xe59993),
          Color::rgb(0xbbd3b5),
          Color::rgb(0xe5d3a8),
          Color::rgb(0xc4b6df),
          Color::rgb(0xddaac1),
          Color::rgb(0xabc9d5),
          Color::rgb(0xf1f1f4),
      };
    };

    struct Theme {
      ThemeName name = ThemeName::transylvania_conde;
      Color background = DefaultTheme::background;
      Color foreground = DefaultTheme::foreground;
      Color surface = DefaultTheme::surface;
      Color elevated = DefaultTheme::elevated;
      Color border = DefaultTheme::border;
      Color muted = DefaultTheme::muted;
      Color accent = DefaultTheme::accent;
      Color selection = DefaultTheme::selection;
      Color cursor = DefaultTheme::cursor;
      ds::Option<Color> cursor_text = DefaultTheme::background;
      Color success = DefaultTheme::success;
      Color warning = DefaultTheme::warning;
      Color failure = DefaultTheme::failure;
      ds::Array<Color, DefaultTheme::palette_size> palette = DefaultTheme::palette;
      ds::Array<CellColor, palette_names.size()> chrome{};
      // Syntax colors for text the GUI highlights itself, such as the prompt editor.
      ds::Array<CellColor, syntax_names.size()> syntax{};
      // Bit N styles syntax role N.
      std::uint16_t syntax_italic = 0;
      std::uint16_t syntax_bold = 0;

      [[nodiscard]] Color chromeColor(PaletteRole role) const noexcept;

      bool operator==(const Theme&) const = default;

      [[nodiscard]] Color resolve(const CellColor& color, Color fallback) const noexcept;
    };

    bool hasAttribute(const CellStyle& style, CellAttribute attribute) noexcept;

  }
}

// Interface: core/color_name.cppm
export {
  namespace telar::gui::inline foundation::inline core {

    struct ColorName {
      // Send, as Rust's `unsafe impl Send` would say, for the std::variant the rule does not see
      // into (D9): it keeps its index and the one alternative it holds in its own storage, with
      // no pointer and nothing shared, so it moves whole to the thread that takes it.
      // - CellColor is an enumeration and three bytes; PaletteRole an enumeration. Each is Send.
      //   An alternative added here must be Send too.
      // Sync is left undeclared: only Send is asked of it.
      struct [[tbc::send]] Value : std::variant<CellColor, PaletteRole> {
        using variant::variant;
      };

      [[nodiscard]] static ds::Option<Value> parse(std::string_view name) noexcept;

    private:
      [[nodiscard]] static bool sameRole(std::string_view left, std::string_view right) noexcept;

      [[nodiscard]] static ds::Option<Value> literal(std::string_view name) noexcept;
    };

  }
}

// Interface: presentation/theme.cppm
export {
  namespace telar::gui::inline foundation::inline core {

    Color themeRgb(ThemeRgb bytes) noexcept;
    Theme projectTheme(const ThemeValues& values) noexcept;

  }
}
