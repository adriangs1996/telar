# C++ Qt Quick GUI

The C++23 client uses Qt Quick for the window, models and rendering. The runtime
owns processes, PTYs and durable state; closing this client leaves them running.

## Reproducible C++ modules build

Use the [shared toolchain and module guide](../../docs/build/cpp-modules.md)
for a clean clone, pinned bootstrap, configure/build/test commands, diagnostics
variants and clangd. The compiler and tools are selected by `tools/cpp` on both
macOS and Linux. C++ module sources are primary; Qt/moc, Objective-C++, generated
interfaces and preprocessor contracts retain documented textual boundaries.

## Source layout

`src/gui` is cut by use case into four layers, lowest first, beside the native boundary and Qt. [gui-architecture.md](../../docs/build/gui-architecture.md)
states what each may import, and `tools/check-cpp-modules.py` checks it.

| Folder | What lives there |
| --- | --- |
| `foundation/<x>` | Vocabulary without use cases: core types and memory, text, system services, the terminal screen, fonts, keys, actions, the runtime's model, agents, drawing and forms |
| `features/<x>`, `features/terminal/<x>` | One module per group of related use cases (history, prompt, workbench, notifications, terminal links…): value types and use cases over an opaque state |
| `application` | The session with one runtime: it routes the runtime's messages to the features, runs what they ask for and composes them |
| `ui` | The Qt Quick layer: the window, chrome, panes and overlays in `app`, reusable controls and elements in `design`, and scene nodes, fonts, input and the store in `kit` |
| `platform` | The native boundary: C, Objective-C and Objective-C++ sources and their headers |
| `qt` | Qt as modules (`telar.gui.qt`), the Linux Qt adapters of `platform` and the support of the Qt tests |
| `tests`, `tools` | Integration tests, fixtures, probes and generators |

Application policies use explicit allocators and compile-time dependency selection.
Features and foundation can be used without constructing a window. Native APIs stay in
platform adapters; reusable font and layout code does not depend on QML. Outside
tests and tools, only `ui`, `qt`, the native adapters in `platform` and `main.cpp` use Qt.

Everything in `ui` is one QML module, `Telar.Gui`, so a QML file imports it to use a type
from another folder.

Native font discovery is owned by `platform/font.h`, `platform/macos/font.mm` and
`platform/linux/font.c`. macOS optical terminal text uses the CoreText glyph
rasterizer under `platform/macos`, borrowed font bytes and caller-owned scratch
storage. Qt caches the resulting masks and retains glyph meshes between damaged
frames. Font shaping and cell placement remain in `foundation/fonts` and `ui`.

`gui.font.thicken` applies to terminal text, cursor text and preedit on both
platforms. macOS uses CoreText optical smoothing. Linux uses a centered FreeType
outline dilation, from zero at `thicken_strength=0` to half a physical pixel at
255, independently of bold/italic styling. It leaves shaping advances and the
terminal grid unchanged. The two rasterizers do not promise pixel-identical ink.
Procedural box, block and braille glyphs are not thickened.

`gui.font.hinting = "light"` or `"full"` sends the primary face through FreeType's
autohinter on both platforms (`FT_LOAD_TARGET_LIGHT` or `FT_LOAD_FORCE_AUTOHINT`), so
macOS skips CoreText and `thicken` becomes the FreeType dilation. Glyph caches are
separate per hinting mode. `tools/terminal_scene_probe.cpp --text FILE` renders given
lines with a chosen size, spacing, strength, hinting and colors to a PNG for
comparisons.

`gui.window.background_opacity` is the fallback for every background. Override
`gui.opacity.sidebar`, `topbar`, `bottombar`, `workspace` or `pane` independently
with a number from zero to one. Headers inherit the pane opacity. These are final
background alphas, not multipliers or stacked overlays; text, icons and controls
keep their own opacity. Explicit terminal application colors remain intact.
Image attachment shelves and preview modals keep covering panel backgrounds.

## Build

Dependencies are the pinned LLVM 23.1.5, CMake 4.4.5 and Ninja 1.13.2 toolchain, Python 3, `patch`, and the
platform SDK/development libraries below. Installing Qt is not required. The
static-analysis profile requires LLVM 23 or newer.

Native configuration bootstraps Qt 6.12.0 from official source archives through
a separate CMake `ExternalProject` build. Versions, SHA256 hashes and the upstream
CVE-2026-105924 fix are pinned in `cmake/qt/manifest.cmake`. The build includes
qtbase, qtshadertools, qtdeclarative, qtsvg, qtwebchannel and qtpositioning, plus
qtwayland on Linux. Qt is shared and built in Release; Telar's Debug, Release and
sanitizer builds reuse it.

