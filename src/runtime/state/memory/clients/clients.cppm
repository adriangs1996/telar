module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.state.memory.clients;

import std;
import telar.runtime.dispatch;
import telar.runtime.agent_observation.description_generator;
import telar.runtime.terminal.graphics.synchronizer;
import telar.runtime.host.process_probe;
import telar.runtime.terminal.osc_scanner;
import telar.runtime.terminal.text_reader;
import telar.runtime.transport.connection;
import telar.runtime.state.memory.slot_store;
import telar.runtime.terminal.graphics.pane_media;
import telar.base.memory.allocators;
import telar.platform.process;
import telar.wire.vocabulary;
import telar.wire.clipboard;
import telar.wire.layout;
import telar.wire.files;
import telar.wire.pane_io;
import telar.platform.primitives;
import telar.render.document;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

export {
  namespace telar::runtime::state::memory {

    class PendingClipboard {
    public:
      static constexpr std::size_t capacity = std::size_t{1024} * 1024;

      explicit PendingClipboard(ConcurrentMemory& memory);

      void replace(std::uint64_t pane, std::span<const Byte> bytes);

      [[nodiscard]] bool pending() const noexcept;

      [[nodiscard]] PaneClipboard message() const noexcept;

      void delivered() noexcept;

    private:
      ds::Vec<Byte, ConcurrentMemory> bytes_;
      std::uint64_t pane_ = 0;
      bool pending_ = false;
    };

  }
}

