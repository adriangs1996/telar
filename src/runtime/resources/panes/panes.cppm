module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.panes;

import std;
import telar.ghostty.vt;
import telar.tbc;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.base.diagnostics;
import telar.runtime.host.event_loop;
import telar.runtime.transport.connection;
import telar.platform.process;
import telar.runtime.traffic.proxy.client_configuration;
import telar.runtime.terminal.shell_integration;
import telar.runtime.terminal.text_reader;
import telar.base.text;
import telar.base.text.utf8;
import telar.wire.files;
import telar.wire.vocabulary;
import telar.wire.clipboard;
import telar.wire.nvim;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.platform.primitives;
import telar.runtime.diagnostics.line;
import telar.runtime.terminal.control;
import telar.client;
import telar.platform.events;
import telar.sys.posix;
import telar.config.runtime;
import telar.runtime.shell_events.event;
import telar.runtime.state.memory.slot_store;
import telar.runtime.nvim.editor;
import telar.base.ds;
import telar.runtime.resources.limits;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.clients;
import telar.base.memory.allocators;
import telar.runtime.state.memory.geometry_lease;

namespace telar::runtime {
  using namespace state::memory;
}

export {
  namespace telar::runtime::resources::panes {

    // The descriptors a pane's entries read: a terminal's pseudo-terminal, and the pipes of an
    // editor's Neovim (its output, its errors and its input).
    struct Pty {};

    struct Nvim {};

  }
}

export {
  namespace telar::runtime::resources::panes {

    std::string_view launchFailureCause(const std::exception& error) noexcept;

  }
}

export {
  namespace telar::runtime::resources::panes {

    struct LaunchOptions {
      std::string_view socket;
      ProxyClientConfiguration proxy;
      control::Policy control_policy{};
      // The installed shell integration scripts; empty leaves shells as they start.
      std::string_view shell_integration;
      // Whether an integrated shell's `ssh` brings the integration to the hosts it reaches.
      bool ssh_integration = false;
      // The runtime's private directory for the sockets of the connections that `ssh` shares;
      // empty shares none.
      std::string_view ssh_control;
      // Whether a pane turns on the plan tools an agent keeps off by default.
      bool agent_plans = true;
    };

  }
}

