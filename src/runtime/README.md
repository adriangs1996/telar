# C++ runtime

An independent C++23 runtime for macOS and Linux. It handles client requests.
Native control-query acceptance is tracked in
[control-queries.md](control-queries.md), using the frozen Ghostty application
as its reference. This executable is opt-in. An installation option
provides the `telar` command the GUI's runtime discovery runs.

## Reproducible C++ modules build

Use the [shared toolchain and module guide](../../docs/build/cpp-modules.md)
for a clean clone, pinned bootstrap, configure/build/test commands, diagnostics
variants and clangd. The compiler and tools are selected by `tools/cpp` on both
macOS and Linux. C++ module sources are primary; Qt/moc, Objective-C++, generated
interfaces and preprocessor contracts retain documented textual boundaries.

## Build and run

Both platforms require CMake, Ninja, a C++23 compiler, Python 3, Perl, make,
patch and Zig 0.17.0; Linux also needs flex and bison. Configuration builds the
pinned OpenSSL, nghttp2, Brotli and Zstd, and on Linux also zlib, SQLite and
libpcap, statically into `TELAR_DEPENDENCIES_DIR`. macOS requires version 26
and its SDK, which provides SQLite, zlib and libpcap. Linux uses GNU
process-spawn extensions, `epoll_pwait2`, `renameat2` and `arc4random_buf`.
Zig builds only libghostty-vt.

The optional interface capture helper uses libpcap on both platforms. The
[traffic subscription guide](../../docs/traffic-capture.md) describes its
activation, Lua API, HTTP exchange delivery and focused checks.
The macOS [transparent TCP adapter](../../docs/transparent-redirect.md)
uses a private utun for connection discovery and exact PF flow rules to pass
sockets from a root helper to the unprivileged proxy worker. On 2026-10-27,
the user reported passing native IPv4/IPv6 loopback and IPv4 LAN forwarding,
destination exclusion, concurrent helpers, crash recovery and cleanup. Native
loopback capture through Desktop Lua also passed; VPN remains unverified.
Linux rejects the PF helper commands explicitly. A native Linux firewall
adapter is not implemented; explicit HTTP/HTTPS proxying and packet capture
do not depend on PF.
[Transparent TLS and asynchronous stream hooks](../../docs/traffic-flows.md)
are implemented, including HTTP/1 and HTTP/2 message editing and automatic
framing/compression repair. [Runtime administration](../../docs/traffic-control.md)
adds Lua status, capture/redirect start/stop and public CA management, guarded by
`network_control`. The user reported the native Lua-driven lifecycle check
passing on 2026-10-29. [Persistent workers](../../docs/traffic-workers.md) support
digest-bound traffic permissions, ordered hooks and isolated crash recovery.
Live grant revocation and package-bound administration/recording are supported.
[Runtime recordings](../../docs/traffic-recordings.md) retain bounded packet,
flow and HTTP data across client reconnects, with cursor queries and PCAPNG
export. Repeater workflows belong to clients.

From the repository root, which builds the pinned libghostty-vt first:

```sh
tools/cpp configure
tools/cpp build -- --target src/runtime/all src/cli/all
tools/cpp test -- -L '^(runtime|cli)\.'
runtime_directory=$(mktemp -d)
out/dev/src/runtime/telar-runtime --socket "$runtime_directory/runtime.sock"
```

The build also produces `out/dev/src/runtime/telar`, the command-line interface in
[`src/cli`](../cli/README.md), beside `telar-runtime`. `telar`
starts the runtime installed next to it, and panes receive that `telar` as
`TELAR_BIN_PATH`. `telar-runtime` keeps only the runtime itself, its workers and
the privileged `traffic` helpers.