Qt WebEngine, which draws the HTML blocks of a pane, is Chromium: instead of a
source build of several hours, the recipe copies Qt's own prebuilt archive of the
same release into the prefix, pinned by SHA256 per platform (macOS universal, Linux
x86_64 and aarch64) in the same manifest. That archive was built against Qt's
official qtbase, not this one; a new Qt release updates the archive with the
sources.

The first `cmake` configuration builds and installs Qt before resolving its
packages. Later configurations reuse the cached build. Compiler identity,
explicit architecture/SDK/toolchain options and the dependency recipe select the
cache entry. `TELAR_GUI_QT_BUILD_DIR` changes the cache root, which defaults to
`.qt-cache/` at the repository root, outside the GUI's QML source tree;
`TELAR_GUI_QT_JOBS` limits Qt compiler jobs, defaulting to 2.
Concurrent configurations serialize access to this cache. Native builds are
supported; cross-compiling Qt is not implemented.

Qt libraries, private headers, QML modules and build/deployment tools come from
that same private installation. Existing system Qt package cache entries are
removed during configuration; there is no automatic system-Qt fallback. Private
API compatibility still requires updating and rebuilding the complete pinned set.

Linux also needs Fontconfig, Wayland-client/server, wayland-scanner, XCB/X11,
xkbcommon and OpenGL/EGL development packages. Qt's
[Linux build requirements](https://doc.qt.io/qt-6/linux-requirements.html) list the
XCB development packages. The managed build supplies Qt WaylandClient and
WaylandCompositor, including private headers. Native test fixtures additionally
use Sway, wtype and a private D-Bus session.
Optional X11 clipboard tests use Xvfb, xauth and
libX11. macOS native adapters use AppKit, CoreText and CoreGraphics.

CMake fetches and verifies the pinned font dependencies. From the repository root:

```sh
tools/cpp bootstrap
tools/cpp configure release -- -DTELAR_GUI_QT_JOBS=2
tools/cpp build release -- --target telar-gui telar-gui-command --parallel 2
```

The GUI builds in the repository's single tree, `out/<preset>`, and its programs
are in `out/<preset>/src/gui`.

`tools/cpp configure` also bootstraps the verified Zig compiler that builds the pinned libghostty-vt.
The native Xcode SDK is required on macOS. On Linux, use the documented desktop
SDK installer. `just app`, `just gui-test` and `just install-gui` use this same
toolchain and managed Qt build.

## Run and configuration

```sh
out/dev/src/gui/telar-gui
out/dev/src/gui/telar-gui --socket /path/to/runtime.sock
```

Endpoint selection uses `--socket`, `TELAR_SOCKET`, then `telar server endpoint`
through the shared discovery helper. The client accepts the audited runtime wire
schemas; unknown schemas are rejected.

Configuration comes from `--config`, `TELAR_DEVELOPMENT_CONFIG` or
`$XDG_CONFIG_HOME/telar/config.lua`, defaulting to `~/.config/telar/config.lua`.
Reloading an invalid file retains the previous valid configuration. Local Lua
modules, profiles, custom bindings, callbacks, plugins, bars, panels and picks use
the existing Telar APIs. `--no-config`, `--profile NAME` and `--theme NAME` are
available.

Navigation and panel typography use their own reference size, independent of
`gui.font.size`; `gui.chrome.scale` still scales chrome text. Theme-relative
navigation, gutters and panel headers preserve the configured palette and window
transparency. Selected tabs share the pane focus accent and use a heavier label;
selection does not change tab widths. Panel headers reserve complete terminal rows, keep a fixed visual
height and offer split, expand and close actions through their menu. Headers show
process names beside available session, terminal-title or directory context. Narrow
headers keep the pane number and program before optional context and progress.
Routine agent states stay neutral; requests for input and failures retain their
semantic color.

```lua
gui = {
  window = { background_opacity = 0.9 },
  opacity = {
    sidebar = 0.95,
    topbar = 1,
    bottombar = 0.9,
    workspace = 0.7,
    pane = 0.8,
  },
}
```

Omitted region values inherit the global value after profile overrides. Native
window transparency and blur stay enabled whenever any background needs them.

`--cwd PATH` sets the launch directory. Positional arguments select a command for
a newly opened pane; subsequent options are passed to that command. `--fresh`
skips saved-layout restoration. Without a command, the login-shell resolver
supplies the interactive shell. Saved and temporary machines can be selected
with the machine picker or the corresponding launch options.

Pane splits reveal the new pane over 180 ms; closing a pane expands the survivors
over 150 ms. Both use cubic ease-out without scaling terminal text. Terminal grids
receive their destination size once; only presentation bounds and clipping animate.
Divider dragging, window resizing, tab/machine changes and fullscreen transitions
remain immediate. Set `TELAR_GUI_PANE_ANIMATIONS=0` before launching the C++ GUI to
disable these transitions.

A window discovers a machine and carries its runtime with `telar-gateway`, a
process of its own for each: `run` asks the machine for its endpoint and
`attach` relays the runtime's bytes on a socket pair. Each is a connection of
its own to the machine's gateway, so a repository or file transfer never queues
its bytes behind a window's. The gateway program reports why a machine cannot be
reached, and the window keeps its reconnect behavior. Images carried inside a
window's connection still share its stream with terminal updates; this does not
give those images a separate transfer channel. A link to a port of the machine a
pane runs on is opened through `telar-gateway forward`, which the window holds
for as long as it needs the port.

History supports filtering, inspection and paste/run modes. Configured Enter
behavior can be inverted with Shift+Enter. Session and input controllers retain
pane, machine and generation identities across asynchronous operations.

## Neovim and clangd

Configure and build `gui-editor` before opening headers, so generated headers and
Qt metadata exist:

```sh
just editor
```

The root `.clangd` uses `out/dev/compile_commands.json` for modules and their
importers. The editor target also generates supplemental contexts under
`out/dev/src/gui/clangd` for textual adapters. Launch `.toolchain/bin/clangd --experimental-modules-support`.
The root `.clangd-build.json` refreshes the same pinned configuration on save.

## Tests and static analysis

Build the relevant test targets before running their CTest entries:

```sh
tools/cpp build -- --target gui-application-tests
tools/cpp test -- -R '^gui\.application\.(core|configuration)\.'
```

Native integration tests use owned temporary runtimes and private clipboard/display
fixtures. Run native window cases serially to avoid focus interference. Core
components can be tested without downloading or building Qt by configuring
`-DTELAR_GUI_NATIVE=OFF`.
Sanitizer builds use the sanitize preset, in `out/sanitize`.

```sh
cmake --build out/dev --target lint
cmake --build out/dev --target analyze
```

Keep the existing clang-tidy profile, thresholds and diagnostics enabled. Generated
build files, captures, logs and benchmark output belong in ignored `out*/`
directories or temporary directories outside the source tree.

Native animation cadence can be checked with `gui-animation-probe` and
`tools/check_animation_cadence.py`. See [ANIMATION_CADENCE.md](ANIMATION_CADENCE.md)
for the measurement endpoint, paired results, reproduction and limitations.

The default build and `just gui-test` skip the probes; `cmake --build out/dev --target gui-probes`
builds the ones this platform defines.

`gui-explorer-bench` times what the explorer costs the window between a key and what it
draws, without a window: one JSON object per workload. On Linux,
`tools/check_notification_desktop.py --output-dir DIR` drives `gui-host-effects-smoke`
against an isolated D-Bus notification service, without posting to the desktop.

`gui-playground FILE.qml` shows a QML file from disk in a window and shows it again
whenever a QML file beside it changes. The file's root is an Item that imports
`Telar.Gui`; `telar.colors` and `telar.windowGeometry.typography` come from the default
configuration. Prototypes live in `src/gui/playground/`, which git ignores; a copy of a
module component there, under another name, takes edits without rebuilding `gui-quick`.

`gui-glyph-ink-probe` draws the block, straight box and Braille glyphs as the terminal
scene does, without Qt, and times one frame of them. Before timing, the driver checks
that both builds print the same rectangles for every glyph over cells from 0×0 to
40×80, and every pair must report the same checksum:

```sh
python3 src/gui/tools/compare_glyph_ink.py out-A/gui-glyph-ink-probe out-B/gui-glyph-ink-probe out-glyph-ink-pairs
```

`--workloads` picks among `block`, `quadrant`, `slab`, `box`, `braille` and `all`.

`gui-font-coverage-probe` records coverage for every codepoint value through
U+10FFFF, including surrogates, and three out-of-range values. It repeats the
coverage checks after metrics, shaping and rasterization at three sizes. Compare
frozen reference and candidate probes with:

```sh
cmake --build out/dev --target gui-font-coverage-probe
python3 src/gui/tools/check_font_coverage.py \
  /path/to/reference/gui-font-coverage-probe \
  /path/to/candidate/gui-font-coverage-probe out-font-coverage
```

The default corpus contains four bundled fonts and the variable-font fixture at
default/wide coordinates. Repeat `--font PATH regular` or `--font PATH wide` to
supply another corpus. The new output directory receives hashes, exact bitmaps
and failures. This checks coverage and its stability across font operations;
it does not compare rendered pixels or establish performance.

## macOS packaging

`tools/package_macos.py` creates a separately named app, deploys Qt/QML and includes
runtime helpers. It selects `qtpaths` and `macdeployqt` from the managed Qt prefix
recorded in the GUI build cache, not from PATH, and includes Qt license texts and
the pinned source manifest in the bundle. Use a fresh Release build for a distributable candidate and keep
the current installed app available while testing it:

```sh
python3 src/gui/tools/package_macos.py --help
```

