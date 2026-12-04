# Developing Telar

For an introduction and first launch, see the [README](../README.md).
Run the commands below from the repository root.

The [pinned module build and onboarding guide](build/cpp-modules.md) is the
reference for the toolchain, configure/build/test commands, diagnostics
variants, clangd, CI, standalone libraries and release packaging.

## Build requirements

`tools/cpp bootstrap` installs the pinned LLVM, CMake, Ninja and Just into
`.toolchain/`. The first configure prepares the verified Zig compiler that
only builds the pinned `libghostty-vt`, and the managed Qt, OpenSSL and
native libraries. Building the GUI also needs Cargo and Rust 1.93.1 or newer
for the [diagram renderer](../tools/diagram-renderer/README.md); the
installed application does not need Rust.

### macOS

Install Xcode or the Command Line Tools with a macOS 26 SDK, Python 3.9+,
Git and Rust.

### Linux

On Ubuntu 24.04, install the desktop SDK used by CI, then Rust:

```sh
sudo packaging/release/install-linux-deps.sh
```

The headless profile needs no graphical SDK; the
[build guide](build/cpp-modules.md#comandos-completos) lists its packages.

### Build and launch

```sh
tools/cpp bootstrap
export PATH="$PWD/.toolchain/bin:$PATH"
just app
```

`just app` builds the runtime, the CLI and the GUI in Debug and opens a
window on a development runtime with its own socket and history under
`.dev/`. `just app-release` does the same with optimized builds. `just --list`
shows every recipe. [Packaging](packaging.md) covers release archives,
application bundles and desktop entries.

A Debug build describes lines alone, which is what a backtrace, a sanitizer
report and a breakpoint on a line need. To read variables in a debugger,
configure the tree with `tools/cpp configure dev -- -DTELAR_DEBUG_INFO=full`.

A tree runs one compilation per core where there are 2 GiB of memory for
each, and `-DTELAR_COMPILE_JOBS=<n>` sets another count. A tree configured
before keeps the count it was given then. The builds of several checkouts
share the machine: `tools/cpp build` gives the first one every core, and one
that starts while others run the cores divided by its place among them. A
build that names its own `--parallel` keeps it.

## Making changes

Test what you change before you commit:

```sh
just runtime-test     # runtime and CLI CTest groups
just gui-test         # GUI tests, the integration ones against the runtime
just domain-test runtime.terminal   # one domain's or library's tests, building only them
just lint             # clang-tidy over the dev tree, checking only the units that changed
just analyze          # clang-tidy's static analyzer, which lint leaves out; `just analyze deep` for its whole analysis
just checks           # lifetimes, blank lines, interface bodies and standard containers in one pass
```

Extra arguments go to CTest, for example `just runtime-test -R server-cli`.
CI runs the C++ workflows in [`.github/workflows`](../.github/workflows).

Run the prompt typing benchmark from a desktop session with `/bin/zsh` available.

```sh
tools/cpp configure release -- -DBUILD_TESTING=ON
tools/cpp build release -- --target gui-prompt-window-test telar telar-runtime
python3 src/gui/tools/bench_prompt_typing.py \
  out/release/src/gui/gui-prompt-window-test out/release/src/runtime/telar \
  /tmp/telar-prompt-typing
```

It types and runs a multiline loop at 100 and 120 WPM, using five keystrokes
per word. The report records time from key dispatch to Qt's frame swap, missed
individual swaps, and dispatch delays. Pass `--baseline` with another Release
test executable containing the same case to alternate builds.

## Development diagnostics

Debug builds, and optimized builds configured with `-DTELAR_DIAGNOSTICS=ON`,
write per-process telemetry files beside the local runtime socket:

```text
<socket>.runtime-<pid>.log
<socket>.client-<pid>.log
```

`telar diagnostics logs` prints their tails together with the runtime's own
log, without contacting the runtime and without terminal content.