export {
  namespace telar::runtime::resources::panes {

    // Generic over the pane type of its caller; an empty observer importers inline away.
    struct IgnoreInput {
      template <typename PaneType>
      [[tbc::generic]] inline void operator()(const PaneType& /*pane*/, std::span<const Byte> /*bytes*/) const noexcept {}
    };

    // Where a pane launches, and how its terminal and shell start. `bare_prompt`: the client it is
    // for draws telar's editor, so its shell prints no prompt.
    struct Placement {
      const ConfigureTerminalColors* owner_colors = nullptr;
      bool bare_prompt = false;
      TabLocation location;
      TerminalSize size{};
    };

    // A client's attachment to a pane, by the ids of both.
    struct AttachmentKey {
      std::uint64_t client = 0;
      std::uint64_t pane = 0;
    };

  }

  namespace telar::runtime::resources {

    // Kept whole: tests instantiate it with their own fake Poller and History (launch_failure_test's
    // FailingPoller and QueuedHistory).
    template <EventLoop Poller, HistoryEventSink History = DiscardedHistory>
    class [[tbc::generic]] Panes {
    public:
      // The panes it launches keep the allocator, and the service keeps what it is given, all in region `a`.
      inline explicit Panes(tbc::mut_a<ConcurrentMemory> memory, tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits, tbc::val_a<panes::LaunchOptions> options, tbc::mut_a<History> history = discarded_history) // NOLINT(performance-unnecessary-value-param): taken by value, the label says the views the options hold live in region `a`; a reference would demand it of the options themselves
          : memory_(memory),
            poller_(poller),
            limits_(limits),
            history_(history),
            socket_path_(options.socket),
            proxy_(options.proxy),
            control_policy_(options.control_policy),
            shell_integration_(memory, options.shell_integration, options.ssh_integration, options.ssh_control),
            agent_plans_(options.agent_plans) {}

      // A new pane in a tab, in the colors of the workspace's geometry owner when there is one.
      inline tbc::val_a<PaneRef<TerminalBody>> launch(tbc::mut_a<RuntimeModel> model, const panes::Placement& placement, const Launch& launch) {
        const auto identity = allocateIdentity(model);

        if (launch.environment_mode != EnvironmentMode::inherit_runtime || !launch.environment.empty()) {
          throw RequestError{FailureCode::invalid_request, "custom pane environment is not supported"};
        }

        Command command{memory_, launch};

        return launchPrepared(model, placement, command, identity);
      }

      inline tbc::val_a<PaneRef<TerminalBody>> launch(tbc::mut_a<RuntimeModel> model, const panes::Placement& placement, Command<ConcurrentMemory>& command, std::uint64_t restored_identity = 0) {
        return launchPrepared(model, placement, command, allocateIdentity(model, restored_identity));
      }

      // A new editor pane in a tab: `launch` starts a Neovim with --embed, which the pane is the
      // only UI of, in the environment the editor gives it (resources::editor::nvimEnvironment).
      // Its output, its errors and its input are three descriptors of one pane.
      inline tbc::val_a<PaneRef<NvimBody>> launchEditor(tbc::mut_a<RuntimeModel> model, const panes::Placement& placement, const Launch& launch, std::uint64_t restored_identity = 0) {
        const auto identity = allocateIdentity(model, restored_identity);
        Command command{memory_, launch, CommandPurpose::configured_helper};

        identify(command, model, placement, identity);
        proxy_.apply(command);
        auto pane = ds::makeBox<Pane>(memory_, memory_, identity.id, placement.location, command, placement.size);

        pane.getMut().generation = identity.generation;
        const auto handle = model.panes.insert(identity.id, std::move(pane));

        ++model.panes.revision;
        try {
          auto inserted = requireNvim(model.panes, identity.id);

          inserted.core.event_identity = handle;
          if (handle > Poller::maximum_identity) {
            throw RequestError{FailureCode::resource_limit, "Pane event identity space exhausted"};
          }

          const auto token = Poller::template token<panes::Nvim>(handle);

          poller_.watch(inserted.body.process->output(), token);
          poller_.watch(inserted.body.process->error(), token);
          // The editor's colorscheme is its owner's theme, as a terminal's palette is.
          if (placement.owner_colors != nullptr) {
            inserted.body.editor.theme(*placement.owner_colors);
          }

          flushEditor(inserted);
        } catch (...) {
          if (const auto failed = asNvim(model.panes.find(identity.id))) {
            release(*failed);
          }

          model.panes.erase(identity.id);
          ++model.panes.revision;
          throw;
        }

        return requireNvim(model.panes, identity.id);
      }

      // A new explorer pane in a tab, with the windows `layout` gives it. It starts no program
      // and watches no descriptor.
      inline tbc::val_a<PaneRef<ExplorerBody>> launchExplorer(tbc::mut_a<RuntimeModel> model, const panes::Placement& placement, std::string_view directory, std::uint64_t restored_identity = 0) {
        const auto identity = allocateIdentity(model, restored_identity);
        auto pane = ds::makeBox<Pane>(memory_, memory_, identity.id, placement.location, Pane::Explorer{.directory = directory, .size = placement.size});

        pane.getMut().generation = identity.generation;
        const auto handle = model.panes.insert(identity.id, std::move(pane));

        ++model.panes.revision;
        auto inserted = requireExplorer(model.panes, identity.id);

        inserted.core.event_identity = handle;
        return inserted;
      }

      // A new html pane in a tab, which shows `document`. It starts no program and watches no
      // descriptor.
      inline tbc::val_a<PaneRef<HtmlBody>> launchHtml(tbc::mut_a<RuntimeModel> model, const panes::Placement& placement, std::string_view directory, std::uint64_t document, std::uint64_t restored_identity = 0) { // NOLINT(bugprone-easily-swappable-parameters): the document, then the identity a restored pane had, last as in every launch
        const auto identity = allocateIdentity(model, restored_identity);
        auto pane = ds::makeBox<Pane>(memory_, memory_, identity.id, placement.location, Pane::Html{.directory = directory, .document = document, .size = placement.size});

        pane.getMut().generation = identity.generation;
        const auto handle = model.panes.insert(identity.id, std::move(pane));

        ++model.panes.revision;
        auto inserted = *paneAs<HtmlBody>(model.panes.find(identity.id));

        inserted.core.event_identity = handle;
        return inserted;
      }

      // Writes what an editor queued for its Neovim, and asks to be woken while some is left.
      inline void flushEditor(PaneRef<NvimBody> pane) {
        if (pane.core.close_requested || pane.body.process->input() < 0) {
          return;
        }

        pane.body.write();
        const bool waiting = pane.body.hasInput();
        if (waiting != pane.core.write_interest) {
          pane.core.write_interest = waiting;
          poller_.writeInterest(pane.body.process->input(), Poller::template token<panes::Nvim>(pane.core.event_identity), waiting);
        }
      }

      // Hands the editor of a pane the client is attached to to `request`, which queues what the
      // client asked of Neovim, then writes it. A client that is not attached asks nothing, as
      // with a terminal's input; an editor that takes no more is closed.
      template <typename Request>
      inline void editorRequest(PaneStore& panes, const ClientSession& client, std::uint64_t pane_id, Request&& request) {
        if (client.attachment(pane_id) == nullptr) {
          return;
        }

        auto pane = requireNvim(panes, pane_id);
        if (pane.core.close_requested || pane.core.output_closed) {
          return;
        }

        pane.body.driver = client.id;
        try {
          if (!std::forward<Request>(request)(pane.body.editor)) {
            return;
          }

          flushEditor(pane);
        } catch (const std::exception&) {
          failEditor(pane);
        }
      }

      // Stops watching a descriptor of an editor that reached its end, and closes it.
      inline void closeEditorOutput(PaneRef<NvimBody> pane) noexcept {
        poller_.remove(pane.body.process->output());
        pane.body.process.getMut().closeOutput();
      }

      inline void closeEditorErrors(PaneRef<NvimBody> pane) noexcept {
        poller_.remove(pane.body.process->error());
        pane.body.process.getMut().closeError();
      }

      // An editor that cannot go on: what it wrote was refused, or its input broke.
      inline void failEditor(PaneRef<NvimBody> pane) noexcept {
        if (pane.body.process->output() >= 0) {
          closeEditorOutput(pane);
        }

        pane.core.output_closed = true;
        endEditor(pane);
      }

      // Asks an editor's Neovim to leave, as closing its pane does.
      inline void endEditor(PaneRef<NvimBody> pane) noexcept {
        if (pane.body.process->input() >= 0) {
          poller_.remove(pane.body.process->input());
        }

        pane.core.write_interest = false;
        requestClose(pane.core);
      }

      inline tbc::mut_a<Attachment> attach(RuntimeModel& model, tbc::mut_a<ClientSession> client, std::uint64_t pane_id, TerminalSize size) {
        auto* workspace = model.workspaces.find(telar::runtime::requirePane(model.panes, pane_id).location.workspace.id);
        if (workspace == nullptr) {
          throw RequestError{FailureCode::workspace_not_found, "Workspace does not exist"};
        }

        if (client.workspace && *client.workspace != workspace->id) {
          throw EncodingError{"Client must leave its workspace before attaching another"};
        }

        const bool controls_geometry = acquireGeometry(model.panes, model.metrics, client, *workspace);
        auto& pane = telar::runtime::requirePane(model.panes, pane_id);

        if (controls_geometry) {
          resizeTo(pane, size);
        }

        if (auto* existing = client.attachmentMut(pane.id)) {
          return *existing;
        }

        const auto slot = client.availableAttachmentSlot();
        // The attachment shares a terminal's media through its own handle; an editor has none.
        const auto terminal = asTerminal(&pane);
        auto media = !terminal ? decltype(terminal->body.media){} : terminal->body.media;
        const auto clipboard_revision = !terminal ? std::uint64_t{0} : terminal->body.terminal.effects().clipboard_revision;
        const auto typeahead_serial = !terminal || !terminal->body.shell_zones ? std::uint64_t{0} : terminal->body.shell_zones->typeaheadSerial();

        auto attachment = ds::makeBox<Attachment>(memory_, memory_, client.graphics_credit, pane.id, std::move(media));

        attachment.getMut().slot = slot;
        attachment.getMut().kind = pane.kind();
        attachment.getMut().graphics.configure(client.shared_graphics);
        attachment.getMut().clipboard_revision = clipboard_revision;
        attachment.getMut().typeahead_serial = typeahead_serial;

        // The attachment as the client keeps it, once its box is in the client's list.
        auto& result = client.attachments.push(std::move(attachment)).getMut();

        client.workspace = workspace->id;
        pane.observers |= client.observerBit();
        return result;
      }

      // Gives a pane the size its client shows it at, whatever its kind.
      inline void resizeTo(Pane& pane, TerminalSize size) {
        if (const auto terminal = asTerminal(&pane)) {
          telar::runtime::resize(*terminal, size);
        } else if (const auto editor = asNvim(&pane)) {
          telar::runtime::resize(*editor, size);
          flushEditor(*editor);
        } else if (const auto explorer = asExplorer(&pane)) {
          telar::runtime::resize(*explorer, size);
        } else if (const auto html = paneAs<HtmlBody>(&pane)) {
          telar::runtime::resize(*html, size);
        }
      }

      inline void detach(RuntimeModel& model, state::memory::Clients& clients, panes::AttachmentKey key) noexcept {
        if (!release(model, clients, key)) {
          return;
        }

        if (const auto* client = clients.find(key.client); client != nullptr && client->attachments.empty()) {
          detachAll(model, clients, key.client);
        }
      }

      // Drops a client's attachment to a pane; whether it had one.
      inline bool release(RuntimeModel& model, state::memory::Clients& clients, panes::AttachmentKey key) noexcept {
        const auto identity = key.pane;
        auto* client = clients.find(key.client);
        if (client == nullptr) {
          return false;
        }

        const auto bit = client->observerBit();
        const auto removed = client->attachments.retain([identity](const auto& attachment) {
          return attachment->pane_id != identity;
        });

        if (auto* pane = model.panes.find(identity)) {
          pane->observers &= ~bit;
          refreshAfterDetach(model, clients, identity);
        }

        return removed != 0;
      }

      inline void detachAll(RuntimeModel& model, state::memory::Clients& clients, std::uint64_t client_id) noexcept {
        auto* client = clients.find(client_id);
        if (client == nullptr) {
          return;
        }

        const auto bit = client->observerBit();
        ds::Array<std::uint64_t, ClientSession::attachment_capacity> detached{};
        std::size_t count = 0;

        for (auto& attachment : client->attachments.viewMut()) {
          attachment.getMut().desktop.reset();
          if (auto* pane = model.panes.find(attachment->pane_id)) {
            pane->observers &= ~bit;
            detached.atMut(count++) = pane->id;
          }
        }

        const auto workspace = client->workspace;

        client->attachments.clear();
        client->workspace.reset();
        if (workspace) {
          if (auto* leased = model.workspaces.find(*workspace)) {
            releaseGeometry(clients, client_id, *leased);
          }
        }

        for (const auto pane : std::span{detached}.first(count)) {
          refreshAfterDetach(model, clients, pane);
        }
      }

      inline void remove(RuntimeModel& model, state::memory::Clients& clients, std::uint64_t identity) noexcept {
        auto* pane = model.panes.find(identity);
        if (pane == nullptr) {
          return;
        }

        bool released = false;

        for (auto* client : clients.items()) {
          if (client != nullptr && client->attachments.retain([identity](const auto& attachment) {
                return attachment->pane_id != identity;
              }) != 0) {
            pane->observers &= ~client->observerBit();
            released = true;
          }
        }

        if (released) {
          refreshAfterDetach(model, clients, identity);
        }

        // Found again: refreshing borrowed the panes whole. Nothing erased it, so a pane gone here is a
        // broken invariant, which stops the runtime as the throw out of this noexcept function did.
        auto* const found = model.panes.find(identity);
        if (found == nullptr) {
          [[tbc::unsafe("abort takes no argument and does not return")]] {
            std::abort();
          }
        }

        visitPaneAs(*found, [&](auto kind) {
          release(kind);
        });

        // A worker may still be reading a terminal's observer and media: each is kept until the
        // worker is done with it.
        if (const auto terminal = asTerminal(found)) { // NOLINT(misc-const-correctness): its observer and media are retired through their shared handles, a mutation tbc sees through the pane
          terminal->body.observer->retiredNextMut() = std::move(model.retired_observers);
          model.retired_observers = terminal->body.observer;
          ++model.retired_observer_count;
          terminal->body.media->retiredNextMut() = std::move(model.retired_media);
          model.retired_media = terminal->body.media;
          ++model.retired_media_count;
        }

        model.panes.erase(identity);
        ++model.panes.revision;
      }

      // Lets go of what a terminal holds outside its pane before the pane is erased: its
      // descriptor, the session its observer records and the transfers its media has under way.
      inline void release(PaneRef<TerminalBody> removed) noexcept {
        poller_.remove(removed.body.process->descriptor());
        if (removed.core.exit_status && !removed.core.exit_observed) {
          removed.body.observer->shellExit(*removed.core.exitCode());
          removed.core.exit_observed = true;
        }

        removed.body.observer->finishSession();
        removed.body.media->cancel();
      }

      // An editor holds only its Neovim's three descriptors outside its pane.
      inline void release(PaneRef<NvimBody> removed) noexcept {
        for (const auto descriptor : {removed.body.process->output(), removed.body.process->error(), removed.body.process->input()}) {
          if (descriptor >= 0) {
            poller_.remove(descriptor);
          }
        }
      }

      // An explorer holds nothing outside its pane.
      inline void release(PaneRef<ExplorerBody> /*removed*/) noexcept {}

      // Nor does an html pane: its document stays in the history.
      inline void release(PaneRef<HtmlBody> /*removed*/) noexcept {}

      static constexpr std::size_t encoded_key_bytes = 128;

      inline static bool controlByte(Byte byte) noexcept {
        constexpr Byte first_printable = 0x20;
        constexpr Byte delete_byte = 0x7f;

        return byte < first_printable || byte == delete_byte;
      }

      inline static std::size_t typedSize(bool paste, std::span<const Byte> text, std::span<const Byte> enter) noexcept {
        return BracketedPaste::size(text.size(), paste) + enter.size();
      }

      // A line typed at a pane: `clear`, keys the line editor reads before the line, then the prefix
      // and the text, as one paste when `paste`, then `enter`. The prefix ends in a space, so no
      // terminator spans it and the text.
      struct TypedLine {
        std::span<const Byte> clear;
        bool paste = false;
        // Without a paste, each control byte of the text follows ^V, quoted-insert in zsh's and
        // readline's line editors, which take the byte after it as part of the line.
        bool quote = false;
        std::span<const Byte> prefix;
        std::span<const Byte> text;
        std::span<const Byte> enter;
      };

      // `text` with ^V before each of its control bytes, as `forward` writes it.
      template <typename Forward>
      inline static void typeQuoted(std::span<const Byte> text, const Forward& forward) {
        constexpr ds::Array<Byte, 1> quoted_insert{0x16};
        std::size_t start = 0;

        for (std::size_t index = 0; index < text.size(); ++index) {
          if (controlByte(text[index])) {
            if (index != start) {
              forward(text.subspan(start, index - start));
            }

            forward(quoted_insert);
            start = index;
          }
        }

        forward(text.subspan(start));
      }

      template <typename Observer>
      inline static void type(PaneRef<TerminalBody> pane, const TypedLine& line, const Observer& observe) {
        const auto forward = [&](std::span<const Byte> bytes) {
          enqueueInput(pane, bytes);
          observe(pane.core, bytes);
        };

        if (!line.clear.empty()) {
          forward(line.clear);
        }

        if (!line.paste && line.quote) {
          forward(line.prefix);
          typeQuoted(line.text, forward);
        } else if (!line.paste) {
          forward(line.prefix);
          forward(line.text);
        } else {
          const auto piece = [&](std::string_view bytes) {
            forward(byteView(bytes));
          };

          piece(BracketedPaste::begin);
          BracketedPaste::body(textView(line.prefix), piece);
          BracketedPaste::body(textView(line.text), piece);
          piece(BracketedPaste::end);
        }

        if (!line.enter.empty()) {
          forward(line.enter);
        }
      }

      // Writes a paste to a pane's input queue, framed when its program asked for bracketed paste.
      inline static void paste(PaneRef<TerminalBody> pane, std::span<const Byte> text, bool bracketed) {
        BracketedPaste::encode(textView(text), bracketed, [&](std::string_view bytes) {
          enqueueInput(pane, byteView(bytes));
        });
      }

      inline bool admitInput(PaneRef<TerminalBody> pane, std::size_t bytes) {
        if (bytes <= TerminalBody::input_limit - pane.body.input.size()) {
          return true;
        }

        TELAR_DIAGNOSTIC(diagnostics::accumulate(pane.body.input_dropped_bytes, bytes));
        limits_.report(LimitReach{.name = "panes.input_queue_capacity", .noun = "queued input bytes", .value = TerminalBody::input_limit, .requested = saturatedAdd(pane.body.input.size(), bytes)});
        return false;
      }

      inline void resize(RuntimeModel& model, ClientSession& client, const PaneResize& request) {
        if (client.attachment(request.pane_id) == nullptr) {
          return;
        }

        auto* workspace = model.workspaces.find(telar::runtime::requirePane(model.panes, request.pane_id).location.workspace.id);
        if (workspace == nullptr || !acquireGeometry(model.panes, model.metrics, client, *workspace)) {
          return;
        }

        resizeTo(telar::runtime::requirePane(model.panes, request.pane_id), request.size);
      }

      inline void flushInput(PaneRef<TerminalBody> pane) {
        if (pane.core.output_closed) {
          return;
        }

        if (pane.body.media->failed()) {
          failOutput(pane);
          return;
        }

        try {
          pane.body.resumeControl();
          pane.body.write();
          const bool needs_write = pane.body.hasInput();
          if (needs_write != pane.core.write_interest) {
            poller_.writeInterest(pane.body.process->descriptor(), Poller::template token<panes::Pty>(pane.core.event_identity), needs_write);
            pane.core.write_interest = needs_write;
          }
        } catch (const std::exception&) {
          failOutput(pane);
        }
      }

      // The pane's program closed its output: nothing is left to read.
      inline void stopReading(PaneRef<TerminalBody> pane) noexcept {
        poller_.remove(pane.body.process->descriptor());
      }

      inline void failOutput(PaneRef<TerminalBody> pane) noexcept {
        pane.body.terminal.abortControl();
        pane.body.media->cancel();
        requestClose(pane.core);
        pane.core.output_closed = true;
        poller_.remove(pane.body.process->descriptor());
      }

      // What the runtime lets a pane's program do with the clipboard, among other things.
      [[nodiscard]] inline const control::Policy& controlPolicy() const noexcept {
        return control_policy_;
      }

      // SIGCHLD said a child exited: the next refresh reaps the panes.
      inline void noteExits() noexcept {
        children_exited_ = true;
      }

      // Whether this wake polls the panes for what changes without a sound, whether it reaps
      // them, and how soon the next beat comes.
      struct Beat {
        bool poll = false;
        bool reap = false;
        std::chrono::nanoseconds next{};
      };

      // Panes are polled on a beat, not on every wake: output from any pane wakes the loop, and
      // asking each of them would cost syscalls per pane.
      inline Beat beat(std::chrono::steady_clock::time_point now) noexcept {
        const bool poll = now >= next_poll_;
        if (poll) {
          next_poll_ = now + poll_interval;
        }

        return {.poll = poll, .reap = std::exchange(children_exited_, false) || poll, .next = std::chrono::duration_cast<std::chrono::nanoseconds>(next_poll_ - now)};
      }

      // Request `request_id` asked to type into a pane whose input queue holds its limit: the
      // program in it is not reading, which is its own state, not the runtime's capacity.
      inline static void refuseFullQueue(ClientSession& client, std::uint64_t request_id) {
        constexpr std::size_t message_bytes = 160;
        ds::Array<char, message_bytes> message{};
        const auto written = std::format_to_n(message.dataMut(), static_cast<std::ptrdiff_t>(message.size()), "the pane's input queue holds its limit of {} bytes; the program in it is not reading input", TerminalBody::input_limit);
        const auto length = std::min(static_cast<std::size_t>(written.size), message.size());

        client.connection.send(RequestFailed{.request_id = request_id, .code = FailureCode::resource_limit, .message = {message.data(), length}});
      }

      template <typename Observer = panes::IgnoreInput>
      inline void sendText(PaneStore& panes, ClientSession& client, const SendPaneText& request, std::string_view prefix = {}, const Observer& observe = {}) {
        auto pane = telar::runtime::requireTerminalGeneration(panes, request.pane_id, request.pane_generation);
        if (pane.core.output_closed) {
          throw RequestError{FailureCode::pane_exited, "Pane process has exited"};
        }

        const auto text = byteView(request.text);
        const bool paste = request.mode == PaneTextMode::prompt && pane.body.terminal.mode(GHOSTTY_MODE_BRACKETED_PASTE);
        ds::Array<Byte, encoded_key_bytes> encoded_enter{};
        const auto enter = request.mode == PaneTextMode::raw ? std::span<const Byte>{} : pane.body.terminal.encodeKey(GHOSTTY_KEY_ENTER, 0, encoded_enter.viewMut());
        const auto required = prefix.size() + typedSize(paste, text, enter);
        if (!admitInput(pane, required)) {
          refuseFullQueue(client, request.request_id);
          return;
        }

        type(pane, {.paste = paste, .prefix = byteView(prefix), .text = text, .enter = enter}, observe);
        if (request.mode != PaneTextMode::raw || request.text.contains('\r')) {
          pane.body.observer->noteInjectedSubmission();
        }

        pane.core.last_input = std::chrono::steady_clock::now();
        flushInput(pane);
        client.connection.send(RequestCompleted{.request_id = request.request_id});
      }

      // The theme a pane's programs read their colors from: that of the client owning its
      // workspace, with the terminal colors a desktop gave the pane in their place. It reads
      // the owner's colors before the asking client is borrowed to send it, as the owner may
      // be that client.
      [[nodiscard]] inline static PaneTheme readTheme(const PaneStore& panes, const ConfigureTerminalColors* owner_colors, const ReadPaneTheme& request) {
        const auto* pane = findPane(panes, {.id = request.pane_id, .generation = request.pane_generation});
        if (pane == nullptr || pane->exit_status) {
          throw RequestError{FailureCode::pane_not_found, "Pane not found"};
        }

        PaneTheme reply{.request_id = request.request_id, .pane_id = pane->id};

        if (owner_colors != nullptr) {
          reply.theme = static_cast<const TerminalTheme&>(*owner_colors);
        }

        if (const auto& desktop = pane->desktop_theme) {
          auto& theme = reply.theme ? reply.theme.getMut() : reply.theme.emplace();

          theme.foreground = desktop->foreground;
          theme.background = desktop->background;
          theme.palette = desktop->palette;
          theme.cursor = desktop->cursor;
        }

        return reply;
      }

      // Visibility is the union of explicit live reports. The oldest visible
      // reporter supplies theme facts; focus and the geometry lease cannot steal it.
      inline static void refreshDesktop(PaneStore& panes, const WorkspaceStore& workspaces, const state::memory::Clients& clients, std::uint64_t identity) {
        auto pane = telar::runtime::requireTerminal(panes, identity);
        control::ClientFacts facts;
        const ConfigurePaneDesktop* theme = nullptr;
        std::uint64_t theme_client = std::numeric_limits<std::uint64_t>::max();

        for (const auto* client : clients.items()) {
          if (client == nullptr || client->connection.flags().closing) {
            continue;
          }

          const auto* attachment = client->attachment(pane.core.id);
          if (attachment == nullptr || !attachment->desktop || attachment->desktop->pane_generation != pane.core.generation) {
            continue;
          }

          const auto& desktop = *attachment->desktop;

          facts.visible |= desktop.visible;
          facts.focused |= desktop.focused && desktop.visible;
          if (desktop.visible && client->id < theme_client) {
            theme_client = client->id;
            theme = &desktop;
          }
        }

        if (theme != nullptr) {
          facts.light = theme->light;
          const auto& previous = pane.core.desktop_theme;
          if (!previous || previous->foreground != theme->foreground || previous->background != theme->background || previous->palette != theme->palette || previous->cursor != theme->cursor) {
            pane.body.terminal.configureColors({.foreground = theme->foreground, .background = theme->background, .palette = theme->palette, .cursor = theme->cursor});
          }

          pane.core.desktop_theme = *theme;
        } else if (pane.core.desktop_theme) {
          pane.core.desktop_theme.reset();
          const auto* workspace = workspaces.find(pane.core.location.workspace.id);
          const auto* owner = workspace != nullptr && workspace->geometry_client ? clients.find(*workspace->geometry_client) : nullptr;

          pane.body.terminal.configureColors(owner != nullptr && !owner->connection.flags().closing ? owner->colors : ConfigureTerminalColors{});
        }

        pane.body.terminal.configureClientFacts(facts);
        resources::Clipboard::configure(clients, pane);
      }

    private:
      inline static PaneKey allocateIdentity(RuntimeModel& model, std::uint64_t restored_identity = 0) {
        if (model.panes.size() + std::max(model.retired_observer_count, model.retired_media_count) >= pane_capacity) {
          throw RequestError{FailureCode::resource_limit, "Pane capacity is occupied by active processes or pending observations"};
        }

        if (model.panes.next_generation == 0 || model.panes.next_generation == std::numeric_limits<std::uint64_t>::max() || (restored_identity == 0 && model.panes.nextCounter() == 0)) {
          throw RequestError{FailureCode::spawn_failed, "could not start the command"};
        }

        const auto identity = restored_identity == 0 ? model.panes.nextId() : restored_identity;

        model.panes.advanceCounter(identity + 1);
        return {.id = identity, .generation = model.panes.next_generation++};
      }

      // Tells a pane's program which pane it runs in and how to reach this runtime.
      inline void identify(Command<ConcurrentMemory>& command, const RuntimeModel& model, const panes::Placement& placement, PaneKey identity) const {
        constexpr std::size_t identity_text_bytes = 32;
        const auto set_identity = [&](std::string_view name, std::uint64_t value) {
          ds::Array<char, identity_text_bytes> text{};
          const auto converted = std::to_chars(text.dataMut(), std::to_address(text.viewMut().end()), value);

          command.setEnvironment({.name = name, .value = std::string_view{text.data(), converted.ptr}});
        };

        set_identity("TELAR_PANE_ID", identity.id);
        set_identity("TELAR_PANE_GENERATION", identity.generation);
        set_identity("TELAR_WORKSPACE_ID", placement.location.workspace.id);
        set_identity("TELAR_TAB_ID", placement.location.tab_id);
        command.setEnvironment({.name = "TELAR_SOCKET_PATH", .value = socket_path_});
        if (!model.cli_executable.empty()) {
          command.setEnvironment({.name = "TELAR_BIN_PATH", .value = model.cli_executable});
        }
      }

      inline tbc::val_a<PaneRef<TerminalBody>> launchPrepared(tbc::mut_a<RuntimeModel> model, const panes::Placement& placement, Command<ConcurrentMemory>& command, PaneKey identity) {
        identify(command, model, placement, identity);
        // Claude Code keeps its task list tools off for its newest models, and its card's plan comes
        // only from them. A value the user set stays.
        if (agent_plans_ && !command.environment("CLAUDE_CODE_ENABLE_TODO_TOOLS")) {
          command.setEnvironment({.name = "CLAUDE_CODE_ENABLE_TODO_TOOLS", .value = "1"});
        }

        proxy_.apply(command);
        const auto shell = shell_integration_.apply(command, placement.bare_prompt);
        const PaneLaunch settings{.size = placement.size, .media_budget = model.media_budget, .graphics = model.graphics_limits, .shell = shell};
        auto pane = ds::makeBox<Pane>(memory_, memory_, identity.id, placement.location, command, settings);

        pane.getMut().generation = identity.generation;
        const auto* workspace = model.workspaces.find(placement.location.workspace.id);
        const HistorySession session{.id = pane->history_session, .pane = pane->id, .location = placement.location, .started_at_ms = ObservationTime::now().milliseconds, .workspace_path = workspace == nullptr ? std::string_view{} : std::string_view{workspace->path}, .shell = command.arguments().front()};

        TELAR_DIAGNOSTIC(std::get<TerminalBody>(pane.getMut().body).counters = &model.metrics.panes);
        std::get<TerminalBody>(pane.getMut().body).terminal.controlPolicy() = control_policy_;
        auto phase = LaunchPhase::pane_registration;
        bool registered = false;

        try {
          if (placement.owner_colors != nullptr) {
            std::get<TerminalBody>(pane.getMut().body).terminal.configureColors(*placement.owner_colors);
          }

          std::get<TerminalBody>(pane->body).observer->configureHistory(session, model.capture_output);
          const auto handle = model.panes.insert(identity.id, std::move(pane));

          registered = true;
          ++model.panes.revision;
          // The pane now lives in the table, where it is found again.
          auto inserted = telar::runtime::requireTerminal(model.panes, identity.id);

          inserted.core.event_identity = handle;
          if (handle > Poller::maximum_identity) {
            throw RequestError{FailureCode::resource_limit, "Pane event identity space exhausted"};
          }

          phase = LaunchPhase::output_actor;
          poller_.watch(inserted.body.process->descriptor(), Poller::template token<panes::Pty>(handle));
        } catch (const std::exception& error) {
          history_.recordHistory(HistoryEventView{.kind = HistoryEventKind::launch_failed, .session = session, .finished_at_ms = ObservationTime::now().milliseconds, .failure = {.generation = identity.generation, .phase = phase, .cause = panes::launchFailureCause(error)}});
          if (registered) {
            if (const auto failed = asTerminal(model.panes.find(identity.id))) {
              poller_.remove(failed->body.process->descriptor());
            }

            model.panes.erase(identity.id);
            ++model.panes.revision;
          }

          throw;
        }

        return telar::runtime::requireTerminal(model.panes, identity.id);
      }

      inline void refreshAfterDetach(RuntimeModel& model, const state::memory::Clients& clients, std::uint64_t identity) noexcept {
        // What a client's leaving changes is a terminal's: who it reports focus and colors for.
        if (!asTerminal(model.panes.find(identity))) {
          return;
        }

        try {
          refreshDesktop(model.panes, model.workspaces, clients, identity);
          flushInput(telar::runtime::requireTerminal(model.panes, identity));
        } catch (...) {
          if (auto* pane = model.panes.find(identity)) {
            requestClose(*pane);
          }
        }
      }

      tbc::mut_a<ConcurrentMemory> memory_;
      tbc::mut_a<Poller> poller_;
      tbc::mut_a<resources::Limits> limits_;
      tbc::mut_a<History> history_;
      tbc::val_a<std::string_view> socket_path_;
      ProxyClientConfiguration proxy_;
      control::Policy control_policy_;
      tbc::val_a<ShellIntegration<ConcurrentMemory>> shell_integration_;
      bool agent_plans_;
      static constexpr auto poll_interval = std::chrono::milliseconds{100};
      std::chrono::steady_clock::time_point next_poll_;
      // True at first, so a child that exited before the loop is reaped.
      bool children_exited_ = true;
    };

    // The editor panes as another resource calls them: the panes, which write to an editor, lent
    // with the table the editors live in, as resources::Clients lends the sessions. `Resource` is
    // the Panes the composition built.
    namespace panes {

      template <typename Resource>
      class [[tbc::generic]] Editors {
      public:
        inline Editors(tbc::mut_a<Resource> resource, tbc::mut_a<PaneStore> panes) noexcept
            : resource_(resource),
              panes_(panes) {}

        [[nodiscard]] inline bool any() const noexcept {
          return std::ranges::any_of(panes_.items(), [](const Pane* stored) {
            return static_cast<bool>(asNvim(stored));
          });
        }

        // Visits each editor pane, by slot.
        template <typename Visit>
        inline void each(Visit visit) {
          for (std::size_t slot = 0; slot < panes_.items().size(); ++slot) {
            if (const auto editor = asNvim(panes_.items()[slot])) {
              visit(*editor);
            }
          }
        }

        [[nodiscard]] inline bool has(std::uint64_t pane) const noexcept {
          return panes_.find(pane) != nullptr;
        }

        [[nodiscard]] inline const control::Policy& controlPolicy() const noexcept {
          return resource_.controlPolicy();
        }

        // Reads what the Neovim of the editor pane `handle` names said on the pipe `event` is
        // about, then writes what waits for its input; false for a pane or a pipe that is gone.
        // An editor that fails is closed.
        inline bool read(std::uint64_t handle, const Event& event) {
          auto watched = asNvim(panes_.findHandle(handle));
          if (!watched) {
            return false;
          }

          auto pane = *watched;

          try {
            if (event.descriptor == pane.body.process->output()) {
              if (!telar::runtime::read(pane)) {
                closeOutput(pane);
              }
            } else if (event.descriptor == pane.body.process->error()) {
              if (!pane.body.readErrors()) {
                closeErrors(pane);
              }
            } else if (event.descriptor != pane.body.process->input()) {
              return false;
            }

            // What Neovim said may have queued an answer, and its input may take what was left.
            flush(pane);
          } catch (const std::exception&) {
            fail(pane);
          }

          return true;
        }

        // Writes what waits for an editor's input; an editor that takes no more is closed.
        inline void flush(PaneRef<NvimBody> pane) {
          resource_.flushEditor(pane);
        }

        inline void fail(PaneRef<NvimBody> pane) noexcept {
          resource_.failEditor(pane);
        }

        // Gives `write` the editor of `pane_id` while it is open, and writes what it queued; an editor
        // that takes no more is closed.
        template <typename Write>
        inline void tell(std::uint64_t pane_id, Write write) noexcept {
          const auto found = asNvim(panes_.find(pane_id));
          if (!found || found->core.close_requested || found->core.output_closed) {
            return;
          }

          auto pane = *found;

          try {
            if (write(pane.body.editor)) {
              resource_.flushEditor(pane);
            }
          } catch (const std::exception&) {
            resource_.failEditor(pane);
          }
        }

        // As tell, for every open editor.
        template <typename Write>
        inline void tellEach(Write write) noexcept {
          eachLive([&](PaneRef<NvimBody> pane) {
            return write(pane.body.editor);
          });
        }

        // Stops watching an editor's output, or its errors, that reached their end.
        inline void closeOutput(PaneRef<NvimBody> pane) noexcept {
          resource_.closeEditorOutput(pane);
        }

        inline void closeErrors(PaneRef<NvimBody> pane) noexcept {
          resource_.closeEditorErrors(pane);
        }

        // Hands the editor of `pane_id` to `request` for a client that shows it (Panes::editorRequest).
        template <typename Request>
        inline void request(const ClientSession& client, std::uint64_t pane_id, Request&& request) {
          resource_.editorRequest(panes_, client, pane_id, std::forward<Request>(request));
        }

        // Gives the editor `pane_id`, which the client shows, to the client to drive: its review's
        // cards go to that client's window. `cwd` takes the editor's directory.
        inline void drive(const ClientSession& client, std::uint64_t pane_id, ds::String<ConcurrentMemory>& cwd) {
          auto pane = requireNvim(panes_, pane_id);

          if (client.attachment(pane_id) == nullptr) {
            throw RequestError{FailureCode::pane_not_found, "A review opens in an editor the client shows"};
          }

          cwd.assign(pane.core.cwd.view());
          pane.body.driver = client.id;
        }

        // Asks the editor of `request.pane_id` for its buffers, for a client that shows it; the
        // answer goes to that client as Neovim gives it. One question at a time: a newer one takes
        // the place of the one before.
        inline void queryBuffers(const ClientSession& client, const NvimBuffers& request) {
          auto pane = requireNvim(panes_, request.pane_id);

          if (client.attachment(request.pane_id) == nullptr) {
            throw RequestError{FailureCode::pane_not_found, "The editor's buffers are listed for a client that shows it"};
          }

          auto& query = pane.body.buffer_query.emplace();

          query.client = client.id;
          query.request_id = request.request_id;
          query.limit = request.limit;
          query.query.assign(request.query);
          this->request(client, request.pane_id, [&](NvimEditor& editor) {
            return editor.listBuffers(request.request_id);
          });
        }

        // Tells each live editor what `operations` are about to move; one that waits to hear them
        // done joins `told`.
        inline void willMove(std::span<const FileOperation> operations, ds::Vec<std::uint64_t, ConcurrentMemory>& told) {
          eachLive([&](PaneRef<NvimBody> pane) {
            if (!pane.body.editor.willMove(operations)) {
              return false;
            }

            told.push(pane.core.id);
            return true;
          });
        }

        // Asks each live editor to follow the `count` moves `moves` tells (`moves.told(index)`, a
        // `from` and a `to`): a buffer that shows a moved file shows it under its new name.
        template <typename Moves>
        inline void follow(const Moves& moves, std::size_t count) noexcept {
          eachLive([&](PaneRef<NvimBody> pane) {
            bool asked = false;

            for (std::size_t index = 0; index < count; ++index) {
              const auto move = moves.told(index);

              asked = pane.body.editor.follow(move.from, move.to) || asked;
            }

            return asked;
          });
        }

      private:
        // Runs `ask` on each editor still open; one it asked something is flushed, and one that
        // failed is failed. By index: flushing may close what the table lends.
        template <typename Ask>
        inline void eachLive(Ask ask) noexcept {
          for (std::size_t index = 0; index < panes_.items().size(); ++index) {
            const auto found = asNvim(panes_.items()[index]);

            if (!found || found->core.close_requested || found->core.output_closed) {
              continue;
            }

            auto pane = *found;

            try {
              if (ask(pane)) {
                resource_.flushEditor(pane);
              }
            } catch (const std::exception&) {
              resource_.failEditor(pane);
            }
          }
        }

        tbc::mut_a<Resource> resource_;
        tbc::mut_a<PaneStore> panes_;
      };

      // The terminal panes as the agents type into them: the panes, which admit and write a terminal's
      // input, lent with the table the terminals live in, two fields a call borrows apart as Rust's
      // disjoint field borrows. `Resource` is the Panes the composition built.
      template <typename Resource>
      struct [[tbc::generic]] Terminals {
        tbc::mut_a<Resource> resource;
        tbc::mut_a<PaneStore> table;
      };

      // Hands `use` the directory of terminal `pane_id` and the text of its last `rows` rows, at most
      // `bytes` of it; false when it is no terminal.
      template <typename Use>
      [[tbc::generic]] inline bool readScreen(PaneStore& panes, std::uint64_t pane_id, ConcurrentMemory& memory, std::size_t bytes, std::uint16_t rows, const Use& use) { // NOLINT(bugprone-easily-swappable-parameters): at most this many bytes of at most this many rows
        auto found = asTerminal(panes.find(pane_id));
        if (!found) {
          return false;
        }

        auto pane = found.getMut();
        TextReader reader{memory, pane.body.terminal, bytes};

        reader.read(PaneTextSource::screen, rows);
        use(std::string_view{pane.core.cwd}, reader.text());
        return true;
      }

      // The screens of the terminal panes as another resource reads them: reading a terminal's text
      // lays out its rows, which writes the terminal.
      class [[tbc::generic]] Screens {
      public:
        explicit Screens(tbc::mut_a<PaneStore> panes) noexcept;

        template <typename Use>
        [[tbc::generic]] inline bool read(std::uint64_t pane_id, ConcurrentMemory& memory, std::size_t bytes, std::uint16_t rows, const Use& use) {
          return readScreen(panes_, pane_id, memory, bytes, rows, use);
        }

      private:
        tbc::mut_a<PaneStore> panes_;
      };

    }

  }
}

export namespace telar::runtime::resources::panes {

  // The worker that reads the repository a pane's shell is at answered.
  struct RepositoryRead {};

}
