# Configuring Telar

Start with the complete examples below. The [reference sections](#reference)
cover individual settings once you need them. Commands assume `telar` is
[on your PATH](usage.md#put-telar-on-your-path).

## Start with a small config

Telar works without a config file. To customize it, create
`$XDG_CONFIG_HOME/telar/config.lua`, or `~/.config/telar/config.lua` if that
variable is unset. Create the directory first:

```sh
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/telar"
```

Open `config.lua` in your editor and save this complete configuration. If you
already have a config, edit the corresponding fields instead of replacing it:

```lua
return {
  api_version = 2,
  theme = "vesper",
  gui = {
    font = { size = 16 },
  },
  client = {
    sidebar = { visible = true },
  },
}
```

The window will use Vesper colors and a larger font. The default bundled font
needs no installation. Omitted fields keep their defaults. Every config must
return one table with `api_version = 2`; unknown fields are errors.

Validate the file and open Telar:

```sh
telar config check
telar
```

A successful check prints `telar config: OK`. It does not start a runtime or
window, and it cannot prove that an explicitly named font exists on the machine.

## Change shortcuts

This complete example changes the prefix to `Ctrl+s`, keeps default shortcuts
under that new prefix and adds a global sidebar toggle:

```lua
local telar = require("telar")

return telar.config({
  api_version = 2,
  client = {
    prefix = "ctrl+s",
    keybindings = {
      telar.bind({ "s" }, telar.action.toggle_sidebar()),
      telar.bind_global({ "ctrl+alt+b" }, telar.action.toggle_sidebar()),
    },
  },
})
```

`telar.bind` requires the prefix first; `telar.bind_global` does not. Here,
`Ctrl+s`, then `s` and `Ctrl+Alt+b` both toggle the sidebar. To combine this
with your existing file, add the `require` line at the top and merge `prefix`
and `keybindings` into its `client` table. Keep a single `return` statement.

Custom bindings replace conflicting defaults and leave other defaults active.
Changing the prefix also changes how you invoke the defaults. `cmd` means
`super`, the Command key on macOS. Native text-editing shortcuts take priority.
See [bindings](#bindings) for action names, chords and sequences.

## Use a profile

Profiles let the same file describe more than one setup. This complete example
uses a larger font and hides the sidebar for presentations:

```lua
return {
  api_version = 2,
  theme = "cybervenom",
  gui = { font = { size = 15 } },
  profiles = {
    presentation = {
      gui = { font = { size = 22 } },
      client = { sidebar = { visible = false } },
    },
  },
}
```

```sh
telar config check --profile presentation
telar gui --profile presentation
```

The profile overlays only its supplied fields. The order is compiled defaults,
base config, selected profile, then explicit CLI options. For example,
`telar gui --profile presentation --theme vesper` keeps the profile's font size
but chooses Vesper. A CLI theme remains selected across config reloads.

## Check and reload

For a separate trial file, validate and launch it explicitly:

```sh
telar config check /absolute/path/to/trial.lua
telar gui --config /absolute/path/to/trial.lua
```

A window watches the config it loaded and its imported modules. Save the file;
client and GUI settings reload automatically after validation. If the file did
not exist when the window started, reopen the window with the new file. An
invalid reload keeps the previous working settings and reports the error.

| Change | When it takes effect |
| --- | --- |
| Theme, font, sidebar or keybindings | On a successful window config reload. |
| Selected profile or `--config` file | Choose it when opening a window. |
| `runtime.*` settings | When the runtime starts with those settings. |
| Runtime proxy tap plugins | When the runtime starts; client reload does not replace them. |

A window restart does not restart the runtime. To change runtime settings,
finish/save work in all its panes, run `telar server stop` from an external
terminal, and reopen Telar with the desired config/profile. Stopping the
runtime terminates its running children. For a remote runtime, apply its
settings on that machine; see [remote configuration](remote.md#open-and-reconnect).

| Problem | What to do |
| --- | --- |
| Syntax error or unknown field | Run `telar config check` against the same file and profile as the window; fix the reported setting. |
| Check says OK but the font fails to load | Use an installed family name or remove `family` to use the bundled font. `FontStyleNotFound` means the family exists but has no face with that `style`; use a style name exactly as the font lists it (Font Book on macOS, `fc-list : family style` on Linux). |
| Saving has no effect | Check `--config`, `--profile`, `--no-config` and CLI overrides; a failed reload preserves the old config. |
| A binding disappeared | Check for conflicts with custom bindings and native text-editing shortcuts. |
| History database cannot open | If you set `runtime.history.path`, create its parent directory. Relative paths are resolved beside `config.lua`. |
| Plugin not found | Check the package path relative to the config directory and follow [plugin setup](plugins.md#try-the-example-plugin). |

To recover from a broken window configuration, launch `telar gui --no-config`.
This uses window defaults; it does not reset an already running runtime or
delete your configuration.

## Reference

| Customize | Section |
| --- | --- |
| Colors and presets | [Theme](#theme) |
| Fonts, cursor, padding, transparency and frame rate | [Graphical application](#graphical-application) |
| Agent recognition | [Agents](#agents) |
| Optional model-generated titles and command suggestions | [Runtime model commands](#runtime-model-commands) |
| Custom bars, menus and panels | [Bars](#bars) |
| Actions and shortcuts | [Bindings](#bindings) |
| What puts a file first in a review | [Review flags](#review-flags) |
| Runtime settings and Lua restrictions | [Environment and reload](#environment-and-reload) |

The remaining Lua snippets are **fields or expressions to merge into your
config**, unless they include their own `return` table. Do not paste a second
root table into the same file. The annotated [advanced example](../examples/config.lua)
also includes optional model commands and a sample plugin; read those sections
before enabling them. It is not a minimal starter configuration.

### Retired keys

Some keys only meant something to the retired terminal client. A file that
still sets one loads without it: Telar ignores the key, keeps its default and
says which keys it ignored, in a notice in the window when the file loads or
reloads and as a warning from `telar config check`. A retired key never keeps
the window or the runtime from starting. Remove them from older files:

- `client.sidebar.renderer` chose how the terminal client drew its sidebar;
  the window draws its own.
- `client.notifications.delivery = "terminal"` wrote notices to the terminal
  client's outer terminal; the delivery stays `telar`. See
  [notifications](notifications.md#delivery-channels).
- `client.input.escape_timeout_ms` was how long the terminal client waited
  for the rest of an escape sequence; the window receives whole keys.
- `client.icons` chose between the terminal client's Unicode and Nerd Font
  icon sets; the window always draws the Nerd Font subset embedded in Telar,
  so no Nerd Font needs to be installed.

### Runtime model commands

`runtime.agent_descriptions` is an explicit privacy opt-in. When the first user
request starts model work, Telar sends that request through standard input to
the configured command and accepts one short line as the session title. The
command runs in parallel with the agent and is executed directly, without a
shell. It may contain 1 to 32
arguments and 4096 bytes in total; `timeout_ms` must be between 1000 and 60000.
Telar retains its local placeholder if the command is missing, busy, times out,
or returns invalid output.

The [advanced example](../examples/config.lua) configures a Codex command for
these titles. To use an installed and authenticated Claude Code CLI instead,
add the following inside your `runtime` table:

```lua
agent_descriptions = {
  command = {
    "claude", "--print", "--model", "haiku", "--effort", "low",
    "--tools", "", "--no-session-persistence",
  },
  timeout_ms = 15000,
}
```

`runtime.engine` keeps one headless agent process alive between prompts
instead of starting a command per request. It speaks Pi's RPC contract (JSON
lines over stdin and stdout) and is independent from `agent_descriptions`:
session titles always use the one-shot command, and the engine only serves
the features that name it below. The child starts on the first prompt from
`/`, never from a repository, and is killed after `idle_timeout_ms` without
work (10000 to 3600000, default 300000) or after any protocol failure.
`command` and `timeout_ms` follow the `agent_descriptions` bounds. Run the
engine without tools and without project context unless a feature needs
them:

```lua
engine = {
  command = {
    "pi", "--mode", "rpc", "--no-session", "--no-tools",
    "--no-extensions", "--no-skills", "--no-context-files",
  },
  timeout_ms = 20000,
  idle_timeout_ms = 300000,
}
```

With an engine
configured, `prefix+?` (`telar.action.suggest_command()`) opens the
command suggestion palette: it sends the focused
pane's working directory, its last visible rows and your request to the
engine, and Enter pastes the answer without running it.

### Editor and sounds

`client.editor` selects the executable used to open local file links. For example,
`client = { editor = "/opt/homebrew/bin/nvim" }` works without `$EDITOR` in the
GUI environment. The value must be a nonempty executable name or path, at most
4096 bytes. It is executed directly, with the file path as a separate argument;
shell commands, flags and `~` expansion are not interpreted. A bare name is
resolved using the runtime's `PATH`.

The selected profile can override the base value. Removing the option restores
the client's startup `$EDITOR`; if neither is set, opening a file reports
`EditorUnavailable`. Reloading the configuration changes future file openings
without restarting existing editor panes.

`client.notifications.long_commands = { enabled = true, after_ms = 30000 }`
tells when a command that ran that long ends while the window is behind
another or its pane is out of view; see
[notifications](notifications.md#long-commands).

`client.sound` controls audible agent notifications. All three fields default
to `true`. `ready` applies only to `working -> ready`; `needs_input` applies
only to `working -> blocked`. Initial snapshots, reconnects, repeated states,
failures, and transitions from any other state remain silent. Set
`enabled = false` to disable both sounds for that client or profile.

## Theme

Select a theme once at the root of the configuration:

```lua
theme = "cybervenom"
```

Each preset defines Telar's chrome roles and the native terminal's foreground,
background, ANSI palette and cursor colors. Built-ins are `transylvania-conde`
(the default), `transylvania`, `transylvania-vela`, `transylvania-sangre`,
`transylvania-frank`, `zenburn`, `shade`,
`cybervenom`, `vesper`, `catppuccin` (Mocha), `tokyo-night`, `kanagawa` (Wave),
`kanagawa-dragon`, `gruvbox`, `gruvbox-hard`, `dracula`, `pierre-dark`,
`pierre-dark-soft`, and `terminal`. The Pierre presets use the dark and dark-soft
palettes from Adrian's Neovim theme, including syntax and ANSI colors.
Shade is Nord on a `#191c22` polar night with `#d8dee9` text: control
flow in aurora red, fields and properties in aurora yellow, constants in aurora
orange. It uses `#88c0d0` accents and no italics or bold. Shade's `panel_bg` is
`default`: the chrome takes the terminal background, which the window paints
`#191c22`.
Cybervenom uses a `#211b2f` background, `#aa87f5` accents, and its own terminal
and syntax palettes.
Zenburn sits on `zenburn-bg-1` (`#2b2b2b`) with `#dcdccc` text and every
surface on Zenburn's own grey scale. Roles are told apart by hue, not weight:
keywords `#f0dfaf`, functions `#bde0f3`, types `#a7d1ce`, properties `#dfaf8f`,
constants and numbers `#bfebbf`, strings `#cc9393`. It uses `#f0dfaf` accents
and no italics or bold.
The Gruvbox presets take gruvbox.nvim's dark palette, syntax and ANSI colors,
with `#ebdbb2` text and `#fe8019` accents. `gruvbox` paints panes `#282828`;
`gruvbox-hard` paints them `#1d2021`, where red clears 4.5:1 and comments reach
4.47:1. Functions and strings share Gruvbox's green and are told apart by
weight: functions bold, strings and comments italic.
Dracula takes the Dracula Classic palette and ANSI colors from the
[Dracula specification](https://draculatheme.com/spec), on `#282a36` with
`#f8f8f2` text and `#bd93f9` accents. Its code colors are Dracula's with less
chroma and a little less light, so they glow less than the spec's: keywords and
operators pink `#d182ac`, functions green `#82d890`, types cyan `#9bcfda`,
builtins the same cyan in italic, parameters orange `#d7ad83` in italic and
namespaces the same orange upright, numbers, constants and properties purple
`#a58eca`, strings yellow `#dae0a3`, text `#e1e1de` and comments `#6272a4`.
Muted chrome text uses the comment color too, so it reads at 3:1 against the
background.
The Transylvania presets share one syntax: the keyword color belongs to keywords
alone, operators and punctuation recede to one muted tone, and comments, types,
builtins and parameters are italic. Every syntax role clears 4.5:1 against its
background and comments clear 4:1. `transylvania` is moonlight: `#16181b` with
`#d6d5d1` text, `#a3b6d1` accents and orange keywords. `transylvania-vela` is
candlelight: `#1a1715` with `#ddd4c6` text, `#e3a857` accents and orange keywords.
`transylvania-sangre` is blood: `#17151a` with `#d8d2cf` text and crimson `#d9596c`
accents and keywords. `transylvania-conde` is the count: Dracula's `#21222c` night with `#dadae0` text,
`#b5a4d7` accents and rose keywords; its strings, functions, types and
parameters take the family's gold, sage, steel and peach. `transylvania-frank` is the
stitched monster: Hack The Box's `#141d2b` navy with `#d6dce6` text and green `#a7c37c`
accents and keywords; its strings, functions, types and parameters take gold, steel,
aquamarine and peach. Their ANSI colors come from their syntax colors.
The window uses the preset's terminal
colors; child truecolor and OSC overrides still apply. The `terminal` preset
uses host-relative chrome roles and a neutral explicit palette, since the
window has no exterior terminal to inherit from.

To customize a preset, use the table form. Each section is optional:

```lua
theme = telar.theme({
  base = "vesper",
  colors = { accent = "#a8c98c" },
  terminal = { background = "#111c18", cursor_color = "#a8c98c" },
  syntax = {
    keyword = "#a0a0a0",
    func = "#a8c98c",
    parameter = { fg = "#add0c5", italic = true },
  },
})
```

`syntax` overrides code colors and styles independently of chrome and ANSI.
Its roles are `plain`, `keyword`, `string`, `number`, `comment`, `constant`,
`builtin_constant`, `builtin`, `func`, `type`, `parameter`, `property`,
`namespace`, `operator` and `punctuation`. A role accepts a color string or a
table with `fg`, `italic` and `bold`. Omitted fields inherit their current
values; selecting a new preset replaces the complete theme. Colors accept
`#RRGGBB` or `"default"`.

Shade and both Pierre presets define explicit syntax styles from their Neovim
palettes. Shade uses Nord's roles: nord8 functions, nord7 types, nord9 keywords
with control flow in red, nord15 numbers and nord14 strings, with parameters in
the text color. Other presets derive unspecified roles from
their chrome palette. Explicit `syntax` values take precedence over these defaults.
The prompt editor highlights shell commands with the same roles: commands use
`func`, keywords `keyword`, strings `string`, options and variables `parameter`,
operators `operator` and comments `comment`.
The native diff viewer uses bundled Tree-sitter grammars and highlight queries.
Available categories depend on each language's query; defining a style does
not enable LSP semantic analysis. Theme changes recolor retained tokens.

`colors` overrides chrome roles such as `accent`, `panel_bg`, `text` and
`surface0`. These accept `#RRGGBB` or `"default"`. `terminal` accepts explicit
RGB values only:

| Setting in `theme.terminal` | Meaning |
| --- | --- |
| `foreground` | Default terminal text color. |
| `background` | Terminal background, including unused edge pixels outside the grid. |
| `palette` | Exactly 16 `#RRGGBB` strings in ANSI order: Lua indices `1..8` are normal, `9..16` bright. Indices `16..255` retain the xterm color cube and grayscale ramp. |
| `cursor_color` | Cursor fill or outline. Uses the preset's value, or terminal foreground when unspecified. |
| `cursor_text_color` | Glyph color inside a filled block cursor. Uses the preset's value, or terminal background when unspecified. |

A name or explicit `base` selects a complete preset and discards inherited
color overrides. A table without `base` overlays the current theme, so a
profile can change only its background without copying a palette. `--theme`
overrides the complete theme and remains locked across reloads; it does not
lock fonts or cursor behavior.

`client.theme` remains an alias for older configurations and selects the
same complete theme. Set either `theme` or `client.theme` at a given root/profile
level; declaring both is an error. The earlier `gui.theme` table has moved to
`theme.terminal`. Likewise, `gui.cursor.color` and `gui.cursor.text_color` move
to `theme.terminal.cursor_color` and `theme.terminal.cursor_text_color`.

Shade inherits Vesper's terminal colors unchanged. The ANSI data comes from the [Vesper terminal port](https://github.com/mbadolato/iTerm2-Color-Schemes/blob/master/ghostty/Vesper),
[Catppuccin Mocha](https://github.com/catppuccin/ghostty/blob/main/themes/catppuccin-mocha.conf)
and [Tokyo Night](https://github.com/folke/tokyonight.nvim/blob/main/extras/ghostty/tokyonight_night).
The Vesper preset retains its orange cursor with background-colored text.

Kanagawa and Kanagawa Dragon use the [Kanagawa Neovim palette](https://github.com/rebelot/kanagawa.nvim/tree/bb85e4bfc8d89b0e62c8fa53ccdd13d12e2f77b3),
including its ANSI colors and cursor. They include these Neovim customizations:
Dragon keywords use `#8a93b0`; both variants use `#8fa49e` for types and
`#b6927b` for numbers, builtins and namespaces. Keywords and comments are italic.
Panels use the normal floating-window background, surfaces use the popup menu
and cursor-line backgrounds, and warning/error ink follows diagnostic colors.
These colors are compiled into the presets; Neovim is not a runtime dependency.
Select them with `theme = "kanagawa"` or `theme = "kanagawa-dragon"`, or the
corresponding `--theme` argument.

### Theme picker

`telar.action.theme_picker()`, or `Choose theme` in the palette, opens the
theme picker over the window: a row of slices, one per theme, with the
configuration's theme first. The focused slice opens to show the window itself
in that theme, and the window behind it wears the theme too. Left and Right
(also Up, Down, Tab, the wheel or a click on a slice) focus another theme, and
typing jumps to the first theme whose name starts with what you typed. Enter,
or a click on the open slice, chooses the focused theme. Escape, or a click
outside the slices, puts back the theme the window had. The action has no
default binding.

![The theme picker previews Osaka Jade on the window while the other themes wait as slices beside it](images/telar-theme-picker.png)

The picker lists every preset and the themes the configuration names in
`themes`:

```lua
themes = {
  ["osaka-jade"] = require("themes.osaka-jade"), -- returns telar.theme({...})
  paper = telar.theme({
    base = "zenburn",
    terminal = { background = "#f2ecbc", foreground = "#3c3836" },
  }),
},
```

A name is 1 to 64 letters, digits, `-` or `_`, and the picker shows it with
its words capitalized: `osaka-jade` is "Osaka Jade". Each theme is read as
`theme` is, and a table without `base` starts from Zenburn. A name that names a
preset or one of its aliases, such as `kanagawa-wave` or `catppuccin-mocha`,
takes that preset's place in the list. A profile's `themes` add to the root's.
A table holds at most 64 themes.

The chosen theme is saved in `$XDG_STATE_HOME/telar/theme`, or
`~/.local/state/telar/theme` without that variable. Only its owner can read or
replace the file. Every open window reads it again within about a second, so a
choice made in one window changes them all. The choice holds while the
configuration names the theme it named when you chose: edit `theme` in the
configuration and the configuration wins again. The `Configuration` slot
forgets the choice. Choosing a theme also replaces the one `--theme` started
that window with; a window started with `--theme` does not follow choices made
in other windows.

`client.theme_picker.on_select` runs a command once a theme is chosen, so the
rest of the system can follow it:

```lua
client = {
  theme_picker = {
    on_select = { "/bin/sh", "-c", 'exec "$HOME/bin/system-theme" apply "$1"', "theme", "{}" },
    timeout_ms = 60000,
  },
},
```

It runs as a pick's `on_select` does: an argv without a shell, the chosen
theme's name in place of each argument that is exactly `"{}"`, and at least
one `"{}"` after the program. The name is the one the configuration or the
preset gives the theme, `osaka-jade` or `kanagawa`. `timeout_ms` is 100 to
60000 and defaults to 2000. The command's output is discarded; a nonzero
status, a signal or a timeout shows a client diagnostic. Choosing the
`Configuration` slot runs nothing. A profile's `theme_picker` replaces the
root's `on_select` and `timeout_ms`.

The preview recolors Telar's chrome and the terminal's default colors, cursor
and 16 ANSI colors. A program that sets its own colors, with truecolor or OSC
sequences, keeps them.

## Graphical application

`gui` configures the window, fonts and cursor behavior in `telar gui`. Colors come from the
root `theme`.
See [`examples/gui.lua`](../examples/gui.lua) for a complete runnable example:

```sh
telar config check examples/gui.lua
telar gui --config examples/gui.lua
telar gui --config examples/gui.lua --profile presentation
```

```lua
theme = "cybervenom"
gui = {
  window = {
    titlebar = false, -- the macOS default; Linux defaults to true
    background_opacity = 0.95,
    background_blur = 20,
    padding = { x = 8, y = 8 },
  },
  font = {
    family = "Telar Forma",
    style = "Regular",
    size = 15,
    line_height = 1.15,
    letter_spacing = 0,
    thicken = true,
    thicken_strength = 255,
    hinting = "full", -- fit glyphs to the pixel grid; "native" keeps the platform's rendering
  },
  cursor = { style = "block", blink = true, blink_interval_ms = 600 },
  scroll = { smooth = true, wheel_ms = 80, overscan = 1, sticky_headers = true },
  chrome = { scale = 1 },
  sidebar = { width = "auto" },
  max_fps = 60, -- omit to present at the display's refresh rate
}
```

| Setting | Default | Meaning and bounds |
| --- | --- | --- |
| `window.titlebar` | `false` on macOS, `true` on Linux | Show the native titlebar. On macOS it starts transparent: the traffic lights stay visible and share Telar's top bar, which sits at the window edge; set `true` to restore the native titlebar above it. On Wayland it defaults to the compositor decoration and is a request which the compositor may override. Telar's workspace, tab and status bars remain available either way. |
| `window.background_opacity` | `1` | Background opacity of every surface without a `gui.opacity` override, `0..1`. Text, cursor, controls, modals and cell backgrounds differing from the terminal default retain their own opacity. |
| `window.background_blur` | `20` | Integer `0..255`: macOS blur radius, with `0` disabling blur. On Wayland any positive value requests compositor blur; its intensity remains compositor-controlled. Has no visible effect at opacity `1`. Legacy `true` means `20`, and `false` means `0`. |
| `window.padding.x` | `0` | Logical pixels on each horizontal edge, `0..256`, decimals allowed. |
| `window.padding.y` | `0` | Logical pixels on each vertical edge, `0..256`, decimals allowed. |
| `font.family` | bundled Telar Forma | Installed or bundled family name, at most 256 UTF-8 bytes, without NUL. An empty name or `Telar Forma` uses the bundled default face without requiring a system installation. `JetBrains Mono` is also bundled and can be selected explicitly. |
| `font.style` | empty (regular) | The style name the font advertises for the face to use, such as `Light`, `SemiLight`, `Medium` or `Retina`; matching ignores case. It selects the face's weight, including a variable font's named instances. Bundled faces only provide `Regular`. Telar Forma, including an empty family, rejects other styles; another style with `JetBrains Mono` uses the installed JetBrains Mono. A style the family does not provide fails at startup or rejects the reload instead of falling back to another face. Bold and italic text are still synthesized from this face. |
| `font.size` | `15` | Logical pixel size, equivalent to points on macOS; `6..96`, decimals allowed. The display scale is applied once during rasterization. |
| `font.line_height` | `1.0` | Multiplier of the font's natural line height; `0.75..3`. Extra space is distributed above and below the baseline. |
| `font.letter_spacing` | `0` | Extra logical pixels per cell; `-5..20`. A combination producing a nonpositive cell width fails at startup or rejects the reload. |
| `font.thicken` | `true` | Thicker strokes without changing cell metrics or the terminal's bold attribute. On macOS with `hinting = "native"` it uses CoreGraphics optical font smoothing; otherwise FreeType dilates the outlines. |
| `font.thicken_strength` | `255` | Integer `0..255`, active only with `thicken = true`. With CoreGraphics, `0` is the lightest smoothing, not disabled; with FreeType it dilates by up to half a pixel. `255` is the strongest. |
| `font.hinting` | `"full"` | How the terminal font's outlines fit the pixel grid. `"native"` keeps the platform's rendering: CoreText with `thicken` on macOS, otherwise FreeType with the font's own instructions. `"light"` aligns horizontal features (baseline, x-height, bars) and `"full"` also aligns vertical stems, both through FreeType's autohinter on every platform. Edges get sharper, most visibly at a scale of 1, without changing advances or the grid. Symbol and fallback faces keep `"native"`. |
| `cursor.style` | `block` | `block`, `bar`, `underline`, or `hollow`. |
| `cursor.blink` | `true` | Whether the default cursor blinks. An explicit application DECSCUSR style overrides this default; DEC mode 12 can suppress blinking. |
| `cursor.blink_interval_ms` | `600` | Duration of each visible or hidden phase; integer `100..5000`. |
| `scroll.smooth` | `true` | Scroll a pane's scrollback by pixels: a trackpad moves the rows one to one, with the platform's momentum on macOS and a fling of the gesture's speed elsewhere; a wheel notch eases over three rows; jumps glide. `false` moves whole rows, three a notch. Programs that read the wheel (SGR mouse reporting) and alternate-screen scrolling always get whole notches. A runtime older than schema `cqp00003` scrolls by whole rows. |
| `scroll.wheel_ms` | `80` | How long a wheel notch takes to settle, in milliseconds; integer `0..400`. |
| `scroll.overscan` | `1` | Views of rows, above and below the shown one, the pane asks the runtime for while it moves; `0..4`, decimals allowed. Only a moving pane holds them, and it gives them back after it rests. |
| `scroll.sticky_headers` | `true` | Keep the separator of the command being read on the pane's top row while its own separator is above the view. Needs `client.prompt.mode = "telar"`. |
| `sidebar.width` | `"auto"` | `"auto"` fits the band to its content: the longest card and machine row, at most a third of the window and never below 220. It fits when the window first has its agents, on a reload and when the sidebar's edge is double-clicked, never while agents change, since every width change resizes each pane's terminal. A number is the width in logical pixels; `220..800`, decimals allowed. Scaled by the display and rounded to device pixels, then clamped so the workbench keeps at least 20 columns after the band and its 8 px gap; a window too narrow for the full sidebar shows a workspace rail if space permits. Keyboard `resize_sidebar` moves the width by 16 logical pixels and dragging the edge sets it exactly; both change only this window and are not written back to the file, so the value here is what a new window starts from. A reload that changes the value replaces the window's width; one that leaves it unchanged keeps an interactive choice. |
| `max_fps` | the display's rate | Caps how many frames a second the window presents; an integer `30..240`. By default the window presents at the refresh rate of the display it is on (120 on ProMotion, 144 or 165 on many external monitors, 60 elsewhere) and follows it to another display; past that rate vsync would discard the frames. A lower cap saves power during floods and animations. The runtime sends pane output to this window at the same interval. A reload applies it at once. |
| `copy_on_select` | `false` on macOS, `true` elsewhere | Letting go of a selection made with the pointer copies it to the clipboard, as X11 terminals do. Either way the platform's copy key (Command+C, or Control+Shift+C) copies it. |
| `chrome.scale` | `1` | Multiplies the native chrome text sizes; `0.5..2`, decimals allowed. The chrome derives three sizes from `font.size` times the display scale: title and body ×0.87, small ×0.73, rounded to device pixels and never below 6. The bands (top navigation 42, status bar 26, pane header 22 logical pixels) do not scale with it, so the body size is capped at the largest whose line box fits the pane header: at `font.size = 15` the body stops growing at 16 px (scale ≈ 1.3) while title and small keep growing, reaching 26 and 22 px at scale 2. The terminal grid and the PTY size never change with it; a reload applies it without rebuilding the atlas. |

`gui.opacity` sets the background alpha of each surface, `0..1`. An override
is the final alpha: `window.background_opacity` neither multiplies nor caps it.
A surface without an override uses `window.background_opacity`.
Text, icons, controls, modals and explicit application colors keep their own
opacity.

```lua
gui = {
  window = { background_opacity = 0.95 },
  opacity = { sidebar = 0.6, topbar = 0.6, bottombar = 0.6, workspace = 0.5, pane = 1 },
}
```

| Surface | Covers |
| --- | --- |
| `sidebar` | The native sidebar band. |
| `topbar` | The top navigation band. |
| `bottombar` | The status bar. |
| `workspace` | The workbench behind and between panes. |
| `pane` | Terminal panes and their headers. |

Padding is applied once at the display scale, then rounded to physical pixels.
It belongs to the window, outside the terminal grid; PTY pixel sizes contain
only complete cells. Insets shrink when necessary to leave room for at least
one cell. Changing padding can change `stty size` without changing the font.
While the sidebar is visible its band and gap replace the left inset; the
right inset stays `padding.x`.

macOS adjusts the WindowServer blur radius through the same optional private
API used by Ghostty. If the API is unavailable or rejects the request, Telar
reports it once and falls back to `NSVisualEffectView` with a system-controlled
intensity. This effect blurs the content behind the window, keeping terminal
text sharp. On Wayland, blur uses `ext-background-effect-v1` when the compositor
advertises blur capability; the protocol exposes no radius setting.
An unsupported compositor keeps transparency and reports the missing blur
capability once on stderr. A Vulkan surface without premultiplied-alpha support
falls back to an opaque background with a diagnostic. See
[Ghostty's blur reference](https://ghostty.org/docs/config/reference#background-blur)
for the same platform distinction.

Titlebar changes apply on reload. macOS preserves the outer window rectangle
and keyboard focus, and measures the terminal again when the content area
changes. A preference changed during a fullscreen transition takes effect
after returning to a normal window. Wayland uses `xdg-decoration`; without
that protocol, Telar does not draw its own titlebar.

`theme.terminal` requires explicit RGB values; `"default"` has no exterior
terminal to refer to here. Child truecolor and OSC palette/default-color overrides still
work. The runtime receives the geometry owner's default foreground, background
and ANSI palette so OSC 4/10/11 queries agree with that host; OSC 104/110/111
restores those defaults. Another connection retains its own GUI preferences.

Font resolution uses CoreText on macOS and Fontconfig on Linux at startup and
when a reload changes font settings. An unavailable explicitly named family is
an error. `config check` validates the schema without requiring that font on
the checking machine.
With `font.thicken = true` and `font.hinting = "native"`, macOS rasterizes the
selected face through CoreText and CoreGraphics into the existing glyph atlas. FreeType still supplies metrics
and HarfBuzz shaping, so toggling optical weight preserves the grid and PTY size.
Bold and italic use the existing synthesized variants. A grapheme the
configured font lacks falls back to the embedded JetBrains Mono and Nerd
Symbols faces, then to an installed system font found automatically through
CoreText or Fontconfig (monospace preferred, at most eight such faces per
window, fitted to the cell); nothing configures this. Fallback is monochrome:
color emoji faces are never selected, so a grapheme only they cover keeps the
face's replacement glyph. Separate style families, fallback family lists,
OpenType feature configuration, color emoji and zoom shortcuts are not part of
this increment. Chrome can derive proportional sizes from `GuiFont.scaledSize`.

The cursor follows the VT's visibility and DECSCUSR requests, including changes
an editor emits when entering insert mode. It shows a steady hollow outline
when the native window loses focus. Input, cursor changes and focus restart the
visible phase. Cursor colors currently come from Lua; application OSC 12 cursor
color overrides are not projected to the GUI yet.

The GUI reloads a loaded configuration automatically. Save the Lua file or one
of its imported modules; the shared watcher checks for changes every second.
Profiles overlay only the fields they specify, and reload keeps the profile
selected at launch. Saving by atomic file replacement also works.

Lua validation and font preparation run off the window thread. A complete
replacement becomes active once the previous GPU frame releases its resources.
Font geometry, padding and sidebar width changes update the terminal grid and PTY size. Optical
weight changes replace the macOS atlas without resizing the PTY. An inactive
strength change, or either optical weight setting on Linux, preserves the atlas. Window effects,
theme and cursor changes
reuse the existing glyph atlas. Input and receipt ACKs continue during loading.
Invalid Lua, a missing font or invalid metrics leave the previous generation
active and report a diagnostic on stderr. Correct the file and save again to
retry. `--no-config` disables watching; a window started without a loaded config
must be reopened with one before automatic reload is available.

The selected options were informed by [Ghostty's configuration
reference](https://ghostty.org/docs/config/reference); Telar does not load
Ghostty configuration files.

## Agents

`runtime.agents` is an array of agent manifests. A manifest is everything
Telar knows about one coding agent without code: how to recognize it, how to
show it, and which client capability it supports. Telar ships manifests for
`claude`, `codex`, `pi`, `cursor`, `opencode` and `antigravity`. Naming one of them extends or overrides the
shipped manifest; any other name creates a new agent that the sidebar, the
`telar agent` command, notifications and the image shelf treat exactly like a
built-in one. Up to 26 agents can be configured besides the built-in ones,
32 in all.

A manifest past a limit keeps what fits and the rest of the configuration
loads: a 28th new agent, list entries past a list's room and entries longer
than their bound are left out, and each limit reached is reported with the
limit notice (`agent_manifest.max_custom_agents`, `agent_manifest.max_phrases`,
`agent_manifest.max_phrase_bytes`, `agent_manifest.max_paths`,
`agent_manifest.max_path_bytes`, `agent_manifest.max_command_tools`) and
listed by `telar diagnostics limits`. Configured entries extend a built-in
list, and every built-in list leaves at least half its room free.

```lua
runtime = {
  agents = {
    {
      -- Required. Lowercase letters, digits, "-", "_" or ".", 1..32 bytes.
      -- It is the machine name shown by `telar agent` and the `provider_name`
      -- clients receive.
      name = "gemini",

      -- Presentation (all optional).
      display_name = "Gemini CLI",        -- sidebar label; defaults to name (max 32 bytes)
      placeholder = "New Gemini chat",    -- title before the agent has one;
                                          -- defaults to "New <display_name> session"
      icon = "G",                         -- one glyph, exactly one cell wide;
                                          -- built-ins use Telar's artwork when unset

      -- Identity: how the foreground process is recognized (optional, max 8 each,
      -- max 128 bytes each).
      process_names = { "gemini" },                 -- executable basenames, launcher
                                                    -- suffixes (.exe/.cmd/.bat/.js) ignored
      process_paths = { "/@google/gemini-cli/" },   -- entry-point path fragments for
                                                    -- interpreter launches (node, python)

      -- Screen phrases: case-insensitive substrings of the pane's visible
      -- screen, not of its byte stream (optional, max 16 each, max 64 bytes each).
      brand = { "gemini" },          -- attributes a generic working/blocked phrase to this agent
      identity = { "gemini cli" },   -- confirms identity on screen without proving readiness
      working = { "esc to cancel" },
      blocked = { "allow this tool?" },
      ready_prompt = { "type your message" },  -- proves the agent is idle; an agent that
                                               -- declares this is exempt from the generic
                                               -- prompt-glyph scan

      -- Shell tools reported by this agent's native hooks (optional, max 8).
      -- Both values are 1..64 and 1..32 bytes respectively.
      command_tools = {
        { tool = "Bash", field = "command" },
      },

      -- Client capability (optional). How the agent's prompt identifies pasted
      -- images; "none" (default for new agents) hides the image shelf.
      attachments = "ordered",       -- "none" | "ordered" | "stable_number" | "pasted_path"
    },
  },
}
```

`attachments` selects the marker scheme: `ordered` renumbers `[Image #N]`
markers after a deletion (Codex), `stable_number` keeps numbers stable (Claude
Code) and `pasted_path` inserts a temporary file path (Pi). The shipped
defaults are `stable_number` for `claude`, `ordered` for `codex` and
`pasted_path` for `pi`. An agent on another machine is given the image's path
instead of reading the clipboard; see
[Paste images into an agent there](remote.md#paste-images-into-an-agent-there).

`command_tools` maps a hook's exact tool name to the string field that contains
the shell command in `tool_input`. It lets a custom harness participate in
native command history without adding provider-specific code. Entries with a
missing mapping, a non-string field or a subagent id are ignored. The shipped
manifests map Claude Code `Bash.command`, Codex `Bash.command` plus the legacy
`exec_command.cmd` and `shell.command` names, and Pi `bash.command`.

An activity card shows an agent's plan from the plan tools its hooks report.
Claude Code keeps those tools (`TaskCreate`, `TaskUpdate`) off for its newest
models, so every pane starts with `CLAUDE_CODE_ENABLE_TODO_TOOLS=1` unless the
environment already sets it. `runtime.agent_plans = false` leaves the variable
alone; the change reaches panes opened after the runtime restarts.

Overriding a built-in keeps its provider index, artwork and code-level
capabilities; only the listed fields change. For example, relabel Claude Code
and add a working phrase:

```lua
agents = {
  { name = "claude", display_name = "Claude", working = { "brewing" } },
}
```

Three things stay in code and are not configurable, because each needs an
agent-specific program rather than data:

- **Session resume.** Only `claude`, `codex`, `pi`, `cursor`, `opencode` and `antigravity` are resumed from a
  checkpoint. A configured agent restores as
  a plain shell.
- **Lifecycle hooks.** `telar integration <agent>` and `telar hook <agent>`
  know the hook formats of the six built-ins (`src/cli/commands/hooks/`).

Diagnostics name the entry and the field, for example
`config.runtime.agents[2].icon must be exactly one cell wide`.

## Bars

To draw the bars, the tabs, the pane headers or the activity cards with your
own Lua, see [Mods](mods.md); `client.components` names those slots.

`client.bars` declares three bottom slots, a `top.right` slot and the sidebar
footer row. The shared configuration requires exactly one `telar.bar.tabs()`
source in `bottom`.

The native app's top bar holds the machine and its workspaces, with the
`top.right` slot at its right end. The bottom bar holds `bottom.left`,
`bottom.center` and `bottom.right` in their order and alignment; the slot with
`telar.bar.tabs()` draws the tabs of the workspace in front, with the new-tab
button beside them, and takes the room the other slots leave. The TLS badge
has priority over every component and remains visible while interception is
active or Telar's system trust is installed.

A bar is built from components that Telar draws itself: the configuration says
what to show and Telar decides how it looks, so a bar follows the theme, the
chrome's type sizes and spacing. [`docs/examples/bar`](examples/bar/config.lua) recreates a clock, host
metrics and agent quotas with detail panels from any data source.

```lua
local telar = require("telar")
local ui = telar.ui

bars = {
  bottom = {
    left = telar.bar.static({
      ui.clock("%H:%M"),
      ui.metrics({ "battery", "cpu", "memory" }),
    }),
    center = telar.bar.tabs(),
    right = telar.bar.command({
      command = { "my-quota", "--json" },
      every_ms = 60000,
      render = function(ctx)
        local quota = telar.json.decode(ctx.output)
        return ui.group({
          mark = "claude",
          on_click = telar.action.open_panel("claude"),
          tooltip = { ui.meter_row({ label = "This week", value = quota.week / 100 }) },
          ui.meter({ label = "5h", value = quota.session / 100 }),
          ui.meter({ label = "7d", value = quota.week / 100, tone = quota.week >= 80 and "danger" or "neutral" }),
        })
      end,
    }),
  },
}
```

When `client.bars` is absent, the tabs are in `bottom.left` and the metrics in
`top.right`. If `bottom` is present, omitted positions are empty, `top.right`
too unless `top` is declared, and one declared bottom position still has to
contain the tabs.

`sidebar_footer` remains accepted for compatibility, with at most three sources
and no `telar.bar.tabs()`. The window does not display these slots.
Place metrics and other visible components in `bottom` instead.
Prefix and copy mode replace the native bottom components with the mode chip and
key hints beside the tabs, preserving the tabs, TLS and top navigation.

Each position accepts one source:

- `telar.bar.tabs()` renders the built-in tabs and is valid only once in the
  bottom bar.
- `telar.bar.metrics()` renders the runtime's battery, CPU and memory as one
  system summary, the same as `telar.bar.static(telar.ui.metrics())`.
- `telar.bar.machines()` renders a chip per machine the window holds, with
  its link state, attention and latest CPU sample, and nothing while the
  window holds only this machine.
  `telar.bar.metrics()` reports the machine the window shows.
- `telar.bar.static(content)` parses fixed content when the configuration is
  loaded.
- `telar.bar.dynamic({ every_ms, render })` calls `render` on a client-owned
  tick.
- `telar.bar.command({ command, every_ms, timeout_ms, render })` runs an argv
  array outside the client loop. `render` is optional; without it, trimmed
  stdout becomes plain content.

### Components

Content may be `nil`, a string, one component, a legacy segment table, or a
list of any of them; nested lists are flattened. Every `telar.ui` constructor
takes a table of fields; the ones marked below also take their main field
alone, as in `ui.clock("%H:%M")`.

| Component | Fields |
| --- | --- |
| `ui.label` | `text` (shorthand), `tone`, and the segment style fields below |
| `ui.icon` | `name` (shorthand), a built-in icon, or `glyph`, one grapheme of at most 16 bytes; `tone` |
| `ui.mark` | `name` (shorthand): `claude`, `codex`, `pi` or `telar`, drawn from Telar's own artwork |
| `ui.meter` | `value` 0..1, `label`, `text` (shown instead of the percentage), `marker` 0..1, `tone`; in a bar it draws a ring before its label |
| `ui.sparkline` | `values`, non-negative numbers, of which the last 120 are kept; `max` (their largest by default); `tone` |
| `ui.badge` | `text` (shorthand), `tone` |
| `ui.clock` | `format` (shorthand, default `%H:%M`), `tone` |
| `ui.metric` | `name` (shorthand): `cpu`, `memory` or `battery` |
| `ui.metrics(names, options)` | a summary group of metrics, `{ "battery", "cpu", "memory" }` by default; `options.summary` renames it, `false` lists the metrics one by one |
| `ui.group` | children in its list part, `mark` or `icon`, `tooltip`, `on_click`, `url`, `summary` |

Every component also accepts `priority`, 0 to 100. Components default to 50
and a group's children inherit the group's priority.

`tone` is one of `neutral`, `muted`, `accent`, `success`, `warning` and
`danger`, and each adapter maps it to the theme's palette. Neutral components
use plain text and quiet shapes; colour is kept for attention.

`ui.clock` formats Telar's local time with `%H %M %S %I %p %d %e %m %y %Y %a
%A %b %B %%`; other bytes are copied. It needs no `every_ms`: the client
repaints on the next minute, or second when the format shows seconds, and only
while a clock is configured. `ui.metric` reads the runtime's latest sample; the
CPU metric turns `warning` at 90% and `danger` at 98%, memory at 85% and 95%
of the total, the battery at 20% and 10%. A CPU or memory peak must last three
samples before it raises a level, and a level clears only once the value is 5
points past its threshold. A host without a battery omits it.

A group with `summary`, a name such as `"system"`, shows one indicator for its
metrics and meters instead of each of them: a ring with an arc per entry, in
order clockwise from the top, each in its entry's state. While every entry is
below its threshold the indicator shows the name; otherwise it shows the worst
entry and its value, ties going to the earlier one, and `+N` for the others in
`warning` or `danger`. Hovering or clicking it lists every entry. A meter's
`tone` is its state, so a script can add arcs of its own:

```lua
local system = ui.metrics({ "battery", "cpu", "memory" })
system[#system + 1] = ui.meter({ label = "gpu", value = gpu / 100, tone = gpu >= 90 and "warning" or "neutral" })
```

A group draws its mark or icon and its children with even spacing. In a bar, a
group with `on_click` or `url` gets an outline, tinted yellow or red while one
of its components is in `warning` or `danger`; groups without one stay plain
text. `tooltip` is a string or a
list of components, which may also use the panel blocks `heading`, `text`,
`meter_row`, `kv` and `divider`. The native app shows it above the group while
the pointer rests on it. `on_click` is a `telar.action` value run when the
group is clicked; `url`, an `http` or `https` address, is opened in the
browser instead. Only groups take a tooltip or a click, so wrap a single
component in `ui.group` to give it one.

When the bottom bar is narrower than its components, Telar reduces the
component with the lowest priority one step at a time, the later one on ties:
a meter first drops its ring, a summary disappears whole, any other component disappears, and a group
disappears once none of its children is visible. A `warning` tone adds 20 to a
component's priority while the bar is fitted and `danger` adds 40, so a
component asking for attention is the last to go. Top-level components that
did not fit are counted in a `+N` chip; clicking it lists them in a panel.

Legacy segment tables remain accepted as labels, and icons without text as
icons:

```lua
{
  text = " 74%",
  icon = "battery-three-quarters",
  fg = "green",
  bg = "panel-bg",
  bold = true,
  italic = false,
  faint = false,
  underline = false,
  strikethrough = false,
}
```

`fg` and `bg` accept a theme palette role, `"default"`, `"#RRGGBB"`, or an
indexed terminal color from 0 through 255. Palette roles are `accent`,
`panel-bg`, `surface0`, `surface1`, `surface-dim`, `overlay0`, `overlay1`,
`text`, `subtext0`, `mauve`, `green`, `yellow`, `red`, `blue`, `teal`, and
`peach`. Names are case-insensitive and hyphens may replace underscores.

The icon names are `sidebar-collapse`, `sidebar-expand`, `workspace-menu`,
`proxy-active`, `cpu`, `memory`, `battery-empty`, `battery-quarter`,
`battery-half`, `battery-three-quarters`, `battery-full`, `provider-unknown`,
`provider-claude`, `provider-codex`, `provider-pi`, `app-terminal`,
`app-editor`, `app-git`, `agent-unknown`, `agent-working-0` through
`agent-working-3`, `agent-blocked`, `agent-ready`, `agent-done`,
`agent-failed`, `close`, `pane-fullscreen` and `telar-mark`. They follow the
configured Unicode or graphical icon theme.

A slot holds at most 64 components, 4096 bytes of text, 256 sparkline samples
and 32 actions, enough to open every panel and pick a configuration holds.
Text is UTF-8 without control characters. A render that returns more keeps
its highest-priority components that fit, each with its group, in their
order; the rest are left out and the limit notice names each bound passed
(`bars.max_bar_nodes`, `bars.max_bar_text_bytes`, `bars.max_bar_actions`,
`bars.max_samples`).

### Panels

`client.panels` names the panels a bar can open. A panel appears above the
component that opened it, closes on Escape, on a click outside it or on a
second click on its component, and renders its content only while it is open.

```lua
panels = {
  claude = telar.panel({
    title = "Claude usage",
    mark = "claude",
    width = 460,
    command = { "my-quota", "--json" },
    every_ms = 30000,
    render = function(ctx)
      local quota = telar.json.decode(ctx.output)
      return {
        ui.heading("On track"),
        ui.meter_row({ label = "Current session", detail = "Resets at 13:20", value = quota.session / 100, marker = 0.7 }),
        ui.actions({
          ui.button({ text = "Open in browser", url = "https://example.com/usage" }),
        }),
      }
    end,
  }),
}
```

`telar.panel` accepts `title`, `mark` or `icon`, `width` in logical pixels
(240 to 720, default 420), and either `command`, `timeout_ms` and `render`,
like `telar.bar.command`, or `render` alone, like `telar.bar.dynamic`. Without
`every_ms` a panel renders once each time it opens and on
`telar.action.refresh_panel()`. Panel names are 1 to 32 letters, digits, `-`
or `_`, and titles at most 128 bytes (a longer title is cut at a character).
A configuration holds at most 16 panels: past that it keeps the first 16 by
name, reports `panels.max_panels`, and an action naming one left out does
nothing.

A panel's content is any list of components plus these blocks:

| Block | Fields |
| --- | --- |
| `ui.heading` | `text` (shorthand), wrapped to three lines |
| `ui.text` | `text` (shorthand), `tone`, wrapped to three lines |
| `ui.meter_row` | `label`, `detail`, `value` 0..1, `marker` 0..1, `tone` |
| `ui.kv` | `key`, `value`, `tone` |
| `ui.callout` | `icon`, `text`, `detail`, one `button`, `tone` (any but `neutral` and `muted` tints the card and its title) |
| `ui.actions` | buttons in its list part, right aligned |
| `ui.button` | `text`, `action` or `url` (a link: unframed, with an arrow), `primary` |
| `ui.divider` | none |

A panel holds at most 128 components, 16 KiB of text, 1024 sparkline samples
and 32 actions; a render that returns more keeps what fits by priority, like
a bar slot, and reports the `panels.*` limits. Its header shows the title and
refresh and close controls. Its footer says how long ago the last successful
render was and holds the content's last block when that block is `ui.actions`.
A meter row shows its label and value on one line, the bar under them and its
detail and `marker` (as "pace") under the bar. A failed render keeps the last
content and says so.

`telar.action.open_panel("name")` opens or closes a panel from a key binding
too; it appears above the bar component that opens the same panel.
`telar.action.close_panel()` and `telar.action.refresh_panel()` complete the
set. These actions are for configuration; plugin effects cannot return them.

### Picks

`client.picks` names lists a bar component or a key binding opens in the
command palette. The person filters the options by typing, chooses one with
Enter or a click, and Telar runs the pick's `on_select` command with the chosen
value, then reruns the bar sources and the open panel so they show the change.

```lua
picks = {
  thinking = telar.pick({
    title = "Thinking level",
    items = { "off", "minimal", "low", "medium", "high", "xhigh", "max" },
    on_select = { "my-agent-config", "thinking", "{}" },
  }),
},
bars = { bottom = {
  right = telar.bar.static(ui.group({ on_click = telar.action.pick("thinking"), ui.label("thinking") })),
  -- ...
} },
```

`telar.pick` accepts:

| Field | Meaning |
| --- | --- |
| `title` | shown in the palette; the pick's name by default |
| `items` | a list of options, or with `command` a function from the render context to that list |
| `command` | an argv that prints the options, one per nonempty line unless `items` parses its output |
| `on_select` | the argv to run with the choice; each argument that is exactly `"{}"` becomes the chosen value |
| `timeout_ms` | 100 to 60000, default 2000: how long `command` and `on_select` may each run, start to exit; picks run apart from the bar worker, so a slow one delays no bar |
| `refresh` | rerun the bar sources after `on_select` succeeds; `true` by default |

An option is a string, or a table with a `label` to show and search, a
`value` for `on_select` (the label by default) and a `detail` shown muted
beside the label and searched too. A list holds at most 4096 options and
256 KiB of text; labels and details are at most 128 bytes and values 512, all
printable UTF-8 on one line, and a value may also hold tabs. A list past
these keeps what fits: a longer label or detail is cut at a character, an
option whose value is longer is left out (a value is one argument, never
cut), options past the count or the text are left out, and the limit notice
names each `picks.*` limit passed. An `items`
function needs a `command`: it receives the context of
[a render callback](#dynamic-context), with the command's output in
`ctx.output`, and returns the list. A written `items` list is checked when
the configuration loads. Without `items`, each nonempty line of the output,
trimmed, is an option whose value is the line as printed; its label shows
tabs as spaces and is cut at a character past 128 bytes.

Pick item tables may also set `selected = true` to mark the current value,
and `swatch = { "#181616", "#8ba4b0", "#8a9a7b" }` to show a background
and two sample colors in native pickers. The three colors must be `#RRGGBB`.
These optional fields only affect presentation; selection still passes
`value` to `on_select`. Existing string and label/value/detail options keep
their behavior. Lists without this metadata use a plain text row.

The list command runs when the pick opens, outside the client loop; the palette
shows "Loading…" until its options arrive. A command that fails, runs past its
timeout or prints control characters leaves the palette open with the reason.
A command that prints more than 256 KiB keeps its first whole lines and
reports `picks.max_pick_output_bytes`; what it prints on stderr past 4 KiB is
dropped. Opening another prompt closes the list, and options that
arrive after that are dropped.

`on_select` runs as an argv without a shell. Telar replaces only whole
arguments equal to `"{}"`, never text inside another argument and never the
program, so the chosen value is always exactly one argument, whatever
characters it holds. At least one `"{}"` must follow the program. When a
helper runs through `/bin/sh -c`, pass the value as a positional parameter
(`"$1"`) as the example below does; never build a script string from it. A
value may start with `-`, so helpers that take options should end them with
`--`. The command's output and errors go to `/dev/null`, so however much it
prints, a zero exit status is a success; a nonzero status, a signal or a
timeout shows a client diagnostic. A second choice while one still runs is
refused. Pick names follow the panel rules, and a configuration holds at most
16 picks, keeping the first 16 by name like panels. `telar.action.pick("name")` opens a pick from a binding as well;
plugin effects cannot return it.

#### Example: Pi's default provider, model and thinking level

Pi reads `defaultProvider`, `defaultModel` and `defaultThinkingLevel` from
`~/.pi/agent/settings.json` when it starts, so writing them there changes what
`pi` starts with in every pane. This helper, saved as
`~/.config/telar/bin/pi-defaults` and made executable, writes one of them,
keeps the rest of the file and replaces it atomically. It keeps the file's
permissions but not its extended attributes:

```python
#!/usr/bin/env python3
"""Sets Pi's default provider, model or thinking level.

Usage: pi-defaults provider|model|thinking VALUE

A model written as provider/model sets both keys. The rest of
~/.pi/agent/settings.json is kept, and the file is replaced atomically with
its permissions; a symbolic link is followed and its target replaced.
"""
import json, os, sys, tempfile

KEYS = {"provider": "defaultProvider", "model": "defaultModel", "thinking": "defaultThinkingLevel"}
LEVELS = {"off", "minimal", "low", "medium", "high", "xhigh", "max"}

if len(sys.argv) != 3 or sys.argv[1] not in KEYS:
    sys.exit("usage: pi-defaults provider|model|thinking VALUE")
field, value = sys.argv[1], sys.argv[2]
if field == "thinking" and value not in LEVELS:
    sys.exit(f"unknown thinking level: {value}")

path = os.path.realpath(os.path.expanduser("~/.pi/agent/settings.json"))
try:
    with open(path) as source:
        settings = json.load(source)
        mode = os.fstat(source.fileno()).st_mode & 0o7777
except FileNotFoundError:
    settings, mode = {}, 0o600
if not isinstance(settings, dict):
    sys.exit(f"{path} does not hold a JSON object")

if field == "model" and "/" in value:
    settings["defaultProvider"], value = value.split("/", 1)
settings[KEYS[field]] = value

directory = os.path.dirname(path)
os.makedirs(directory, exist_ok=True)
descriptor, temporary = tempfile.mkstemp(dir=directory, prefix=".settings.")
try:
    with os.fdopen(descriptor, "w") as target:
        os.fchmod(target.fileno(), mode)
        json.dump(settings, target, indent=2)
        target.write("\n")
        target.flush()
        os.fsync(target.fileno())
    os.replace(temporary, path)
except BaseException:
    os.unlink(temporary)
    raise

folder = os.open(directory, os.O_RDONLY)
try:
    os.fsync(folder)
finally:
    os.close(folder)
```

The configuration lists providers and models from `pi --list-models`, whose
first line is a header and whose first two columns are the provider and the
model, and the thinking levels from a fixed list. The helper is reached
through `/bin/sh` only to expand `$HOME`; the choice arrives as `"$2"`, a
positional parameter, never as script text:

```lua
local telar = require("telar")
local ui = telar.ui

local function pi_defaults(key)
  return {
    "/bin/sh", "-c", 'exec "$HOME/.config/telar/bin/pi-defaults" "$1" "$2"',
    "pi-defaults", key, "{}",
  }
end

-- `pi --list-models` rows: provider, model, then sizes and capabilities.
local function pi_models(ctx)
  local options = {}
  for provider, model in ctx.output:gmatch("\n(%S+)%s+(%S+)") do
    options[#options + 1] = { label = model, detail = provider, value = provider .. "/" .. model }
  end
  return options
end

local function pi_providers(ctx)
  local options, seen = {}, {}
  for provider in ctx.output:gmatch("\n(%S+)") do
    if not seen[provider] then
      seen[provider] = true
      options[#options + 1] = provider
    end
  end
  return options
end

return telar.config({
  api_version = 2,
  client = {
    picks = {
      pi_provider = telar.pick({
        title = "Pi provider",
        command = { "pi", "--list-models" },
        timeout_ms = 5000,
        items = pi_providers,
        on_select = pi_defaults("provider"),
      }),
      pi_model = telar.pick({
        title = "Pi model",
        command = { "pi", "--list-models" },
        timeout_ms = 5000,
        items = pi_models,
        on_select = pi_defaults("model"),
      }),
      pi_thinking = telar.pick({
        title = "Pi thinking level",
        items = { "off", "minimal", "low", "medium", "high", "xhigh", "max" },
        on_select = pi_defaults("thinking"),
      }),
    },
    bars = { bottom = {
      left = telar.bar.tabs(),
      right = telar.bar.command({
        command = { "/bin/sh", "-c", 'cat "$HOME/.pi/agent/settings.json" 2>/dev/null || echo "{}"' },
        every_ms = 30000,
        render = function(ctx)
          local ok, pi = pcall(telar.json.decode, ctx.output)
          pi = ok and pi or {}
          return {
            ui.group({ mark = "pi", on_click = telar.action.pick("pi_provider"), ui.label(pi.defaultProvider or "provider") }),
            ui.group({ on_click = telar.action.pick("pi_model"), ui.label(pi.defaultModel or "model") }),
            ui.group({ on_click = telar.action.pick("pi_thinking"), ui.label({ text = pi.defaultThinkingLevel or "medium", tone = "muted" }) }),
          }
        end,
      }),
    } },
  },
})
```

Choosing a model writes both keys, since its value is `provider/model`. Telar
runs `pi` with the window's `PATH`; write its absolute path, such as
`/opt/homebrew/bin/pi`, when the window does not find it. The same shape
serves any agent that reads its defaults from a file.

### Dynamic context

A dynamic, command or panel render callback receives one immutable table. Tab
indices are one-based in Lua.

```lua
{
  sidebar_visible = true,
  tab_count = 3,
  active_tab_index = 2,
  pane_count = 4,
  focused_pane_id = 19,
  time = {
    unix_seconds = 1788278709,
    year = 2026, month = 9, day = 1,
    hour = 13, minute = 5, second = 9,
    weekday = 2, -- Sunday is 0
  },
  metrics = {
    available = true,
    cpu_percent = 38,
    memory_used_decigib = 123,
    battery_percent = 61, -- absent on hosts without a battery
  },
  output = "74%", -- present only in a command render callback
}
```

`telar.json.decode(text)` turns a JSON document of at most 1 MiB into Lua
tables, with `null` as `nil`, and raises a Lua error for invalid JSON. It is
pure: it reads no file and opens no connection.

`every_ms` defaults to 1000 and must be between 100 and 3,600,000. Each source
owns one deadline. If a client is delayed, expired ticks collapse into one
evaluation instead of replaying every missed value. Lua evaluation keeps the
same instruction, memory and wall-time containment as other client
callbacks. A failure leaves the last valid content in place and publishes a
bounded client diagnostic.

Commands contain 1 to 32 arguments and at most 4096 argument bytes. Telar
executes the argv directly, without a shell, and inherits the client's process
environment and working directory. `timeout_ms` defaults to 2000 and must be
between 100 and 10000, since bar and panel commands share one worker and a
slow one delays the others; it bounds the whole run, from start to exit,
however the command prints. A command runs in its own process group: one that exits
in time may leave background work running, while one that passes its
timeout is stopped with its group, TERM first and KILL 200 ms later. Output passed to a `render` callback may hold several
lines, up to 64 KiB of UTF-8 without control characters other than tab and
newline, so a helper can print JSON. Without `render`, stdout must be one
display line of at most 512 bytes. Output past its bound keeps its first
whole lines (its first 512 bytes, cut at a character, for one line), is
stopped there rather than left printing until its timeout, and reports
`bars.max_command_output_bytes` or `bars.max_text_bytes`. Stderr
past 4096 bytes is dropped and never fails the command. Bar and
panel commands share one worker, and another elapsed tick records only one
pending rerun. Reloading the configuration discards a completion from the
previous generation.

The helper owns any credentials and network access it needs. Telar receives
only its bounded stdout.

## Bindings

In GUI pickers and the command palette, `Ctrl+J` and `Ctrl+K` move down and up
through results. `Ctrl+H` goes back or closes the picker, like Escape;
`Ctrl+L` chooses the current result, like Enter. Holding J or K repeats
navigation; H and L act once per press. Arrow keys and text editing remain
available, and these shortcuts do not change ordinary name forms.

Key chords accept `ctrl`, `alt`, `shift` and `super`. `cmd` and `command`
are aliases for `super`, the Command key on macOS. Super bindings are GUI
shortcuts; unbound Super chords are not sent to the shell. Native text-editing
and clipboard shortcuts retain priority. For example, open the palette with ⌘P:

```lua
telar.bind_global({ "cmd+p" }, "palette"),
```

`palette` searches everything; `goto-picker` opens the same palette with `@`
typed, which narrows it to contexts, tabs and agents.

Some combinations are rejected by the key parser. In particular,
`ctrl+shift+b` produces `UnrepresentableKey`; use a supported alternative such
as `ctrl+alt+b`. Shift with arrow keys is supported. Validate a new chord with
`telar config check` before relying on it.

`client.prefix` is one key chord and defaults to `"ctrl+b"`. `telar.bind` and
`telar.bind_expr` prepend it to their `keys`, so `{ "s" }` matches
`prefix`, then `s`. Changing the prefix also changes the compiled default
keymap and prefixed bindings inherited by a profile. Pressing the prefix enters
a persistent client mode: it waits without a deadline for the next key. A valid
suffix runs its action, an invalid suffix is consumed, and Escape cancels the
mode. The bottom bar shows a bounded set of useful bindings from the effective
keymap while the mode is active.

Use `telar.bind_global` and `telar.bind_expr_global` for sequences that must not
use the prefix. A prefixed binding accepts one to four suffix keys. A global
binding accepts one to five keys. `client.keybindings` extends the default
keymap. A configured binding replaces every conflicting default. A conflict is
the same key sequence, or a sequence that is a prefix of the other, since the
keymap refuses ambiguous prefixes. Defaults free of conflicts remain active.
The keymap holds 256 bindings: past that it keeps the first configured ones,
then the defaults that fit, and reports `config.max_bindings`; the window
always starts. `telar.action.command_tab({ command = argv, label = text })`
takes an argv of up to 32 arguments and 4096 bytes, like a bar command, and a
label of at most 32 bytes. The commands a configuration's bindings and
static components open share 80 KiB (768 of them); a binding whose command
passes one of these is left out and its limit reported, and a command is
never cut. What renders and callbacks return shares at least 64 KiB of
recent rows, cleared only between renders: a render whose buttons do not
fit keeps its first ones and leaves out the rest, reporting
`config.recent_command_tab_bytes`. The next render, of whichever bar or
panel comes next, starts with the recent rows cleared, so buttons other
surfaces showed may name cleared rows: such a button says so when clicked
and renders the bars again.
`telar config check` compiles the merged keymap and reports conflicts between
configured bindings. `client.input.sequence_timeout_ms` applies only to partial
global sequences; prefixed sequences do not expire.

`telar.bind` and `telar.bind_global` accept a semantic built-in action, a
constructor such as `split_pane`, `focus_pane`, `select_tab`,
`resize_pane`, `resize_sidebar`, `scroll_pane`, `select_tab_offset`, `move_tab`, or `plugin`, or a Lua callback. The
`telar.bind_expr` variants require a Lua callback. Built-in action names are
stable configuration API; Lua never emits terminal bytes or touches internal
runtime state.

`telar.action.resize_pane({ direction = ... })` accepts `"left"`, `"right"`,
`"up"`, or `"down"`. Each invocation moves the nearest matching split edge by
5%. Telar refuses a resize that would leave any pane without a content cell.
The default bindings are `prefix`, then `shift+left`, `shift+right`, `shift+up`,
or `shift+down`.

`telar.action.resize_sidebar({ direction = ... })` accepts `"left"` to narrow
the sidebar and `"right"` to widen it, 16 logical pixels per invocation. The
default bindings are `prefix`, then `alt+left` or `alt+right`. Drag the sidebar's
right edge to resize it. The native window preserves at least 20 terminal
columns beside the sidebar; when there is not enough room for the full sidebar,
it shows a narrow workspace rail if space permits. `gui.sidebar.width` sets
the preferred width in logical pixels, or `"auto"` to fit the content.
Double-click the sidebar's right edge to fit it to its content again.

`telar.action.leave_worktree()` returns from a worktree's tab to the project
workspace the worktree hangs from; outside a worktree it does nothing. The
default binding is `prefix`, then `u`.

`telar.action.scroll_pane({ direction = ... })` accepts `"up"` or `"down"` and
applies one wheel step to the focused pane without entering copy mode. The
default bindings are `prefix`, then `-` to scroll up, and `prefix`, then `=`
to scroll down. For holding a key, use a modified chord that the host reports
with physical repeat events. Add these entries to `client.keybindings`:

```lua
telar.bind_global({ "alt+up" }, telar.action.scroll_pane({ direction = "up" })),
telar.bind_global({ "alt+down" }, telar.action.scroll_pane({ direction = "down" })),
```

The first step is immediate; host auto-repeat then drives at most one step
every 100 ms. Excess repeats are discarded, not queued. Releasing the key,
another key press, pointer input, paste, configuration reload or a changed
target cancels the hold. Lua callbacks and other actions do not gain
physical-repeat execution.

A prefixed scroll binding can also repeat its final chord without re-entering
the prefix. The native window receives key press, repeat and release events
from the operating system; it does not require an outer terminal's keyboard
protocol. Telar does not start a synthetic repeat timer.

The action follows the same policy as the wheel: send an SGR wheel report when
the application tracks it, send three cursor keys at the live bottom when
alternate-screen scroll is enabled, or move the retained viewport by three
rows otherwise. The application decides how far an SGR wheel report scrolls.
The target is always Telar's focused pane, never the pane under the pointer.
Synthetic reports use the first content cell, buttons 64/65 and no modifiers;
pixel reports use that cell's center. Neither the pointer nor the terminal
cursor chooses the position, so this does not target an application's focused
internal split. Missing targets and unchanged viewport offsets have no effects.
Normal typing or paste returns a scrolled viewport to live output.

Like other native actions, invoking `scroll_pane` from copy mode first exits
copy mode and restores its entry viewport, then applies the wheel step. The
action is available to client Lua bindings and callbacks, but plugin worker
effects reject it.

Scrolled away from the live end, a pane shows how many rows are below it, the
rows of output that arrived meanwhile and a dot per command that finished; a
click glides back and follows the output again. Output that arrives while the
pane is scrolled up does not move it, and the rows it shows stay in place when
the scrollback drops its oldest rows. With `client.prompt.mode = "telar"`, the
right edge maps the whole scrollback: a segment per command, as tall as its
output and in the colour of how it ended, with the view drawn over them. A
click on a segment, or on the view over it, selects its command, a click
elsewhere glides there, and the view drags. The commands' outputs fold: the
chevron on a separator, or the [keys of a selected command](#command-blocks),
hide them behind their separator, which then says how many rows it hides;
folding keeps the row at the top where it was.

A wheel or a trackpad that moves back down to where the live end was when the
view left it follows the output again, however much arrived meanwhile.

`telar.action.copy_mode()` enters the focused pane's scrollback. Its default
binding is `prefix`, then `[`. In copy mode, the mouse wheel scrolls three rows
per notch while it is over the target pane and other mouse actions are ignored.
Outside copy mode, applications that own mouse reporting keep receiving wheel
events, and an alternate-screen application with alternate-scroll enabled
receives cursor keys instead. Normal pane input returns the viewport to the
bottom.

`telar.action.history_palette()` opens command-history search. Its default
binding is `prefix`, then `/`. Bind it with `telar.bind_global` when it should
open without the prefix.

`telar.action.next_machine()` and `telar.action.previous_machine()` switch
the whole window to the next or previous enabled machine, wrapping around.
`telar.action.machine_picker()` opens the command palette on the window's
machines, which typing `:` in the palette also does; there Enter shows a
machine, Shift+Enter enables or disables it, Ctrl+R renames it and Ctrl+D
removes it. `telar.action.add_machine()` asks for a new machine's label and
the address its gateway pairs with. Each change is written to `machines.json`. They have no
default binding, and plugins cannot run them.

`telar.action.explorer()` opens [the explorer](explorer.md) over the panes of
the tab, on the files of the window's machine, and closes it when it shows. Its
default binding is the prefix and `o`.

### Explorer keys

`client.explorer.keys` changes the keys of [the explorer](explorer.md) itself.
It has one table for each mode, `normal` and `visual`, the mode a selection is
in. Each maps a sequence of keys, in Neovim's notation, to the name of a
command, or to `false` for a sequence that should do nothing:

```lua
client = {
  explorer = {
    keys = {
      normal = { x = "cut", dd = false, ["<C-j>"] = "half_page_down" },
      visual = { x = "cut" },
    },
  },
}
```

Here `x` cuts in both modes, `dd` no longer does, and `Ctrl+j` moves half a page
down. The keys you do not name keep what they do. A sequence is written as the
explorer's help writes it: a character is itself, and the other keys are
`<CR>`, `<Esc>`, `<Tab>`, `<S-Tab>`, `<BS>`, `<Del>`, `<lt>` for `<`,
`<C-CR>`, `<D-CR>`, `<M-CR>` and `<S-CR>` for Enter with a modifier, and
`<C-x>`, `<D-x>` and `<M-x>` for a character with Control, Command and Alt. It
is at most 24 bytes, and it does not start with a digit, which a count takes.

A sequence you bind takes the place of the default ones it starts and of the
one that starts it: binding `g` leaves `gg`, `gp` and the others of `g` with
nothing to do. Two sequences of one table where one starts the other are
refused. The help (`?`), the hints under the windows and a row's menu show the
keys as you bound them, and a command left with no key shows none. A profile
changes the keys it names over the ones it inherits. A reload applies the
changes to an explorer that is open.

The commands, by what they do:

| Commands | |
| --- | --- |
| `down` `up` `top` `bottom` `half_page_down` `half_page_up` | Move the selection. |
| `collapse` `expand` `toggle_fold` `unfold` `fold` `fold_all` `unfold_all` | Fold and unfold directories. |
| `next_change` `previous_change` `next_touch` `previous_touch` | Go to the next file git or an agent changed. |
| `enter` `parent` `workspace_root` `home` | Root the window somewhere else. |
| `scope_pane` `scope_workspace` `scope_machine` `next_machine` `toggle_follow` | What the window follows, and its machine. |
| `mark` `jump_to_mark` `jump_back` `jump_forward` | Marks and the jump list. `mark` and `jump_to_mark` take the letter typed after their keys. |
| `next_lens` `previous_lens` | The lens. |
| `rename` `rename_whole` `rename_start` `rename_end` `create` `create_directory` `cut` `yank` `yank_relative` `yank_name` `paste` `undo` `write` | Change files as text. The four that rename differ in where the caret starts: on the name up to its extension, on all of it, before it, after it. |
| `split_vertical` `split_horizontal` `split_here` `next_window` `previous_window` `window_left` `window_right` `window_up` `window_down` `close_window` `only_window` `pin` | Windows. |
| `open` `open_split` `open_vertical` `open_tab` `change_directory` `split_shell` `mention` `repeat` | Hand a file to a pane. |
| `toggle_diff` `stage` `unstage` `discard` `commit` | Git. |
| `cycle_sort` `toggle_hidden` `toggle_ignored` `refresh` | What is listed. |
| `visual` `select_all` `search` `next_match` `previous_match` `command_line` `help` `quit` `escape` | Modes, and every row picked at once. |

`telar config check` refuses a name that is no command and a sequence that
cannot be typed, and says which. The keys of the other modes, as `y` and `n`
on a plan, the keys of `:` and the ones of a menu, are not changed here.

Two keys are read before the map. Command with Backspace is `<Del>`, the Delete
of a keyboard that has none. And `<M-w>`, Alt with `w`, starts the sequences
of `<C-w>` while no sequence you bound starts with it.

`telar.action.monitor()` opens the monitor over the window: the processors,
memory, disks and network of the window's machine, and every process it runs.
`telar.action.process_picker()` opens it with its filter focused. These act on
the process selected in the monitor, opening it when it is closed:
`process_terminate()`, `process_kill()`, `process_stop()` (pause),
`process_continue()`, `process_lower_priority()` (nice +5),
`process_copy_command()`, `process_focus_pane()` and
`process_review_stack()`, `process_review_files()`, `process_review_logs()`,
which split the focused pane beside one running `telar process review`. They
have no default binding, and plugins cannot run them. `telar process` and
`telar monitor` do the same from a shell.

`telar.action.theme_picker()` opens the [theme picker](#theme-picker) over the
window. It has no default binding, and plugins cannot run it.

`telar.action.review({ source = "worktree:fix-auth" })`, or `telar.action.review("main..HEAD")`,
opens that [review](editor.md#review-changes) in the editor pane of the focused tab: the
window runs `telar review SOURCE` itself. Without a source it opens the palette's list of
them, as **Review changes…** does: the worktree's uncommitted changes, each worktree telar
made that is ahead of its base, with its count, and a range typed as `A..B` or a pull request
as `pr:N`. In the palette,
`%` starts that list. It has no default binding.

`telar.action.path_picker()` opens a fuzzy finder over the files and
directories under the focused pane's directory, anchored at its cursor. Enter
pastes the chosen path relative to the pane's directory, Alt+Enter pastes it
absolute, Tab browses the selected directory and Shift+Tab its parent. Up and
Down, or Ctrl+K and Ctrl+J, move the selection; Ctrl+K and Ctrl+J move it in
every list prompt. Its default binding is `prefix`, then `f`.

In `telar` prompt mode, the integrated zsh, bash and fish shells keep drawing
their own prompt, theme included, and telar's command editor starts where the
prompt ends, on its last row. When fewer than 20 columns are left past the
prompt, the editor starts on the next row. The shell's right prompt (zsh's
`RPROMPT`) is hidden while the editor is up. Tab's choices and the searches open
under the command. When the editor needs rows past the screen's last, the
terminal moves up by that many rows instead of covering output. Scrolled away
from the prompt, the editor stays at the bottom of the pane. While a command
runs, text typed for the next command appears on a line under its output, and a
password prompt shows its dots there too. A command's separator is a chip at
the right end of its prompt's first row, with how the command ended, how long it
ran, its marks and the rows a fold hides, so the prompts stay in the scrollback;
pinned at the top of the pane it is drawn whole. A prompt segment that reads the
shell's own line, such as a vi mode indicator, shows the shell's state, not the
editor's.

With `client.prompt.shell_prompt = "hide"`, the editor replaces the shell's
prompt on the prompt's own rows instead: a row with the directory, the Git
branch and the vim mode, then the command, laid out as the separator it becomes
when it runs. The window tells the runtime so, and the shells of the panes it
opens print no prompt of their own, and neither do the shells `ssh` reaches from
them: no theme or prompt command runs for rows the editor covers. Panes already
open keep the prompt they started with, as do panes the runtime restores from a
saved session.

A command run from the editor reaches the runtime whole, which types it at the
shell's prompt and records that text in the history.

On macOS, Option follows the keyboard layout in use, as in Ghostty. On the U.S.,
ABC and U.S. International layouts it acts as Meta: Option+F sends Alt with `f`,
which readline and the editor read as a word forward. On any other layout it
types the character the layout gives the key, as Option+2 types `@` on a
Spanish one, in the editor and in the terminal. Set
`client.prompt.macos_option_as_alt = true` for Meta on every layout, or `false`
for the layout's characters on every layout. Option keys whose character is the
key itself stay Alt either way.

While the focused pane's shell waits for a command, the history search and the
path picker open under the command instead of in a dialog. The command becomes
the query: the history search starts from the whole command, and the path picker
from the plain relative word before the caret, which the chosen path replaces.
Ctrl+R opens the history search, with the newest matches first under the query.
Its inspector (Ctrl+O) still opens as a dialog. The history search lists each
command once, at its newest run that passes the filters. In it, Ctrl+R and
Ctrl+S step to older and newer matches, Ctrl+C and Ctrl+G cancel, Command+C
(Ctrl+Shift+C) copies the selected command and Command+Backspace
(Ctrl+Shift+D) deletes every run of it.

### The command editor

`client.prompt` sets telar's command editor:

```lua
client = {
  prompt = {
    mode = "telar",
    keymap = "vim",
    ghost = true,
    motion = "ease",
    max_lines = 12,
    bindings = {
      { keys = "ctrl+j", action = "submit" },
      { keys = "H", action = "line_start", mode = "normal" },
    },
  },
}
```

| Setting | Default | Meaning |
| --- | --- | --- |
| `mode` | `"classic"` | `"telar"` for telar's editor in place of the shell's prompt. |
| `shell_prompt` | `"keep"` | With `mode = "telar"`: `"keep"`, the shell draws its own prompt and the editor follows it; `"hide"`, the editor stands in for the shell's prompt. |
| `keymap` | `"emacs"` | `"emacs"`, readline's keys, or `"vim"`, which starts each command in insert mode. |
| `ghost` | `true` | Suggest the rest of a command from the history, dimmed after the caret: the newest that ran in the pane's directory, then in its workspace, then anywhere, leaving out one whose last run failed. |
| `motion` | `"spring"` | How completions and the editor's state changes move: `"spring"`, `"ease"` or `"none"`. What is typed always shows at once. |
| `max_lines` | `12` | Rows the editor grows to before it scrolls; `1..64`. |
| `up_scope` | `"global"` | How far Up reaches back: `"pane"`, the pane's own commands; `"workspace"`, then the rest of its workspace's; `"global"`, then every command. |
| `expand_aliases` | `false` | Space after a command word that names one of the shell's aliases writes what it stands for, as fish's abbreviations do; Alt+Space types a space without it. |
| `macos_option_as_alt` | the layout's | See above. |
| `bindings` | none | Up to 256 keys, each to an action: `submit`, `newline`, `cancel`, `complete`, `accept_suggestion`, `history_previous`, `history_next`, `history_search`, `line_start`, `line_end`, `char_left`, `char_right`, `word_left`, `word_right`, `delete_char`, `backspace`, `kill_line`, `kill_to_start`, `kill_word`, `kill_word_back`, `yank`, `undo`, `redo`, `transpose`, `clear_screen`, `normal_mode`, `insert_mode`. `mode = "normal"` binds the key in vim's normal mode instead of insert. A menu of choices, and a suggestion, keep the keys that act on them. |

The emacs keymap reads readline's keys: Ctrl+A and Ctrl+E, Ctrl+B and Ctrl+F,
Alt+B and Alt+F (or Escape then B or F), Ctrl+W, Ctrl+U, Ctrl+K and Alt+D kill
into the ring Ctrl+Y yanks from, Ctrl+T transposes, Ctrl+_ undoes, Alt+U,
Alt+L and Alt+C change a word's case, Alt+. writes the last argument of the
command before (again at once, of the one before that), Ctrl+V types the next
key as it is, a tab included, Ctrl+R searches the history and Ctrl+L clears the
screen. Ctrl+C drops the command as a kill, so Ctrl+Y or undo brings it back;
Ctrl+D on an empty line ends the shell. Alt+Enter or Shift+Enter inserts a line
break, and Enter on a command the shell would read more of, as an open quote,
continues it on a new line. The vim keymap adds normal and visual modes, and
Ctrl+[ is Escape in both. On macOS, Command with Left and Right goes to the
line's ends, Backspace erases to its start, Z undoes, Shift+Z redoes, A
selects the command, and C and X copy and cut the selection. A click places the
cursor.

After a command the shell did not find, the empty line suggests the one it
likely meant, a typo or two away: a command from the history, an alias, a
command the pane ran or one on the shell's `PATH`. Right or Ctrl+E takes it.

Up and Down past the first and last line walk the commands run before, the
pane's own first. With a line typed, Up walks only the commands that start with
it, as fish does: `git` then Up brings back the last `git` command. A command of
several lines being written walks every command.

Tab completes commands, paths, and what a command's spec offers. What every
choice starts with is written at once; Tab and Shift+Tab, or the arrows, move
through the rest, Enter takes the one selected, and so does Space once Tab moved
to it; Escape closes them.
Typing narrows them, ignoring case when nothing matches as typed.

For a command no spec describes, Tab also asks the pane's own shell, zsh, bash
or fish, what it would complete there, in a process apart from the pane that reads none
of your configuration. `runtime.shell_completion = false` turns this off, and
`runtime.shell_completion_rc = true` has that shell read your `.zshrc`,
`.bashrc` or `config.fish` first, which runs whatever they run. In a pane `ssh`
reached, Tab asks that host for its files and its shell's words, through the
connection the session shares, which `runtime.ssh_integration` sets up.

While a command runs, the editor takes the next one: Enter queues it to run if
the running one succeeds, and Alt+Enter sends the line to the program instead.
A key that reaches the program after the line was queued, as the Ctrl+D that
ends `cat`, keeps the line from running: it waits in the editor.

#### Command blocks

Each command the shell ran is a block: its separator, then its output. A block
is selected by a click on its separator or on its segment of the rail, by
Command+Up and Command+Down (Ctrl+Shift with the arrows elsewhere) from any
keymap, by `prefix` then `[`, which selects the last, or from vim's normal mode
by Ctrl+U, Ctrl+D, `[[` and `]]`, and `[f` and `]f` for the failed ones. Up and
Down step through the blocks while one is selected; the view moves only when
the block's separator is out of it.

A separator under the pointer, or selected, offers "copy command" and "copy
output", and the copy says what it took; "edit" and "sudo" put its command
back in the editor, as it was or with `sudo` before it, and "rerun" runs it
again. A command longer than its separator holds, or of several lines, is read
whole from the rows it was typed on and only goes to the editor, even to run
again: what a program printed over those rows since is never run unseen. Command+C (Ctrl+Shift+C) copies the
selected block's output. A block selected with the pointer or the window's
arrows lets the keys that type go to the editor, which takes them. From vim's
keys, the selected block also takes:

| Keys | |
| --- | --- |
| `Y` | Copy the output. |
| `yc`, `yy` | Copy the command, whole. |
| `v`, `V` | Select the output in copy mode, by characters or lines. |
| `/` | Search the output; Tab widens the search to the scrollback. |
| `&` | Filter the output to the lines that match, as `less` does. |
| `za`, `zc`, `zo` | Toggle, fold or unfold the output; `zM` and `zR` every block's. |
| `zt`, `zz`, `zb` | Put the block at the view's top, middle or bottom. |
| `e`, `E` | Put the command in the editor; with `sudo` before it. |
| `R` | Run the command again. |
| `m` and a letter | Mark the block with the letter, `a` to `z`; the rail and the separator show it. |
| `'` and a letter | Select the marked block, also from the editor's normal mode. |
| `` ` `` and a letter | Go back to the row the view was on when the mark was set. |
| `j`, `k` | Move the view a row. |
| `gg`, `G` | The first block; the live end. |
| Ctrl+O, Ctrl+I | Back and forth through the jumps, selecting the block each lands in. |
| Escape, `q` | Back to the editor. |

`&`, or the separator's "filter", opens a bar at the pane's top: only the lines of
the block's output the query is found in are shown, each match lit, the others
hidden as a fold hides them, and the bar counts the lines. The query can be a
regular expression (Alt+R), match case (Alt+C) or keep the lines it is not found
in (Alt+I), and Alt+Up and Alt+Down show up to 20 lines of context around each
match. A running command is filtered as it prints. Enter gives the keys back to
the terminal and keeps the filter, so `Y` and "copy output" copy only the lines
shown; Escape closes it and takes the view back to where it was. A regular
expression runs in time linear in each line, never backtracking, and has
classes, `\d` `\w` `\s`, groups, `|`, greedy and lazy quantifiers, `{m,n}`
up to 100, `^` `$` and `\b`; a query is at most 256 bytes.

A pane keeps the blocks of the commands whose rows the scrollback still holds,
up to 256. A mark follows its block as older rows drop from the scrollback, and
goes with the block when its rows do.

Copy mode accepts `h`, `j`, `k`, `l` and the arrow keys, `w`, `b`, `e`, `{`,
`}`, `0`, `^`, `$`, `g`, `G`, Page Up, Page Down, Ctrl-B, Ctrl-F, Ctrl-U, and Ctrl-D.
`/` and `?` search the scrollback forward and backward from the pane's own line,
which turns into the query at the pane's bottom instead of a dialog over the
output. Matches arrive as the query is typed, every one lit and the current one
more, with a tick each on the rail; Up and Down move between them, Enter keeps
them for `n` and `N`, and Escape goes back to where the search began. A match
takes the cursor to its first cell without selecting it, and comes to the
middle of the pane unless it is already well inside it, clear of the docked
line and the pinned separator; `y` copies the match under the cursor, and a
selection begun with `v` stretches to the next match. Begun from
a selected command, the search reads only its output, and Tab switches to the
whole scrollback.
Press `v` or Space for a character selection, `V` for a line selection, then
`y` or Enter to copy to the clipboard. Escape first clears an active selection;
a second Escape, or `q`, leaves copy mode and restores the entry viewport.
Press `o` over a textual `http://`, `https://`, or `file://` URI to open it
without leaving copy mode. A left click opens the same URI outside copy mode.
Web URIs use the operating system's default handler. Local file URIs open a
new tab with `$EDITOR` as the executable and the decoded path as its only
argument; Telar does not evaluate `$EDITOR` through a shell.
The bottom bar replaces metrics and tabs with these movement, selection, copy,
and exit hints until copy mode ends. Pressing the configured prefix temporarily
replaces them with the prefix-mode hints.

`telar.action.toggle_pane_fullscreen()` makes the focused pane occupy the whole
tab inside its own border, and the tab bar marks the tab with a fullscreen
icon. The pane keeps its header, where the fullscreen button gains one tile
per pane of the tab: a tile selects its pane and carries a dot in the color of
its agent's state, and the button leaves fullscreen. Panes that do not fit are
counted beside the tiles. In fullscreen, left/right focus selects the previous/next
pane without wrapping, and up/down focus does nothing. These rules apply to
pane-focus actions, not arrow keys forwarded to the child.

The client retains the tiled layout and its split ratios. Invoking the action
again restores that geometry and spatial navigation, keeping the last selected
pane focused. The default binding is `prefix`, then `z`. A tab with one pane
is framed like any split pane, with rounded corners, border and header, and
can also enter fullscreen. Creating another pane keeps fullscreen active and
focuses the new pane; closing back down to one pane does not exit the mode.
Toggle again to leave fullscreen.

`telar.action.toggle_workspace_list()` records a collapse preference in the
client layout (default binding `prefix`, then `w`) that the window does not
use: it shows up to three consecutive workspaces whenever
they fit, centered on the active one except at either end. Narrow windows
show the active workspace. Overflow counters show how many remain hidden and
select the nearest hidden workspace; global workspace numbers do not change.

`telar.action.notification(options)` publishes a toast through the runtime.
It accepts a required `title`, optional `body`, `level` (`info`, `success`,
`warning`, or `failure`), and `duration_ms` from 500 to 60000. At most one of
`pane_id`, `tab_id`, or `workspace_id` may be supplied; it becomes the action
performed when the toast is clicked.

```lua
telar.bind({ "n" }, function(ctx)
  return telar.action.notification({
    title = "Agent waiting",
    body = "Review its question",
    level = "warning",
    pane_id = ctx.focused_pane_id,
  })
end)
```

The runtime broadcasts the event to every connected UI client. Each client
owns its bounded toast queue, animation, dismissal, and stale-target checks.
See [`notifications.md`](notifications.md) for the CLI and plugin interfaces.

A callback receives an immutable snapshot:

```lua
telar.bind({ "s" }, function(ctx)
  -- sidebar_visible, tab_count, active_tab_index, pane_count, focused_pane_id
  if ctx.sidebar_visible then
    return telar.action.toggle_sidebar()
  end
  return {}
end)
```

It returns one action or a bounded array of actions. Telar validates the whole
batch before applying it. Callback memory, instructions, wall time, and output
are bounded. An error consumes the matched binding and appears in the client's
diagnostic banner.

`telar.bind_expr` transforms input semantically. Its callback returns one of:

- `telar.input.consume()`;
- `telar.input.forward()`;
- `telar.input.key("left")`;
- `telar.input.keys({ "left", "enter" })`;
- `telar.input.paste("text")`.

The client encodes the result for the focused pane's current cursor, keypad,
and bracketed-paste modes. Raw terminal escape sequences are not part of the
Lua API.

## Review flags

A review's flags are predicates over each changed file. A file a flag raises on comes first in
the explorer's [review lens](explorer.md#six-lenses), the files with more flags before, with a
chip for each. A flag never blocks a review, a stage or a commit. telar raises five of its own:

| Flag | Raises on |
| --- | --- |
| `test_removed` | A deleted test file, or an added line that skips or disables a test (`it.skip`, `xit`, `@pytest.mark.skip`, `#[ignore]`, `GTEST_SKIP`, `@Disabled`, `t.Skip(`...) |
| `ci` | CI configuration: `.github/workflows/`, `.gitlab-ci.yml`, `.circleci/`, `Jenkinsfile`... |
| `dependencies` | A dependency manifest or lock file (`package.json`, `Cargo.lock`, `go.mod`, `Gemfile`, `pyproject.toml`...), or a CMake file whose changed lines bring in a package |
| `mode` | A file whose mode changed, such as one made executable |
| `secret` | An added line in which telar's history redaction finds a token or a private key |

`runtime.review.flags` adds a flag, replaces one of telar's under the same name, or turns one off
with `false`. A profile's `runtime.review.flags` applies over the root's:

```lua
runtime = {
  review = {
    flags = {
      secret = false,
      migration = function(file)
        return file.path:find("^db/migrate/") ~= nil
      end,
    },
  },
},
```

A predicate gets one file and raises the flag when it returns anything but `nil` or `false`. The
file is a table of:

| Field | Value |
| --- | --- |
| `path`, `old_path` | Its path from the repository's root; `old_path` only for a rename |
| `status` | `added`, `modified`, `deleted`, `renamed` or `type_changed` |
| `group` | `code`, `tests`, `docs` or `folded` |
| `binary` | Whether git diffs it as binary |
| `old_mode`, `new_mode` | Its modes in octal, such as `100755`; `""` when it has none on that side |
| `added`, `removed` | Its added and removed lines, as strings |
| `secrets` | How many of its added lines hold a token or a private key |

A flag is named by at most 32 letters, digits, `_` or `-`, and a configuration names at most 16;
`telar config check` refuses anything else. The review evaluates the file again in a disposable
VM of its own, once for each change set it has not seen, and keeps only the names each predicate
raised. One predicate may use 5 million instructions and 100 ms on one file, and all of them 2 s
on a change set: a predicate that fails or runs out drops for the rest of the change set, and
one that would take longer leaves its files unflagged.

## Environment and reload

The configuration VM exposes base, coroutine, math, string, table, and UTF-8
libraries, and an `os` table holding only `os.time()`, `os.clock()` and
`os.date(format, time)`. It does not expose `io`, the rest of `os`, `debug`,
native modules, dynamic code loading, or mutable metatables. `require("telar")`
returns the API and local module names resolve only beneath the directory
containing `config.lua`: `require("mods.tabs")` loads `mods/tabs.lua`, or
`mods/tabs/init.lua` when that file does not exist. A configuration may load
1024 local modules.

The client runs Lua on its own thread, never on the window's. A slow render or
key callback delays other Lua work but not drawing or typing. Keys typed while
a key callback runs wait for its result, so they reach the pane the callback
leaves focused; after 250 ms they are delivered in order anyway.

Evaluating the configuration may use 256 MiB of Lua memory and 50 million Lua
instructions; a key callback, a bar or panel render and a pick's `items`
function may each use 50 million instructions. Pattern matching,
`string.find` and `table.sort` count their steps as instructions, so one
backtracking search or large sort spends the same budget. The instruction
count is the budget, so whether a file loads does not depend on how busy the
machine is. A wall-clock deadline of 2 s for the file and 1 s for a callback
or render is checked between instructions and those steps; it stops a run of
costly instructions, such as repeated `string.rep` over megabytes, but not a
single other call, which the memory limit bounds.

The client watches the main file, loaded local modules, configured plugin
trees, and the trust store. A change builds a complete replacement generation.
Theme, sidebar, keymap, callbacks, plugin registry, and grants swap only after
all validation succeeds. A failure leaves the previous generation active and
shows the error as a notice in the window and on stderr. Closure
state is intentionally lost on reload.
The client model records the accepted generation, sidebar and pane-gap state;
the presenter observes that version and paints the new appearance on its paced
frame.

The runtime evaluates the same file in a disposable VM and retains only typed,
validated values. No Lua state or closure outlives that VM; a review's
[flags](#review-flags) evaluate the file again in one of their own.
`runtime.history.path` is resolved relative to the directory containing
`config.lua`; its parent directory must already exist.
`runtime.history.command_filters` and `cwd_filters` each accept at most 64
patterns of up to 256 bytes, substrings or `{ regex = "..." }` entries, of
which at most 16 regular expressions, compiled when the configuration is read;
`runtime.history.trivial_commands` accepts at most 64 commands. A list or
pattern past that, or an expression that does not compile, refuses the
configuration and names the fault, because dropping a filter would record what
it hides. `runtime.proxy` accepts
`enabled`, `anonymous_tunnels`, `pane_https_proxy`, `ca_dir`, `capture`, and `intercept_hosts`. ProxyTLS and exchange
capture are disabled by default. A
relative `ca_dir` is also resolved beside `config.lua`; Telar creates it
owner-only and stores its private CA and derived trust bundle there with
owner-only file permissions. `intercept_hosts` accepts at most 256 exact DNS
hostnames, leading wildcard rules such as `*.example.com`, or the global `*`
rule within a 64,768-byte budget. It is empty by default, so an enabled proxy
intercepts nothing until you name hosts. Telar canonicalizes case, sorts
the set, and removes duplicates when the runtime starts. A leading wildcard
matches proper subdomains but not the bare suffix; `*` matches every hostname.
Partial labels such as `*example.com` and embedded wildcards are rejected.
Every connection still requires the proxy secret, which Telar writes to
`proxy-secret` in `ca_dir` on the first start and puts in each pane's
`HTTPS_PROXY`; delete the file to rotate it. Each runtime also remembers its
listener port there, in its own `proxy-port-<key>` file, so runtimes that
share `ca_dir` keep separate ports. A connection outside the
configured scope passes through the authenticated CONNECT listener, but its
TCP payload is forwarded opaquely and is not captured.
`anonymous_tunnels`, `false` by default, also admits a CONNECT without any
`Proxy-Authorization` field to a host outside `intercept_hosts`, for clients
that do not send the proxy URL's credential; see
[ProxyTLS](proxy-tls.md#traffic-path-and-trust) for what it exposes.
`pane_https_proxy`, `true` by default, sets `HTTPS_PROXY`, `https_proxy` and
`NODE_USE_ENV_PROXY` in new panes. Set it to `false` when panes should reach
the proxy only through [transparent redirection](transparent-redirect.md);
the CA variables are still set.

System trust is not a configuration side effect. Run `telar proxy trust
install|uninstall|status` explicitly. If `ca_dir` is custom, pass the same
absolute path with `--ca-dir`. Linux installation also requires either
`--linux update-ca-certificates` or `--linux trust`. The installed authority is
separate from the private CA, expires after 30 days, and rotates when the
server starts with less than one day remaining.

`runtime.proxy.capture` accepts `enabled`, `max_part_bytes`,
`max_exchange_bytes`, `max_total_bytes`, and `join_timeout_ms`. The byte limits
must satisfy `max_part_bytes <= max_exchange_bytes <= max_total_bytes`; all
limits and the timeout must be positive. `max_part_bytes` and
`max_exchange_bytes` may be at most 64 MiB, `max_total_bytes` at most 1 GiB
and `join_timeout_ms` at most one hour. Captured heads and de-framed bodies
are bounded independently; request and response each get half of
`max_exchange_bytes`. A full queue or exhausted quota drops capture data
without delaying or changing proxied traffic, and the limit notice names the
bound that cut it. Response decompression runs off the runtime's event loop,
only while a tap plugin listens, and is capped by `max_part_bytes`.
Until a trusted tap plugin is configured, completed captures are consumed only
for metrics and are not persisted. Runtime tap workers are created only at
server startup, so restart the runtime after changing a tap package or its
grants.

Explicit server CLI graphics limits still override the Lua values.
Runtime-owned settings take effect when the long-lived runtime starts; restart
that runtime to apply a changed runtime profile.

No proxy callback is accepted directly in `runtime.proxy`. Enabled plugin
packages declare `on_exchange`; the runtime converts them to isolated worker
specifications and retains no Lua state or closure. Bodies remain streaming on
the relay path and become available to the worker only as bounded captured
snapshots. See [`proxy-tls.md`](proxy-tls.md) and
[`plugins.md`](plugins.md) for the capture and authority contracts.
