module;
#include "telar_base/diagnostics/config.hpp"

module telar.runtime.state.memory.client_layouts;

import telar.sys.process;
import telar.sys.posix;
import telar.base.text.utf8;
import telar.platform.paths;
import telar.platform.events;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::state::memory {

  namespace {

    // What a tab and a workspace reserve for their panes and tabs, so they rarely grow.
    constexpr std::size_t reserved_panes = 64;
    constexpr std::size_t reserved_tabs = 64;

    // The bytes of a workspace's name the lists show.
    constexpr std::size_t display_name_bytes = 256;

  }

  bool verifiedFor(const ClientSession& client, const Pane& pane) noexcept {
    return client.verified_pane == pane.id && client.verified_generation == pane.generation;
  }

  Pane::Pane(ConcurrentMemory& memory, std::uint64_t identity, TabLocation tab, Command<ConcurrentMemory>& command, PaneLaunch settings)
      : id(identity),
        location(tab),
        cwd(memory, command.cwd()),
        launch(memory),
        restored_final_message(memory),
        extent(settings.size),
        body(std::in_place_type<TerminalBody>, memory, identity, command, settings) {
    randomBytes(std::as_writable_bytes(history_session.viewMut()));
    launch.capture(command.arguments(), command.restorable());
    const auto executable = std::string_view{command.arguments().front()};

    foreground.assign(utf8Prefix(executable.substr(executable.rfind('/') + 1), foreground_bytes));
    process_id = std::get<TerminalBody>(body).start(memory, command, settings);
  }

  Pane::Pane(ConcurrentMemory& memory, std::uint64_t identity, TabLocation tab, Command<ConcurrentMemory>& command, TerminalSize size)
      : id(identity),
        location(tab),
        cwd(memory, command.cwd()),
        launch(memory),
        restored_final_message(memory),
        extent(size),
        body(std::in_place_type<NvimBody>, memory, size) {
    randomBytes(std::as_writable_bytes(history_session.viewMut()));
    foreground.assign("nvim");
    // What a restored session starts it with again.
    launch.capture(command.arguments(), command.restorable());
    process_id = std::get<NvimBody>(body).start(command, size);
  }

  Pane::Pane(ConcurrentMemory& memory, std::uint64_t identity, TabLocation tab, Explorer explorer)
      : id(identity),
        location(tab),
        cwd(memory, explorer.directory),
        launch(memory),
        restored_final_message(memory),
        extent(explorer.size),
        foreground_shell(false),
        body(std::in_place_type<ExplorerBody>, memory) {
    using namespace std::string_view_literals;

    randomBytes(std::as_writable_bytes(history_session.viewMut()));
    foreground.assign("explorer");
    // What a session written to disk names it by, as a pane that runs a program is named by its
    // arguments.
    launch.restore("explorer\0"sv, 1);
  }

  Pane::Pane(ConcurrentMemory& memory, std::uint64_t identity, TabLocation tab, Html html)
      : id(identity),
        location(tab),
        cwd(memory, html.directory),
        launch(memory),
        restored_final_message(memory),
        extent(html.size),
        foreground_shell(false),
        body(std::in_place_type<HtmlBody>, html.document) {
    randomBytes(std::as_writable_bytes(history_session.viewMut()));
    foreground.assign("html");

    // What a session written to disk names it by: `html` and the document's id.
    constexpr std::string_view program{"html\0", 5};
    const auto document = html_tag::formatId(html.document);
    ds::Array<char, program.size() + html_tag::id_characters + 1> arguments{};

    std::ranges::copy(program, arguments.viewMut().begin());
    std::ranges::copy(document.view(), arguments.viewMut().subspan(program.size()).begin());
    launch.restore(std::string_view{arguments.data(), arguments.size()}, 2);
  }

  PaneKind Pane::kind() const noexcept {
    auto kind = PaneKind::terminal;

    visitPane(*this, [&]<typename Body>(const Body& /*body*/) {
      kind = Body::pane_kind;
    });

    return kind;
  }

  namespace {

    // The user this runtime runs as, and the shells it starts with it: looked up once.
    std::string_view localUser() {
      static const auto user = [] {
        constexpr std::size_t record_bytes = 4096;
        FixedText<max_block_user_bytes> name;
        passwd record{};
        passwd* found = nullptr;
        ds::Array<char, record_bytes> storage{};

        [[tbc::unsafe("getpwuid_r fills record, keeps its texts within the storage.size() bytes of storage, and writes found")]] const bool known = ::getpwuid_r(::geteuid(), &record, storage.dataMut(), storage.size(), &found) == 0 && found != nullptr;
        if (known && found->pw_name != nullptr) {
          name.assign(std::string_view{found->pw_name}.substr(0, max_block_user_bytes));
        }

        return name;
      }();

      return user.view();
    }

  }

  bool read(PaneRef<TerminalBody> pane, TerminalBody::ReadMode mode) {
    const bool open = pane.body.read(mode, pane.core.git.repository ? pane.core.git.branch.view() : std::string_view{});

    pane.core.output_closed = pane.core.output_closed || !open;
    return open;
  }

  bool read(PaneRef<NvimBody> pane) {
    const auto ended = pane.body.read();

    pane.core.output_closed = pane.core.output_closed || ended == NvimBody::Read::closed;
    return ended == NvimBody::Read::open;
  }

  void enqueueInput(PaneRef<TerminalBody> pane, std::span<const Byte> bytes) {
    pane.body.enqueueInput(bytes);
    ++pane.core.input_revision;
  }

  void resize(PaneRef<TerminalBody> pane, TerminalSize size) {
    if (pane.body.resize(size)) {
      pane.core.extent = size;
    }
  }

  void resize(PaneRef<NvimBody> pane, TerminalSize size) {
    if (pane.core.extent == size) {
      return;
    }

    pane.core.extent = size;
    pane.body.editor.resize({.columns = size.cols, .rows = size.rows});
  }

  void resize(PaneRef<ExplorerBody> pane, TerminalSize size) noexcept {
    pane.core.extent = size;
  }

  void resize(PaneRef<HtmlBody> pane, TerminalSize size) noexcept {
    pane.core.extent = size;
  }

  void requestClose(Pane& pane) noexcept {
    if (pane.close_requested) {
      return;
    }

    pane.close_requested = true;
    visitPane(pane, [](auto& body) {
      body.endProgram();
    });

    // An explorer or a document has no program whose output would close: it ends when it is
    // asked to.
    if (pane.as<ExplorerBody>() != nullptr || pane.as<HtmlBody>() != nullptr) {
      pane.output_closed = true;
    }
  }

  ds::Option<int> reapProcess(Pane& pane) noexcept {
    ds::Option<int> status;

    visitPane(pane, [&]<typename Body>(Body& kind) {
      if constexpr (std::same_as<Body, ExplorerBody> || std::same_as<Body, HtmlBody>) {
        // No process to wait for: it ended, well, once its pane was closed.
        if (pane.close_requested) {
          status = 0;
        }
      } else {
        status = kind.process.getMut().reap();
      }
    });

    return status;
  }

  void signalProcess(const Pane& pane, int number) noexcept {
    visitPane(pane, [&]<typename Body>(const Body& kind) {
      if constexpr (!std::same_as<Body, ExplorerBody> && !std::same_as<Body, HtmlBody>) {
        kind.process->signal(number);
      }
    });
  }

  namespace {

    ProgramTitle titleOf(const TerminalBody& pane) noexcept {
      const auto& effects = pane.terminal.effects();

      return {.text = effects.title(), .revision = effects.title_revision};
    }

    ProgramTitle titleOf(const NvimBody& pane) noexcept {
      const auto& screen = pane.editor.screen();

      return {.text = screen.title(), .revision = screen.titleAt()};
    }

    // An explorer has no program to give it a title.
    ProgramTitle titleOf(const ExplorerBody& /*pane*/) noexcept {
      return {};
    }

    // Nor has a document: the window names its pane by the page's title.
    ProgramTitle titleOf(const HtmlBody& /*pane*/) noexcept {
      return {};
    }

  }

  ProgramTitle programTitle(const Pane& pane) noexcept {
    ProgramTitle title;

    visitPane(pane, [&](const auto& kind) {
      title = titleOf(kind);
    });

    return title;
  }

  ExplorerBody::ExplorerBody(ConcurrentMemory& memory)
      : kept_(memory) {}

  void ExplorerBody::keep(const ExplorerLayout& layout) {
    if (layout.windows.empty() || layout.current >= layout.windows.size()) {
      throw RequestError{FailureCode::invalid_request, "An explorer has a window, and its current one is one of them"};
    }

    // The pane it is of is the pane that holds it: the bytes name none.
    const KeepExplorer kept{.pane_id = 1, .layout = layout};

    kept_.resize(Codec::encodedSize(kept));
    static_cast<void>(Codec::encode(kept, kept_.viewMut()));
  }

  std::span<const Byte> ExplorerBody::kept() const noexcept {
    return kept_.view();
  }

  void ExplorerBody::endProgram() noexcept {}

  HtmlBody::HtmlBody(std::uint64_t document) noexcept
      : document_(document) {}

  std::uint64_t HtmlBody::document() const noexcept {
    return document_;
  }

  void HtmlBody::endProgram() noexcept {}

  ds::Option<HtmlPane> htmlPane(const Pane& pane) noexcept {
    const auto* html = pane.as<HtmlBody>();
    if (html == nullptr) {
      return ds::none;
    }

    return HtmlPane{.pane_id = pane.id, .id = html->document()};
  }

  NvimBody::NvimBody(ConcurrentMemory& memory, TerminalSize size)
      // Neovim leaves its command line, its completion menu, its messages and its tabs to the
      // client, which draws each natively.
      : editor(memory, {.columns = size.cols, .rows = size.rows}, {.command_line = true, .completion = true, .messages = true, .tabs = true}),
        clipboard(memory) {}

  pid_t NvimBody::start(Command<ConcurrentMemory>& command, TerminalSize size) {
    [[tbc::unsafe("command.specification points at command's own Strings, each followed by a NUL, and at its null-ended pointer arrays, all alive through the call")]] {
      process.emplace(command.specification(size));
    }

    return process->processId();
  }

  NvimBody::Read NvimBody::read() {
    ds::Array<Byte, read_buffer_size> buffer; // NOLINT(cppcoreguidelines-pro-type-member-init): the read path reads only the bytes read(2) wrote

    for (unsigned attempt = 0; attempt < read_burst; ++attempt) {
      [[tbc::unsafe("read writes at most buffer.size() bytes into buffer")]] const auto count = ::read(process->output(), buffer.dataMut(), buffer.size());
      if (count < 0) {
        // Nothing more for now is not an end: the pipe stays open.
        return socketWouldBlock(sys::lastError()) || sys::lastError() == EINTR ? Read::open : Read::failed;
      }

      if (count == 0 || !editor.receive(buffer.view().first(static_cast<std::size_t>(count)))) {
        return Read::closed;
      }
    }

    return Read::open;
  }

  bool NvimBody::readErrors() noexcept {
    constexpr std::size_t drained_bytes = 4096;
    ds::Array<Byte, drained_bytes> buffer; // NOLINT(cppcoreguidelines-pro-type-member-init): what is read is dropped
    [[tbc::unsafe("read writes at most buffer.size() bytes into buffer")]] const auto count = ::read(process->error(), buffer.dataMut(), buffer.size());

    return count > 0 || (count < 0 && (socketWouldBlock(sys::lastError()) || sys::lastError() == EINTR));
  }

  void NvimBody::write() {
    const auto bytes = editor.pending();
    if (bytes.empty() || process->input() < 0) {
      return;
    }

    [[tbc::unsafe("bytes is the editor's pending span, and write reads at most bytes.size() bytes of it")]] const auto count = ::write(process->input(), bytes.data(), bytes.size());
    if (count > 0) {
      editor.written(static_cast<std::size_t>(count));
      return;
    }

    if (count < 0 && (socketWouldBlock(sys::lastError()) || sys::lastError() == EINTR)) {
      return;
    }

    throw std::system_error{count < 0 ? sys::lastError() : EIO, std::generic_category(), "Editor write failed"};
  }

  bool NvimBody::hasInput() const noexcept {
    return !editor.pending().empty() && process->input() >= 0;
  }

  void NvimBody::endProgram() noexcept {
    // Neovim leaves on the signal, keeping what was not written in its swap files, and the
    // signal reaches what it started. Its descriptors stay open until the pane is removed: the
    // poller that watches them is the pane service's to tell.
    process->signal(SIGTERM);
  }

  TerminalBody::TerminalBody(ConcurrentMemory& memory, std::uint64_t identity, const Command<ConcurrentMemory>& command, const PaneLaunch& settings)
      : pty_responses(std::allocate_shared<PtyResponseQueue>(AllocatorRef<PtyResponseQueue, ConcurrentMemory>{memory})),
        observer(std::allocate_shared<PaneObserver>(AllocatorRef<PaneObserver, ConcurrentMemory>{memory}, memory, settings.size, command.cwd(), false, settings.shell ? ds::Option{settings.shell->token} : ds::none)),
        media(std::allocate_shared<PaneMedia>(AllocatorRef<PaneMedia, ConcurrentMemory>{memory}, memory, settings.media_budget, settings.graphics, settings.size, pty_responses)),
        input(memory, input_limit),
        terminal(memory, settings.size, TerminalPurpose::separate_media, pty_responses, GraphicsQueryResources{settings.graphics, settings.media_budget, &media->queryUsage()}),
        scrollback_rows(memory) {
    input.reserve(input_limit);
    terminal.attachMedia(*media);
    shell_state.pane_id = identity;
  }

  pid_t TerminalBody::start(ConcurrentMemory& memory, Command<ConcurrentMemory>& command, const PaneLaunch& settings) {
    [[tbc::unsafe("command.specification points at command's own Strings, each followed by a NUL, and at its null-ended pointer arrays, all alive through the call")]] {
      process.emplace(command.specification(settings.size));
    }

    if (settings.shell) {
      shell_zones.emplace(memory, command.cwd(), settings.shell->token);
      blocks.emplace(memory, terminal);
      shell_state.shell = settings.shell->shell;
      local_shell = settings.shell->shell;
      shell_revision = 1;
      observeShell();
    }

    return process->processId();
  }

  ssize_t TerminalBody::ResponseWriter::operator()(int descriptor, std::span<const iovec> vectors) const {
    // ResponseWriter is private to TerminalBody, whose write is its only caller.
    [[tbc::unsafe("write builds each vector over a message of the batch it peeked, which the queue keeps until write consumes it, and passes at most message_capacity of them")]] {
      return ::writev(descriptor, vectors.data(), static_cast<int>(vectors.size()));
    }
  }

  bool TerminalBody::read(ReadMode mode, std::string_view branch) {
    constexpr std::size_t batch_byte_limit = std::size_t{64} * 1024;
    constexpr unsigned batch_read_limit = 8;
    ds::Array<Byte, read_buffer_size> buffer; // NOLINT(cppcoreguidelines-pro-type-member-init): the PTY read path reads only the bytes read(2) wrote
    std::size_t batch_bytes = 0;
    const unsigned read_limit = mode == ReadMode::burst ? batch_read_limit : 1;
    // Read the shell's state once per call, after the output that may have changed it.
    const auto observed = [this](bool result, std::size_t read_bytes) {
      if (read_bytes != 0) {
        observeShell();
        terminal.followScrollback();
        if (blocks) {
          blocks.getMut().follow();
        }
      }

      return result;
    };

    for (unsigned attempt = 0; attempt < read_limit && batch_bytes < batch_byte_limit; ++attempt) {
      const auto capacity = std::min(buffer.size(), batch_byte_limit - batch_bytes);
      if (terminal.hasPendingControl() || media->holdsRead(capacity)) {
        TELAR_DIAGNOSTIC(media->noteHeldRead());
        return observed(true, batch_bytes);
      }

      [[tbc::unsafe("read writes at most capacity bytes, at most buffer.size(), into buffer")]] const auto count = ::read(process->descriptor(), buffer.dataMut(), capacity);
      if (count > 0 && echo_sent) {
        timeLink(std::chrono::steady_clock::now() - *std::exchange(echo_sent, ds::none));
      }

      if (count > 0) {
        const auto bytes = std::span<const Byte>{buffer}.first(static_cast<std::size_t>(count));

        ingest(bytes, batch_bytes != 0, branch);
        batch_bytes += bytes.size();
        continue;
      }

      if (count < 0 && socketWouldBlock(sys::lastError())) {
        return observed(true, batch_bytes);
      }

      terminal.abortControl();
      return observed(false, batch_bytes);
    }

    return observed(true, batch_bytes);
  }

  void TerminalBody::ingest(std::span<const Byte> bytes, [[maybe_unused]] bool folded, std::string_view branch) {
    TELAR_DIAGNOSTIC(recordRead(bytes.size(), folded));
    const auto in_foreground = needs_foreground_observation ? shellForeground() : ds::none;

    expireProgress(in_foreground);
    // Bytes the observer has no room for drop what it holds: it starts again from this screen.
    if (observer->overflows(bytes.size())) {
      observer->resynced(terminal.drawScreen(observer->resyncRoom(bytes.size())).size());
    }

    observer->bytes(ObservationKind::output, bytes, in_foreground);
    TELAR_DIAGNOSTIC(diagnostics::TimedScope timing{counters == nullptr ? nullptr : &counters->ingest});
    TerminalFeed feed{.terminal = terminal, .media = *media};

    if (!shell_zones) {
      feed(bytes);
      return;
    }

    std::size_t fed = 0;
    const auto before = shell_state.commands;

    {
      CommandBlockFeed<TerminalFeed> marks{blocks.getMut(), bytes, feed, fed, std::chrono::steady_clock::now(), CommandPlace{.user = localUser(), .branch = branch}};
      ShellCompletions completions{.state = shell_state, .blocks = marks};

      shell_zones.getMut().feed(bytes, ObservationTime(), completions);
    }

    shell_revision += static_cast<std::uint64_t>(shell_state.commands != before);
    feed(bytes.subspan(fed));
  }

  void TerminalBody::TerminalFeed::operator()(std::span<const Byte> bytes) {
    terminal.feed(bytes, media);
  }

  void TerminalBody::observeShell() noexcept {
    if (!shell_zones) {
      return;
    }

    auto next = shell_state;

    next.phase = ShellPhase::unknown;
    if (shell_zones->editing()) {
      next.phase = ShellPhase::prompt;
    } else if (shell_zones->running()) {
      next.phase = ShellPhase::running;
    }

    next.remote = shell_zones->remote();
    next.host = shell_zones->remoteHost();
    next.directory = shell_zones->remoteDirectory();
    if (!next.remote) {
      next.link_ms = 0;
      link_average_ms = 0;
      echo_sent.reset();
    }

    next.shell = next.remote && shell_zones->remoteShell() != IntegratedShell::none ? shell_zones->remoteShell() : local_shell;
    const auto group = process->foregroundProcessGroup();

    next.shell_foreground = group && *group == process->processId();
    termios settings{};
    [[tbc::unsafe("tcgetattr fills settings, a termios of this frame")]] const bool described = ::tcgetattr(process->descriptor(), &settings) == 0;
    if (described) {
      const std::span controls{std::as_const(settings.c_cc)};
      const auto character = [&](std::size_t index) {
        return controls[index] == _POSIX_VDISABLE ? Byte{0} : static_cast<Byte>(controls[index]);
      };

      const auto local = [&](int flag) {
        return (settings.c_lflag & static_cast<decltype(settings.c_lflag)>(flag)) != 0;
      };

      next.canonical = local(ICANON);
      next.echo = local(ECHO);
      next.signal_keys = local(ISIG);
      next.interrupt = character(VINTR);
      next.quit = character(VQUIT);
      next.suspend = character(VSUSP);
      next.end_of_file = character(VEOF);
    }

    if (next != shell_state) {
      shell_state = next;
      ++shell_revision;
    }
  }

  bool TerminalBody::hasInput() const noexcept {
    return !input.empty() || !pty_responses->empty();
  }

  void TerminalBody::endProgram() noexcept {
    process->shutdown();
  }

  void TerminalBody::enqueueInput(std::span<const Byte> bytes) {
    input.append(bytes);
#if TELAR_DIAGNOSTICS
    if (counters != nullptr) {
      diagnostics::accumulate(counters->input_events);
      diagnostics::accumulate(counters->input_bytes, bytes.size());
    }
#endif

    observer->bytes(ObservationKind::input, bytes, shellForeground());
    if (shell_zones) {
      shell_zones.getMut().input(bytes);
    }

    needs_foreground_observation = true;
  }

  void TerminalBody::submitCommand(std::span<const Byte> text) {
    observer->bytes(ObservationKind::command, text, shellForeground());
    if (blocks) {
      blocks.getMut().submitCommand(text);
    }
  }

  void TerminalBody::resumeControl() {
    terminal.resumeControl(*media);
  }

  bool TerminalBody::resize(TerminalSize size) {
    if (terminal.hasSize(size)) {
      return false;
    }

    terminal.resize(size, *media);
    if (blocks) {
      blocks.getMut().follow(true);
    }

    process.getMut().resize(size);
    observer->resize(size);
    media->resize(size);
    return true;
  }

  ds::Option<bool> TerminalBody::shellForeground() const noexcept {
    if (shell_markers) {
      return ds::none;
    }

    const auto group = process->foregroundProcessGroup();

    return group ? ds::Option<bool>{*group == process->processId()} : ds::none;
  }

  ds::Option<std::int32_t> Pane::exitCode() const noexcept {
    return exit_status ? ds::Option{shellExitCode(*exit_status)} : ds::none;
  }

  void TerminalBody::ShellCompletions::complete(CommandCompletion completion) noexcept {
    ++state.commands;
    state.status = completion.exit_code.valueOr(0);
  }

  void TerminalBody::ShellCompletions::mark(CommandMark mark) {
    blocks.mark(mark);
  }

  void TerminalBody::timeLink(std::chrono::steady_clock::duration elapsed) noexcept {
    constexpr double longest_ms = 5000;
    // The average keeps most of its past, and clients hear of a change of a tenth or more.
    constexpr double previous_weight = 0.7;
    constexpr double sample_weight = 0.3;
    constexpr std::uint32_t change_divisor = 10;
    const auto sample = std::chrono::duration<double, std::milli>(elapsed).count();
    if (!shell_state.remote || sample > longest_ms) {
      return;
    }

    // No sample is negative, so an average of zero is one not taken yet.
    link_average_ms = link_average_ms <= 0 ? sample : (link_average_ms * previous_weight) + (sample * sample_weight);
    const auto shown = static_cast<std::uint32_t>(std::max(1.0, std::round(link_average_ms)));
    const auto published = shell_state.link_ms;
    if (published == 0 || std::max(shown, published) - std::min(shown, published) >= std::max<std::uint32_t>(2, published / change_divisor)) {
      shell_state.link_ms = shown;
      ++shell_revision;
    }
  }

  void TerminalBody::expireProgress(ds::Option<bool> shell_foreground) noexcept {
    if (terminal.effects().progress_state == PaneProgressState::remove) {
      return;
    }

    if (!shell_foreground) {
      const auto group = process->foregroundProcessGroup();

      shell_foreground = group && *group == process->processId();
    }

    if (*shell_foreground) {
      terminal.effectsMut().setProgress(PaneProgressState::remove, ds::none);
    }
  }

#if TELAR_DIAGNOSTICS
  void TerminalBody::recordRead(std::size_t size, bool folded) noexcept {
    if (counters == nullptr) {
      return;
    }

    diagnostics::accumulate(counters->pty_events);
    diagnostics::accumulate(counters->pty_bytes, size);
    diagnostics::accumulate(counters->folded_pty_events, static_cast<std::uint64_t>(folded));
  }
#endif

  Tab::Tab(ConcurrentMemory& memory, std::uint64_t identity, std::string_view name)
      : id(identity),
        label(memory, name),
        panes(memory) {
    panes.reserve(reserved_panes);
  }

  Workspace::Workspace(ConcurrentMemory& memory, WorkspaceSpec spec)
      : id(spec.id),
        path(memory, spec.path),
        name(memory, spec.name),
        tabs(memory) {
    tabs.reserve(reserved_tabs);
  }

  Tab* Workspace::tabMut(std::uint64_t tab_id) noexcept {
    for (auto& entry : tabs.viewMut()) {
      if (entry.id == tab_id) {
        return &entry;
      }
    }

    return nullptr;
  }

  const Tab* Workspace::tab(std::uint64_t tab_id) const noexcept {
    for (const auto& entry : tabs) {
      if (entry.id == tab_id) {
        return &entry;
      }
    }

    return nullptr;
  }

  std::string_view Workspace::displayName() const noexcept {
    if (!name.empty()) {
      return name;
    }

    std::string_view directory = path;

    while (directory.size() > 1 && directory.back() == '/') {
      directory.remove_suffix(1);
    }

    auto basename = directory;

    basename.remove_prefix(directory.rfind('/') + 1);

    return utf8Prefix(basename.empty() ? directory : basename, display_name_bytes);
  }

  Worktree::Worktree(ConcurrentMemory& memory, std::uint64_t identity, const RegisterWorktree& request)
      : id(identity),
        source(request.source),
        created_by(request.created_by),
        coordinator(request.coordinator),
        origin(request.origin),
        path(memory, request.path) {
    branch.assign(request.branch);
    base.assign(request.base);
    title.assign(request.title);
    brief.assign(request.brief);
    dispatched_from.assign(request.dispatched_from);
  }

  WorktreeListEntry Worktree::entry() const noexcept {
    return {.worktree = id, .source = source, .workspace = workspace, .created_by = created_by, .origin = origin, .state = state, .path = path, .branch = branch.view(), .base = base.view(), .title = title.view(), .brief = brief.view(), .dispatched_from = dispatched_from.view(), .coordinator = coordinator, .diff_added = diff_added, .diff_removed = diff_removed, .diff_files = diff_files, .commits_ahead = commits_ahead, .command_label = command_label.view(), .command_state = command_state, .command_exit = command_exit};
  }

  Worktrees::Worktrees(ConcurrentMemory& memory)
      : memory_(memory),
        entries_(memory) {}

  WorktreeRegistered Worktrees::registerEntry(const RegisterWorktree& request, std::uint64_t restored_identity) {
    for (auto* entry : entries_.items()) {
      if (entry == nullptr || entry->path != request.path) {
        continue;
      }

      if (!request.title.empty()) {
        entry->title.assign(request.title);
      }

      if (!request.brief.empty()) {
        entry->brief.assign(request.brief);
      }

      if (request.coordinator) {
        entry->coordinator = request.coordinator;
      }

      ++revision_;
      return {.request_id = request.request_id, .worktree = entry->id, .created = false};
    }

    if (request.origin == WorktreeOrigin::external && entries_.size() >= capacity - reserved_for_telar) {
      throw RequestError{FailureCode::resource_limit, "Worktree limit reached"};
    }

    const auto identity = restored_identity == 0 ? entries_.nextId() : restored_identity;
    auto entry = ds::makeBox<Worktree>(memory_, memory_, identity, request);

    entries_.insert(identity, std::move(entry));
    ++revision_;
    return {.request_id = request.request_id, .worktree = identity, .created = true};
  }

  Worktree* Worktrees::find(std::uint64_t identity) noexcept {
    return entries_.find(identity);
  }

  std::span<Worktree* const> Worktrees::items() const noexcept {
    return entries_.items();
  }

  void Worktrees::remove(std::uint64_t identity) noexcept {
    entries_.erase(identity);
    ++revision_;
  }

  void Worktrees::changed() noexcept {
    ++revision_;
  }

  Worktree* Worktrees::containing(std::string_view path) noexcept {
    Worktree* selected = nullptr;

    for (auto* entry : entries_.items()) {
      if (entry == nullptr || !path.starts_with(entry->path)) {
        continue;
      }

      const auto length = entry->path.size();
      if (path.size() != length && path[length] != '/' && entry->path.view().back() != '/') {
        continue;
      }

      if (selected == nullptr || length > selected->path.size()) {
        selected = entry;
      }
    }

    return selected;
  }

  std::uint64_t Worktrees::sourceFor(std::uint64_t workspace) const noexcept {
    for (const auto* entry : entries_.items()) {
      if (entry != nullptr && entry->workspace == workspace) {
        return entry->source;
      }
    }

    return workspace;
  }

  tbc::val_a<const ConfigureTerminalColors*> ownerColors(const WorkspaceStore& workspaces, tbc::ref_a<Clients> clients, std::uint64_t workspace) noexcept {
    const auto* found = workspaces.find(workspace);
    const auto* owner = found != nullptr && found->geometry_client ? clients.find(*found->geometry_client) : nullptr;

    return owner == nullptr ? nullptr : &owner->colors;
  }

  bool tabHeld(const Clients& clients, TabLocation location) noexcept {
    return std::ranges::any_of(clients.items(), [&](const ClientSession* client) {
      return client != nullptr && !client->connection.flags().closing && client->held_tabs.contains(location);
    });
  }

  tbc::val_a<Pane*> findPane(tbc::mut_a<PaneStore> panes, PaneKey key) noexcept {
    auto* pane = panes.find(key.id);

    return pane != nullptr && pane->generation == key.generation ? pane : nullptr;
  }

  tbc::val_a<const Pane*> findPane(tbc::ref_a<PaneStore> panes, PaneKey key) noexcept {
    const auto* pane = panes.find(key.id);

    return pane != nullptr && pane->generation == key.generation ? pane : nullptr;
  }

  tbc::val_a<Pane*> livePane(tbc::mut_a<PaneStore> panes, PaneKey key) noexcept {
    auto* pane = findPane(panes, key);

    return pane != nullptr && !pane->exit_status && !pane->close_requested ? pane : nullptr;
  }

  tbc::val_a<const Pane*> livePane(tbc::ref_a<PaneStore> panes, PaneKey key) noexcept {
    const auto* pane = findPane(panes, key);

    return pane != nullptr && !pane->exit_status && !pane->close_requested ? pane : nullptr;
  }

  tbc::val_a<PaneRef<TerminalBody>> requireTerminal(tbc::mut_a<Pane> pane) {
    const auto terminal = asTerminal(&pane);
    if (!terminal) {
      throw RequestError{FailureCode::unsupported_pane_kind, "This pane is not a terminal"};
    }

    return *terminal;
  }

  tbc::val_a<PaneRef<NvimBody>> requireNvim(tbc::mut_a<PaneStore> panes, std::uint64_t identity) {
    auto* pane = panes.find(identity);
    if (pane == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane does not exist"};
    }

    const auto editor = asNvim(pane);
    if (!editor) {
      throw RequestError{FailureCode::unsupported_pane_kind, "This pane is not an editor"};
    }

    return *editor;
  }

  tbc::val_a<ds::Option<ExplorerKept>> explorerKept(tbc::ref_a<Pane> pane, tbc::mut_a<ExplorerScratch> scratch) {
    const auto* explorer = pane.as<ExplorerBody>();
    if (explorer == nullptr || explorer->kept().empty()) {
      return ds::none;
    }

    DecodeStorage storage{scratch.viewMut()};

    return ExplorerKept{.pane_id = pane.id, .layout = Codec::decode<KeepExplorer>(explorer->kept(), storage).layout};
  }

  tbc::val_a<PaneRef<ExplorerBody>> requireExplorer(tbc::mut_a<PaneStore> panes, std::uint64_t identity) {
    auto* pane = panes.find(identity);
    if (pane == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane does not exist"};
    }

    const auto explorer = asExplorer(pane);
    if (!explorer) {
      throw RequestError{FailureCode::unsupported_pane_kind, "This pane is not an explorer"};
    }

    return *explorer;
  }

  tbc::mut_a<Pane> requirePane(tbc::mut_a<PaneStore> panes, std::uint64_t identity) {
    auto* pane = panes.find(identity);
    if (pane == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane does not exist"};
    }

    return *pane;
  }

  tbc::mut_a<Pane> requirePaneGeneration(tbc::mut_a<PaneStore> panes, std::uint64_t identity, std::uint64_t generation) {
    auto& pane = requirePane(panes, identity);

    if (generation != 0 && findPane(panes, {.id = identity, .generation = generation}) == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane generation no longer exists"};
    }

    return pane;
  }

  tbc::ref_a<Pane> requirePane(tbc::ref_a<PaneStore> panes, std::uint64_t identity) {
    const auto* pane = panes.find(identity);
    if (pane == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane does not exist"};
    }

    return *pane;
  }

  tbc::ref_a<Pane> requirePaneGeneration(tbc::ref_a<PaneStore> panes, std::uint64_t identity, std::uint64_t generation) {
    const auto& pane = requirePane(panes, identity);

    if (generation != 0 && findPane(panes, {.id = identity, .generation = generation}) == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane generation no longer exists"};
    }

    return pane;
  }

  tbc::val_a<PaneRef<TerminalBody>> requireTerminal(tbc::mut_a<PaneStore> panes, std::uint64_t identity) {
    return requireTerminal(requirePane(panes, identity));
  }

  tbc::val_a<PaneRef<TerminalBody>> requireTerminalGeneration(tbc::mut_a<PaneStore> panes, std::uint64_t identity, std::uint64_t generation) {
    return requireTerminal(requirePaneGeneration(panes, identity, generation));
  }

  tbc::mut_a<Pane> requireReporterPane(tbc::mut_a<PaneStore> panes, const ClientSession& client, PaneKey key) {
    auto* pane = findPane(panes, key);
    if (pane == nullptr || pane->exit_status) {
      throw RequestError{FailureCode::pane_not_found, "Pane not found"};
    }

    if (!verifiedFor(client, *pane)) {
      throw RequestError{FailureCode::foreign_process, "The report does not come from this pane's agent"};
    }

    return *pane;
  }

  RuntimeModel::RuntimeModel(ConcurrentMemory& memory, GraphicsLimits graphics)
      : graphics_limits(graphics),
        editor_frames(memory),
        media_budget(graphics.global_bytes),
        panes(memory),
        workspaces(memory),
        worktrees(memory) {}

  ClientLayouts::ClientLayouts(ConcurrentMemory& memory)
      : records_(memory),
        places_(memory) {
    records_.reserve(maximum_identities);
  }

  void ClientLayouts::keepPlaces(const KeepPlaces& places) {
    std::size_t bytes = 0;

    for (const auto& kept : places.places) {
      const auto letter = static_cast<char>(kept.letter);
      const bool marks = (letter >= 'a' && letter <= 'z') || (letter >= 'A' && letter <= 'Z');
      if (!marks && kept.letter != 0) {
        return;
      }

      bytes += kept.machine.size() + kept.root.size() + kept.selected.size();
    }

    if (bytes > FileLimits::places_bytes || places.jump > places.places.size()) {
      return;
    }

    places_.resize(Codec::encodedSize(places));
    static_cast<void>(Codec::encode(places, places_.viewMut()));
    ++clock_;
  }

  void ClientLayouts::publishPlaces(std::uint64_t request, ClientSession& client) const {
    if (places_.empty()) {
      client.connection.send(PlacesKept{.request_id = request});
      return;
    }

    ds::Array<Byte, FileLimits::maximum_places * sizeof(KeptPlace)> scratch; // NOLINT(cppcoreguidelines-pro-type-member-init): the decoder writes the places it hands back, so zeroing them first would be waste
    DecodeStorage storage{scratch.viewMut()};
    const auto kept = Codec::decode<KeepPlaces>(places_.view(), storage);

    client.connection.send(PlacesKept{.request_id = request, .places = kept.places, .jump = kept.jump});
  }

  std::span<const Byte> ClientLayouts::places() const noexcept {
    return places_.view();
  }

  void ClientLayouts::retain(const RuntimeModel& model, std::uint64_t identity, const UpdateClientLayout& update) {
    if (identity == 0) {
      throw RequestError{FailureCode::invalid_request, "Client layout requires a subscribed identity"};
    }

    bool active_valid = false;

    for (const auto& tab : update.tabs) {
      if (sameLocation(tab.location, update.active_tab)) {
        active_valid = current(model, tab);
      }
    }

    if (!active_valid) {
      return;
    }

    auto* existing = find(identity);
    Record replacement;

    replacement.identity = identity;
    replacement.last_used = clock_ + 1;
    replacement.sidebar_visible = update.sidebar_visible;
    replacement.sidebar_width = update.sidebar_width;
    replacement.workspace_list_collapsed = update.workspace_list_collapsed;
    replacement.active_tab = update.active_tab;

    if (existing != nullptr) {
      for (std::size_t index = 0; index < existing->tab_count; ++index) {
        auto tab = existing->tabAt(index);
        if (!current(model, tab) || std::ranges::any_of(update.tabs, [&](const auto& incoming) {
              return current(model, incoming) && sameLocation(incoming.location, tab.location);
            })) {
          continue;
        }

        if (std::ranges::any_of(update.tabs, [&](const auto& incoming) {
              return incoming.workspace_active && sameWorkspace(incoming.location.workspace, tab.location.workspace) && current(model, incoming);
            })) {
          tab.workspace_active = false;
        }

        replacement.append(tab);
      }
    }

    for (const auto& tab : update.tabs) {
      if (current(model, tab)) {
        replacement.append(tab);
      }
    }

    if (existing == nullptr) {
      if (records_.size() < maximum_identities) {
        records_.emplace();
        existing = &records_.backMut();
      } else {
        existing = &*std::ranges::min_element(records_.viewMut(), {}, &Record::last_used);
      }
    }

    *existing = replacement;
    ++clock_;
  }

  void ClientLayouts::publish(const RuntimeModel& model, ClientSession& client) {
    auto* record = find(client.identity);
    if (record == nullptr) {
      client.connection.send(ClientLayoutSnapshot{});
      return;
    }

    ds::Array<ClientTabLayout, maximum_tabs> tabs;
    std::size_t count = 0;
    ds::Option<TabLocation> active;

    for (std::size_t index = 0; index < record->tab_count; ++index) {
      const auto tab = record->tabAt(index);
      if (!current(model, tab)) {
        continue;
      }

      tabs.atMut(count++) = tab;
      if (sameLocation(tab.location, record->active_tab)) {
        active = tab.location;
      }
    }

    record->last_used = ++clock_;
    client.connection.send(ClientLayoutSnapshot{
        .restored = true,
        .sidebar_visible = record->sidebar_visible,
        .sidebar_width = record->sidebar_width,
        .workspace_list_collapsed = record->workspace_list_collapsed,
        .active_tab = active,
        .tabs = std::span{tabs}.first(count),
    });
  }

  ds::Option<std::uint64_t> ClientLayouts::focusedPane(std::uint64_t identity) const noexcept {
    for (const auto& record : records_) {
      if (record.identity != identity) {
        continue;
      }

      for (std::size_t index = 0; index < record.tab_count; ++index) {
        const auto& tab = record.tabs[index];
        if (sameLocation(tab.location, record.active_tab)) {
          return tab.focused_pane;
        }
      }
    }

    return ds::none;
  }

  std::uint64_t ClientLayouts::revision() const noexcept {
    return clock_;
  }

  ClientTabLayout ClientLayouts::Record::tabAt(std::size_t index) const noexcept {
    const auto& tab = tabs[index];

    return ClientTabLayout{.location = tab.location, .focused_pane = tab.focused_pane, .fullscreen = tab.fullscreen, .workspace_active = tab.workspace_active, .nodes = std::span{nodes}.subspan(tab.node_start, tab.node_count)};
  }

  void ClientLayouts::Record::append(const ClientTabLayout& tab) {
    if (tab_count == maximum_tabs || tab.nodes.size() > maximum_nodes - node_count) {
      throw std::bad_alloc{};
    }

    tabs.atMut(tab_count++) = StoredTab{.location = tab.location, .focused_pane = tab.focused_pane, .fullscreen = tab.fullscreen, .workspace_active = tab.workspace_active, .node_start = static_cast<std::uint16_t>(node_count), .node_count = static_cast<std::uint16_t>(tab.nodes.size())};
    std::ranges::copy(tab.nodes, nodes.viewMut().subspan(node_count).begin());
    node_count += tab.nodes.size();
  }

  bool ClientLayouts::sameWorkspace(WorkspaceLocation left, WorkspaceLocation right) noexcept {
    return left.kind == right.kind && left.id == right.id;
  }

  bool ClientLayouts::sameLocation(TabLocation left, TabLocation right) noexcept {
    return sameWorkspace(left.workspace, right.workspace) && left.tab_id == right.tab_id;
  }

  bool ClientLayouts::current(const RuntimeModel& model, const ClientTabLayout& layout) noexcept {
    const auto* workspace = model.workspaces.find(layout.location.workspace.id);
    const auto* tab = workspace == nullptr ? nullptr : workspace->tab(layout.location.tab_id);
    if (layout.location.workspace.kind != WorkspaceLocation::Kind::workspace || tab == nullptr) {
      return false;
    }

    std::size_t pane_count = 0;

    for (const auto& node : layout.nodes) {
      const auto* leaf = std::get_if<ClientLayoutPane>(&node);
      if (leaf == nullptr) {
        continue;
      }

      if (model.panes.find(leaf->pane_id) == nullptr || std::ranges::find(tab->panes, leaf->pane_id) == tab->panes.end()) {
        return false;
      }

      ++pane_count;
    }

    return pane_count == tab->panes.size();
  }

  ClientLayouts::Record* ClientLayouts::find(std::uint64_t identity) noexcept {
    for (auto& record : records_.viewMut()) {
      if (record.identity == identity) {
        return &record;
      }
    }

    return nullptr;
  }

  void labelDirectory(FixedText<max_pane_directory_bytes>& label, std::string_view cwd) {
    const auto home = processHome();
    if (!home.empty() && cwd.starts_with(home) && (cwd.size() == home.size() || cwd[home.size()] == '/')) {
      ds::Array<char, max_pane_directory_bytes> shortened{'~'};
      const auto suffix = utf8Prefix(cwd.substr(home.size()), max_pane_directory_bytes - 1);

      std::ranges::copy(suffix, shortened.viewMut().subspan(1).begin());
      label.assign({shortened.data(), suffix.size() + 1});
      return;
    }

    label.assign(utf8Prefix(cwd, max_pane_directory_bytes));
  }

}