`packaging/release/install-zig.sh PREFIX 0.17.0`, from the repository root,
installs the pinned compiler after verifying the platform archive's SHA-256.
On Arch/Omarchy, the runtime build dependencies are `base-devel`, `clang`,
`cmake`, `ninja`, `python`, `perl`, `patch`, `flex`, `bison` and `pkgconf`.
Native clipboard support also needs `wayland` and `libxcb`, including
`wayland-scanner`. `-DTELAR_CLIPBOARD_NATIVE=OFF` omits those desktop dependencies;
static headless Linux distribution builds default to that setting.
See [reading a machine's clipboard](../../docs/clipboard.md) for session access,
`telar --machine LABEL clipboard get` and focused tests.

Platform implementations live in `platform/macos` and `platform/linux`.
`NativeEventLoop<Memory>` chooses kqueue or epoll at compile time. Linux
descriptor registrations use the supplied allocator; polling uses fixed event
batches without allocations. Process identification, terminal ownership,
peer credentials, host metrics, executable paths, descriptor cleanup and
atomic file publication retain the same application interfaces.

Linux reads the distribution's certificate bundle: `SSL_CERT_FILE` when set,
otherwise the first readable of the paths Go's `crypto/x509` searches. Explicit system trust
installation uses `telar proxy trust install --linux trust` for p11-kit or
`--linux update-ca-certificates` for Debian-style stores. Linux system-trust
renewal requires an explicit operation because changing its store needs sudo.
Runtime startup does not prompt for that authorization.

The VT dependency requires Telar state ABI version 6. Use a new build directory
when its revision or patch changes. `--source /path/to/ghostty-checkout` archives
the pinned revision into its own local repository; the script checks both patch
application and its reverse before compiling. This is an isolated dependency
prefix, not an application installation.

The same prepared prefix contains the pinned generic Wuffs PNG codec header
and its MIT notice. The script verifies its SHA against
[vendor/wuffs-codec.json](vendor/wuffs-codec.json); `--wuffs-header /path/to/wuffs-v0.4.c`
can supply that exact header when Zig stores packages elsewhere. The C++ adapter
uses only generic image decoding from the existing archive. Query recognition,
policy and replies use Telar C++ code. Decoder, pixels and workspace each have
a size limit and share the pane/global allocation budget.

The state-only `ghostty_grid_ref_cells` accessor lends a contiguous physical row
until the next terminal mutation. C++ consumers clip their rectangle to that
row and decode fields using the generated cell-layout manifest. Protocol
recognition, checksum arithmetic, policy and response encoding remain native.

Pass `-DCMAKE_CXX_COMPILER=/path/to/clang++` if the default compiler lacks the
C++23 features used by the protocol serializers in `lib/wire`.

OpenSSL is never taken from the system. Configuration downloads the version
pinned in `cmake/openssl/manifest.cmake`, verifies its SHA-256 and builds it
statically, once, into `TELAR_DEPENDENCIES_DIR` (default
`.dependencies-cache/` at the repository root). The TLS allocation adapter
requires immediate global cleanup while its injected allocator is alive.
OpenSSL 4 defers that cleanup to a process exit destructor even when built with
`DO_NOT_SKIP_OPENSSL_CLEANUP`, contrary to its
[cleanup contract](https://docs.openssl.org/4.1/man3/OPENSSL_init_crypto/), so
`cmake/openssl/immediate-cleanup.patch` restores the documented behavior. A
compile-time check rejects any other OpenSSL headers.
Runtime proxy startup, authenticated CONNECT, opaque/TLS forwarding and pane
environment injection are connected. HTTP/1 framing and exchange ordering are
implemented. HTTP/2 inspection and stream tracking are integrated; the reference
comparison used nghttp2 1.70.0. HTTP/1 and HTTP/2 capture, bounded
delivery, background decoding and joining are integrated. Capture can be enabled
independently of interception. System-trust management, CA rotation and runtime
authority selection pass 62 cross-runtime cases with injected system-command
execution. Complete proxy-to-plugin integration coverage remains open.

Capture storage, joining, bounded publication and content decoding have
independent C++ implementations. Their libraries use injected allocation
callbacks. Brotli and Zstd, and zlib on Linux, are the versions pinned in
`cmake/native/manifest.cmake`; macOS uses its SDK's zlib. The capture pipeline accepts a tap through a template
concept; with no configured tap it joins and releases captures without decoding
their bodies.

The dependency script fetches Ghostty commit
`df1c99c8a5ec32c73963e5dc3fad3c9df7a3d137`, applies
[vendor/ghostty-vt-state.patch](vendor/ghostty-vt-state.patch), and installs
libghostty-vt. `--source /path/to/pinned/ghostty` archives the immutable revision from an existing Git checkout
instead; that checkout must contain the pinned revision. Working edits are
excluded from the archive. The build pins the upstream version string too, so
Git metadata from a surrounding checkout cannot change the library identity. The patch extends the C API
with terminal state, bounded grapheme access, graphics enumeration, deletion
and placement anchors. It contains no Telar runtime services.

CMake links the static Ghostty library and generates raw-cell accessors from
its type manifest. Changing the dependency requires regenerating those
accessors; no offsets from a different Ghostty build are assumed.

For an installation independent of Homebrew's dynamic libraries, configure a
fresh Release build with `-DTELAR_RUNTIME_DISTRIBUTABLE=ON`, keeping the same
compiler and Ghostty prefix; the other libraries are always the static managed
builds. Each link runs the project's macOS
dependency check and rejects non-system dynamic libraries. A cached dynamic
dependency causes a configuration error instead of silently being retained.
The minimum deployment target defaults to macOS 26.0.
Linux installations use `cmake --install out --prefix /path/to/staging`. The Homebrew linkage audit
only runs on macOS.

`cmake --install out-distribution --prefix /path/to/staging` installs
`bin/telar` and `bin/telar-runtime`, which must stay in the same directory. The
GUI looks for `telar` beside its executable, in `Contents/Resources/bin`, then
through the login shell's PATH. Choose a private staging directory when testing a
replacement. The licenses of the pinned libraries install under
`share/telar/licenses`.

The [C++ runtime workflow](../../.github/workflows/runtime-cpp.yml) builds
Release and Debug with ASan/UBSan on macOS ARM64, Linux ARM64 and Linux
x86-64. It exercises runtime/TLS/hooks, native event handling and server
startup, bridging, persistence and shutdown. Linux additionally checks process
identity, IPv4/IPv6 socket ownership and system certificates. It runs on pull
requests and pushes to main that touch its paths, and on demand;
shared CI runners are not used for performance acceptance. Sanitizer builds
need the compiler's runtime library and cannot enable the distribution check.

Native Linux acceptance was run in the Omarchy ARM64 VM with Clang 23.1.4
and Zig 0.17.0. The complete Release build and all 34 CTest groups passed.
Debug with ASan/UBSan passed all seven selected groups: runtime, TLS, hooks,
native platform, event-loop, server CLI and diagnostics. Ten independent
runtime-probe flows passed, including
Unicode/graphemes, full-screen and bulk output, scrolling, modes, links,
mixed updates, reconnection and concurrent input. The generated Linux TUN
interface was created, used to inject a packet and removed successfully.
The server CLI check also completed 50 consecutive isolated startup,
bridge, checkpoint and shutdown runs, followed by 100 Release and 100
ASan/UBSan lifecycle runs. One earlier full-suite run had an unsuccessful
checkpoint probe whose stderr was not retained. The harness now reports that
stderr; the original failure has not reproduced in those repeated runs.

macOS Release regression checks passed runtime, TLS, event-loop, server CLI,
diagnostics, traffic control, socket ownership, PF adapter and interface
fixture tests. The Debug event-loop and diagnostics groups also passed on
macOS. These checks establish functional behavior; they do not
establish Linux GUI frame pacing or native-hardware performance.

The socket directory must belong to the current user and prohibit writes by
other users. The socket has mode `0600`; accepted peers must have the same UID.
An owned lock file prevents competing runtimes from replacing a live socket.

The history path follows `TELAR_HISTORY`, then `XDG_DATA_HOME/telar/history.db`,
then `HOME/.local/share/telar/history.db`. `--history` overrides it. Use
`--history :memory: --no-session` for a disposable store. Database files use mode `0600`. The schema is compatible with
version 5 of Telar's existing database.

## Editor

`.clangd` reads `out/dev/compile_commands.json`, generated by CMake with the
runtime's C++23 flags, dependency includes and build definitions. Configure
`out/dev` as described above before opening the project, including any compiler
or dependency overrides. Use `clangd` from the same LLVM installation as the
compiler.

From the repository root, refresh the compilation database and generated
headers with:

```sh
just editor
```

This builds the existing `cell-layout` target to generate `cell_layout.inc`;
the other generated fragments are refreshed during CMake configuration.

The repository's `.clangd-build.json` declares the same command for Neovim
configurations that support build-on-save. It runs asynchronously on save
and uses `out/dev` as the build directory. Other editors can invoke
`just editor` on save.

## Static analysis

The pinned bootstrap supplies `clang-tidy` and `run-clang-tidy` beside the
configured compiler. From the repository root, run:

```sh
just lint
```

This configures `out/dev`, refreshes Ninja's compilation database, and builds the
object targets of every selected translation unit of the tree, the runtime's,
the CLI's and the libraries' among them.
Their dependencies prepare generated headers, BMI and response modmaps before
analysis, including tools outside the normal executable build. Test translation
units are excluded. Both preparation and analysis use the same source selection
and the configured compiler's LLVM tools. The preparation is incremental.

The default parallelism is two; `-DJOBS=4` in the direct script selects four. That
entry point performs the same preparation after configuration, in any tree:

```sh
tools/cpp configure dev -B .dev/lint -- -DTELAR_BUILD_GUI=OFF
tools/cpp exec -- cmake -DJOBS=3 -DCHECK=lint \
  -DBUILD_DIRECTORY="$PWD/.dev/lint" \
  -P cmake/scripts/check.cmake
```

Build and analysis errors propagate to the caller; the command does not run tests
or install executables.

All general clang-tidy checks are enabled, including the static analyzer, CERT,
concurrency, C++ Core Guidelines, bugprone, performance, portability, modernization
and readability checks. Presets for unrelated projects, libraries and platforms
are excluded in `.clang-tidy`.

Compiler diagnostics are also enabled. `-Weverything` is added only during
clang-tidy analysis, with compatibility warnings for standards older than C++23
disabled. This does not change the application's build flags.

Files under `tests/` are excluded from the runner and header diagnostics;
`.clangd` also disables clang-tidy checks for those files in the editor.
Diagnostics include runtime headers and exclude dependencies and generated
headers. Warnings remain advisory during the initial review; invalid
configuration and compilation errors fail the command. No fixes are applied.

## Components and dependency injection

| Component | Responsibility |
| --- | --- |
| `server/` | Endpoint resolution, startup and stop; `server/composition/` builds every state and lends each entry what it declares; `server/config/` loads the runtime configuration in a bounded Lua VM. |
| `dispatch/` | The declarations of an entry, the entry table the configure writes, the event loop and the poller's tokens. It names no resource. |
| `resources/` | One resource per folder, each entry in its own: what a request, a descriptor, a signal, an interval, a finished job or an event runs. `docs/build/runtime-architecture.md` lists them. |
| `state/memory/` | Generational stores, panes, workspaces, clients, attachments and retained client layouts, and the events that describe their changes. |
| `state/disk/saved_session/` | The saved session: its format, debounce, worker and quarantine. |
| `transport/` | Client protocol framing, decoding and partial writes. |
| `workers/` | The workers that run requests off the event loop, their queues and reply limits. |
| `host/` | Descriptors, PTYs, pipe processes, process identities, host counters and kqueue or epoll. |
| `terminal/` | Ghostty state, cell projection, acknowledged damage frames, text and search. |
| `terminal/graphics/` | Image projection, PNG decoding, transfers, shared-memory leases and credit. |
| `terminal/command_capture/` | Command zones, blocks and the text of what ran. |
| `terminal/shell_integration/` | The shell scripts a pane loads, Git context and completion words. |
| `agent_observation/` | What telar sees of an agent on a pane's screen: provider identity, lifecycle transitions, screen evidence, progress and prompt budgets; `agent_observation/pane_observer/` replays a pane's output into its observer. |
| `shell_events/` | What a pane's shell did, as history records it: a finished command, a session and its title, a launch that failed. |
| `resources/history/` | SQLite ownership, migrations, command persistence, imports and queries. |
| `resources/review/` | The review of a change set: git's diff read into hunks with stable ids, the viewed hunks and comments in `review.db`, and the worker that answers the editor and the clients. |
| `git/` | Git status and typed background requests for root Git branch and dirty state. |
| `resources/worktrees/` | Linked-worktree discovery and Git status/base-distance observation. |
| `resources/editor/remote_editor/` | Existing Neovim, Vim and Emacs endpoint discovery and process validation. |
| `resources/search/paths/` | Bounded path indexes, filesystem/Git discovery and highlights; `fuzzy_match/` ranks them. |
| `resources/completion/suggestions/` | A reusable Pi RPC process, bounded messages, deadlines and idle shutdown. |
| `resources/monitor/host_metrics/` | Host counter projection and change revisions. |
| `traffic/` | Capture and its control surface; the network domains live below it. |
| `traffic/proxy/` | Host policy, authentication, port recovery, bounded resolution, CONNECT, relay, connection actor and child configuration. |
| `traffic/tls/` | Injected OpenSSL allocation, authority persistence, system roots, ALPN and verified two-sided TLS sessions. |
| `traffic/exchange_capture/` | Erased buffers, shared quotas, directional metadata, joining, publication and bounded content decoding. |
| `traffic/tap/` | The captured exchange and the protocol of the tap workers. |
| `plugins/` | Tap and action workers, their budget, restarts and permissions. |
| `diagnostics/` | Limit ledgers, Debug function tracing, counters and operation timings shared by every component. |

A folder that holds several domains (`resources/`, `state/`, `terminal/`, `agents/`, `workspaces/`,
`traffic/`, `server/`) hides them: outside it only the modules its entry of `public_modules` lists in
`docs/build/modules.json` are imported, and `tools/check-cpp-modules.py` checks it (rule 10).

Components receive their allocator by reference. `Allocator`,
`ConcurrentAllocator`, `EventLoop`, `ProcessInspection`, `RequestService`,
`BackgroundExecutor` and `ObservationService` constrain template dependencies.
The composition root chooses concrete implementations; there is no virtual
service dispatch or runtime dependency container. It composes the allocator and
hands it over through a `MemoryAdapter`, as `Memory &` or, to the server and its
workers, `ConcurrentMemory &`. Tests inject process inspectors, services and
allocators through the same interfaces.

The application allocation budget is 2 GiB. Owned containers, Ghostty, PNG codec,
SQLite and trace buffers use that allocator. Allocator callbacks at C library
boundaries are unavoidable ABI adapters. OS resources and libc/standard-library
internal allocations are outside the byte counter.

The runtime retains at most 256 panes, 32 clients, 64 workspaces, 64 tabs per
workspace and 64 attachments per client. Each request worker admits 32 jobs.
History, paths, editors and suggestions run on separate workers; Git observation
has its own single-job worker. Their queues and replies have explicit limits.

Each client can hold 64 tabs using inline storage. A held tab survives its last
terminal, so the client can request an empty snapshot and open another
terminal. The last release or client disconnect removes
an empty tab; an explicit `CloseTab` still closes it. Holds are not restored from
a session checkpoint.

## Added protocol requests

| Family | Requests |
| --- | --- |
| Tabs | `HoldTab`. |
| Agents | `ReportAgent`, `ReportAgentSession`, `ReportAgentTitle`, `ReportAgentProgress`, `ReportAgentCommand`, `QueryAgents`, `AcknowledgeAgent`, `InterruptAgent`, `VerifyPaneDescent`. |
| Graphics | `ConfigureGraphics`, `GraphicsCredit`, `RequestGraphicsSnapshot`. |
| Worktrees | `RegisterWorktree`, `LaunchWorktree`, `ForgetWorktree`, `LaunchTab`. |
| Execution | `ExecutionRequest`, including start, status, input, EOF, cancel, forget and list. |
| Assistance | `FindPaths`, `OpenEditor`, `SuggestCommand`. |
| Diagnostics | `ReportLimit`, `QueryLimits`. |

Named agent reports require verified process descent, the original process
start identity and a matching foreground provider. Interruption uses the
provider's keys and Ghostty's keyboard encoder. Claude, Codex and Cursor need
idle-screen evidence before an interrupted turn settles. Focused panes and
blocked agents reject automated prompts; prompts between panes have a budget.

Agent command acknowledgement means that the bounded history queue accepted
the command. Those accepted writes survive client disconnects and
drain during orderly shutdown. Queries on the history worker observe preceding
writes. Persistence failures enter the runtime limit ledger. Acknowledgement
is not a promise of survival after abrupt process termination or power loss.

Worktree launches create background tabs. Git observation updates branch,
base, diff counts, commits ahead and lifecycle state without doing Git work on
the PTY event loop. Forgetting a worktree closes its tabs and removes its
runtime registration; it does not delete the checkout from disk.

Graphics support direct RGB, RGBA and PNG uploads, placement changes, deletion,
snapshots, inline chunks and shared-memory delivery to clients. Credit limits
outstanding transfers, and disconnects release their leases. Both screens retain at most 32 images and 128 placements each, with a
128 MiB default Ghostty byte limit per screen. Old images and offscreen
placements are evicted first; incomplete uploads have byte and chunk limits.
The transfer credit limit is 256 MiB per attachment and 512 MiB per client,
shared by that client's attachments. Frozen image copies independently reserve
the configured pane/global media budget and are prepared on the media worker.
Decoding now runs on a dedicated worker with two 64 KiB/64-event batches per
pane. A compile-time allocator dependency charges media allocations against
the configured pane/global budgets. The interactive terminal tracks image
cursor movement without decoding pixels.

Suggestions are unavailable until an engine command is supplied. Each
`--engine-arg` adds one argument, including the executable. For a Pi RPC engine:

```sh
out/dev/src/runtime/telar-runtime --socket "$runtime_directory/runtime.sock" --engine-arg pi --engine-arg --mode --engine-arg rpc
```

## Runtime telemetry

Debug builds emit one JSON sample per second to `<socket>.runtime-<pid>.log`.
Use `-DTELAR_DIAGNOSTICS=ON` to enable the same counters in Release.
Default Release compiles out counters and sampling. Logs use `0600` permissions,
rotate at 4 MiB and retain one previous file. A bounded asynchronous writer
disables itself after an I/O failure; startup removes recognized orphan logs.

Samples cover runtime resources, input/PTY traffic, frames, allocator categories,
RSS, proxy/capture counters, history availability, queue occupancy and SQLite
write/query timing and failures. Completed media batches, graphics delivery,
process inspections, command capture and host sampling also contribute counters.
Detailed queue/storage gauges and marker/completion causes remain under review.
Telemetry contains numeric measurements, without
commands, prompts or terminal content. Function tracing is independent.

## Debug tracing

`TELAR_TRACE("component.function")` times a scope and writes it in the Chrome
trace format. This implementation supplies allocator-owned bounded
buffers and a writer thread without a Qt dependency. Trace records contain
literal scope names, timestamps and thread identities, not terminal content,
commands or prompts.

```sh
tools/cpp configure
tools/cpp build -- --target telar-runtime telar
out/dev/src/runtime/telar-runtime --socket "$runtime_directory/debug.sock" --trace "$runtime_directory/runtime.trace.json"
```

Stop the daemon normally to flush the final batch. Open the JSON in Perfetto.
The file is created with `0600` permissions and must not already exist. Two
16,384-record buffers bound pending data; a slow writer drops records and
reports their count. Output is capped at 256 MiB. Release builds compile out
the scopes and reject `--trace`.

The instrumented flows cover event dispatch, PTY ingestion, terminal refresh,
frame encoding, graphics transfer, process authorization, history persistence,
path search, editor requests, suggestions and Git observation.

Trusted tap plugins add `plugins.submitExchange`, `plugins.processExchange`
and `plugins.workerExchange` to the runtime trace. Each isolated worker writes
`TRACE_PATH.tap-INDEX-ATTEMPT.json`, including `plugins.invokeExchange`.
Restart attempts use separate files. Debug shutdown gives the child up to
100 ms to finish its trace before terminating it; a stuck worker can leave an
incomplete trace. `tap-worker ENTRY --trace PATH` also supports direct host
diagnostics in Debug builds.

## Validation

Each domain's tests live in its `tests/` folder and build into
`runtime-<domain>-tests`, one CTest test per case labelled `runtime.<domain>`;
`tests/` holds the integration tests (`runtime.integration`) and the end-to-end
checks (`runtime.e2e`). Together they cover memory exhaustion and ownership, PTY
errors and descriptor isolation, terminal/frame behavior, graphics and credit,
SQLite persistence, execution state, agent authorization and interruption,
worktree observation, path ranking, editor validation and suggestion-engine
failure modes. The Neovim integration test runs when `nvim` is available and is
reported as skipped otherwise. It checks a filename containing spaces and a
quote, cursor position, and rejection of a stale process identity.

`runtime-probe` talks to actual daemon sockets. The default build and
`just runtime-test` skip every probe CTest does not run; build them with
`cmake --build out/dev --target runtime-probes`. Only nondeterministic
identities, timestamps and explicitly documented fixture paths are
canonicalized.

For ASan and UBSan, use the sanitize preset's tree,
`tools/cpp configure sanitize`. This instruments C++ code; the independently
built Ghostty and system libraries are not instrumented by that option.
Run performance comparisons without concurrent builds or sanitizer binaries.

## Compatibility limits

All 62 request tags are handled. Acceptance remains open for the contracts
below.

- Client delivery bounds pending responses at 128, reserves notification
  confirmations before publication and delivers by priority. Optional
  notifications drop under pressure; lost tab closures request resync.
  Late-bound pane/workspace/limit reads, current-state coalescing and shared
  attachment rotation are covered by blocked-client fixtures. Exit releases its
  attachment after the socket write completes. Broader lifecycle/resource
  coverage remains.
- Debug diagnostics include command capture, VT storage, media allocations,
  graphics storage, transfer staging/adoption and client response queue depth,
  high-water marks and drops.
- Actual system-keychain changes and native
  macOS Spaces transitions have not been exercised. Broader concurrent
  lifecycle and resource-boundary acceptance remains open.

Graphics placement eviction is offscreen-first, then oldest image.
Temporary-file Kitty input remains disabled.
Plugin completeness has low priority. Packaging, hosted CI and release work
are deferred at the user's request.


The runtime also accepts `server endpoint`, `server stop`,
`--background` and `--fresh`. Endpoint discovery starts the same C++ executable
when needed. `--fresh` preserves the checkpoint as `.previous` after acquiring
the listener. Configuration uses the vendored Lua 5.5.1 sources compiled directly
with C++. The C++ exception mode preserves
callback cleanup on Lua failures. Its allocator is injected and its default
budgets are 16 MiB, one million instructions and two seconds.


Process identification includes bounded group-member selection and cached
acquisition. Hook descent checks run on a separate worker. Conflicting named
reports wait for process reidentification while their connection is paused;
other clients continue. Payload ownership, ordering, original observation times,
rejection caching and stale-generation handling have focused tests.


Path indexing publishes partial results while its build worker runs. Four clients
can own independent indexes with 512K entries and 32 MiB of path bytes each.
Queries retain only the published prefix; refresh, root replacement and disconnect
cancel a build before its storage is reused. Small completed indexes retain the
bounded inline query path. `resources::search::PathSearchIndex` allows compile-time injection for
controlled scheduling tests.

Flow subscriptions, transparent TLS and asynchronous Lua stream hooks are
described in [traffic-flows.md](../../docs/traffic-flows.md), including the
combined native network checker.