export {
  namespace telar::runtime::state::memory {

    // The inline documents a client has, or is being sent, oldest first, with the rows it last
    // heard each one stands for.
    struct SentDocuments {
      struct Item {
        std::uint64_t id = 0;
        std::uint32_t offset = 0;
        std::uint64_t generation = 0;
        std::uint64_t first_row = 0;
        std::uint32_t rows = 0;
      };

      // A document's item, added when absent, as Rust's entry().or_insert; null once the list is full.
      Item* entry(std::uint64_t id) noexcept;

      void erase(std::size_t index) noexcept;

      // A terminal's inline documents and scrollback numbering at one moment.
      struct Mark {
        std::uint64_t revision = std::numeric_limits<std::uint64_t>::max();
        std::uint64_t generation = 0;
        std::uint64_t trimmed = 0;

        bool operator==(const Mark&) const noexcept = default;
      };

      [[nodiscard]] bool settled(Mark current) const noexcept;

      void settle(Mark current) noexcept;

      ds::Array<Item, ::telar::render::max_pane_documents> items{};
      std::size_t count = 0;
      // The numbering the client is up to date with.
      Mark mark;
    };

    struct Attachment {
      // `media` is the pane's, null for a pane that shows no images.
      explicit Attachment(ConcurrentMemory& memory, GraphicsCreditBudget& budget, std::uint64_t pane, std::shared_ptr<PaneMedia> media);

      std::uint64_t pane_id;
      // What the pane is, which says whose frames an acknowledgment answers.
      PaneKind kind = PaneKind::terminal;
      std::size_t slot = 0;
      FrameSync frames;
      GraphicsSynchronizer graphics;
      ds::Option<std::uint32_t> viewport;
      ds::Option<ConfigurePaneDesktop> desktop;
      bool exit_sent = false;
      std::uint64_t title_revision = 1;
      std::uint64_t cwd_revision = 0;
      std::uint64_t clipboard_revision = 0;
      std::uint64_t foreground_revision = 0;
      std::uint64_t progress_revision = 1;
      std::uint64_t shell_revision = 0;
      std::uint64_t git_revision = 0;
      std::uint64_t blocks_revision = 0;
      // The shell's last report of its line this client heard of; a client hears only of the
      // ones made after it attached.
      std::uint64_t typeahead_serial = 0;
      SentDocuments inline_documents;
      // The pane document revision this client has, whole once document_offset reaches its size.
      std::uint64_t document_revision = 0;
      std::uint32_t document_offset = 0;
      bool document_whole = true;
      // How the pane's scrollback numbered its rows when this client last heard; generation 0
      // before it heard at all.
      std::uint64_t scrollback_generation = 0;
      std::uint64_t scrollback_trimmed = 0;
      FramePacer pacer;
      // An editor pane's frames: the one this client applied, and the one it was last sent,
      // which it has yet to acknowledge while the two differ. Zero is a client that has none
      // and is sent the screen whole.
      std::uint64_t editor_seen = 0;
      std::uint64_t editor_sent = 0;
      // The count of the editor's prompt this client was last told.
      std::uint64_t editor_prompt = 0;
    };

    // client_layouts.cpp instantiates the constructor for ConcurrentMemory. It is not declared
    // `extern template` here: with that declaration, Clang 23 crashed in importers that emitted
    // ~GraphicsSynchronizer<SystemAllocator> (GetVTTParameter, from runtime-tests' units).

    // The clients a runtime serves at once; a client's slot is its bit in what a pane is observed by.
    inline constexpr std::size_t client_capacity = 32;

    // The panes and workspaces a runtime holds at once.
    inline constexpr std::size_t pane_capacity = 256;
    inline constexpr std::size_t workspace_capacity = 64;

    class ClientSession {
    public:
      static constexpr std::size_t attachment_capacity = 64;
      static constexpr int default_frames_per_second = 60;

      struct ForegroundStamp {
        std::uint64_t pane = 0;
        std::uint64_t revision = 0;
      };

      // The facts of a pane the client last heard: the pane, where it is, and the count of the
      // changes to its command, its directory and its repository.
      struct FactsStamp {
        std::uint64_t pane = 0;
        std::uint64_t generation = 0;
        std::uint64_t workspace = 0;
        std::uint64_t revision = 0;

        bool operator==(const FactsStamp&) const noexcept = default;
      };

      explicit ClientSession(ConcurrentMemory& memory, std::uint64_t session_id, FileDescriptor descriptor);

      [[nodiscard]] std::size_t availableAttachmentSlot() const;

      // The bit its slot sets in a pane's observers; none before the client is stored.
      [[nodiscard]] std::uint32_t observerBit() const noexcept;

      [[nodiscard]] const Attachment* attachment(std::uint64_t pane_id) const noexcept;
      Attachment* attachmentMut(std::uint64_t pane_id) noexcept;

      std::uint64_t id;
      std::uint64_t generation;
      std::uint64_t event_identity = 0;
      std::uint64_t identity = 0;
      GraphicsCreditBudget graphics_credit;
      ClientRole role = ClientRole::undecided;
      std::uint64_t last_input_pane = 0;
      std::uint64_t last_input_sequence = 0;
      ds::Option<PendingClientCommand> pending_command;
      ds::Option<PendingPaneFocus> pending_focus;
      Connection<ConcurrentMemory> connection;
      ds::Vec<ds::Box<Attachment, ConcurrentMemory>, ConcurrentMemory> attachments;
      PendingClipboard clipboard;
      std::size_t next_attachment = 0;
      ds::Option<std::uint64_t> completing_exit;
      bool layout_sent = false;
      bool proxy_status_sent = false;
      bool agent_snapshot_requested = false;
      bool subscribed = false;
      // Whether the client asked to be told each time the history changes.
      bool watches_history = false;
      // The HTML document whose changes the client asked to be told, every one for 0; none when
      // it asked for none.
      ds::Option<std::uint64_t> watches_html;
      bool shared_graphics = false;
      std::uint64_t editor_source = 0;
      std::uint64_t editor_generation = 0;
      ds::Option<ProcessIdentity> peer_identity;
      std::uint64_t agent_revision = 0;
      std::uint64_t metrics_revision = 0;
      std::uint64_t verified_pane = 0;
      std::uint64_t verified_generation = 0;
      ProcessLineage verified_lineage;
      ds::Option<DescentCheck> pending_descent;
      bool descent_running = false;
      DeferredReport<ConcurrentMemory> deferred_report;
      unsigned limit_reports = 0;
      std::chrono::steady_clock::time_point limit_report_window;
      ds::Option<std::uint64_t> workspace;
      std::chrono::nanoseconds frame_interval{std::chrono::nanoseconds{std::chrono::seconds{1}} / default_frames_per_second};
      std::uint64_t workspace_revision = 0;
      std::uint64_t agent_workspace_revision = 0;
      std::uint64_t pane_revision = 0;
      std::uint64_t pane_workspace_revision = 0;
      ds::Option<ResyncRequired> workspace_resync;
      ds::Array<ForegroundStamp, pane_capacity> foregrounds;
      ds::Array<FactsStamp, pane_capacity> facts;
      ds::Option<TextSearch> search;
      ConfigureTerminalColors colors{};
      // The client draws telar's editor in place of the shell's prompt: shells it starts print none.
      bool bare_prompt = false;
      HeldTabs held_tabs;
    };

  }
}

export {
  namespace telar::runtime::state::memory {

    // The clients the runtime serves, which only the clients resource adds, drops and admits;
    // the others reach a client through it or as the client that sent their request.
    class Clients : public SlotStore<ClientSession, client_capacity, ConcurrentMemory> {
    public:
      static constexpr std::string_view owner = "clients";
      static constexpr dispatch::Place place = dispatch::Place::memory;

      using SlotStore::SlotStore;

      // Orders the input clients send to panes, for which of them typed last.
      std::uint64_t input_sequence = 0;
    };

    // The stored client with an identity, which a request names.
    ClientSession& requireClient(const Clients& clients, std::uint64_t identity);

  }
}
