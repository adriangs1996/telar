export module telar.client;

import std;
import telar.tbc;

import telar.base.text.utf8;
import telar.wire.vocabulary;
import telar.sys.posix;
import telar.sys.socket;
import telar.base.ds;

// The connection reports request failures with it; the rest of the wire
// vocabulary stays with telar.wire.vocabulary.
export namespace telar::runtime {
  using telar::runtime::RequestError;
}

export {
  namespace telar {

    inline constexpr std::size_t schema_id_bytes = 8;

    using SchemaId = ds::Array<Byte, schema_id_bytes>;

    namespace handshake {

      inline constexpr ds::Array<Byte, 8> magic{
          'T',
          'E',
          'L',
          'A',
          'R',
          'I',
          'P',
          'C',
      };

      // cqp00002 added PaneShell, PaneGit, PaneBlocks, word completion and command specs;
      // cqp00003 added ReadPaneRows, PaneRows, PaneScrollback, SearchPaneRows, PaneCommand and
      // ConfigureShellPrompt; cqp00004 added PaneDocument; cqp00005 added the editor colors to
      // ConfigureTerminalColors, ReadPaneTheme and PaneTheme; cqp00006 added QueryMonitor,
      // MonitorSnapshot, RequestProcessSignal and RequestProcessPriority; cqp00007 added
      // QueryHistoryWorkspaces and HistoryWorkspaces; cqp00008 gave the monitor's query a layout, a
      // window of rows and folded branches, and its answer each process's owner, tree guides, groups
      // and the detail's lineage; cqp00009 adds the editor pane: CreateNvimPane, NvimInput, NvimPaste,
      // NvimMouse, NvimFocus, NvimPromptReply, NvimOpen, PaneKindNotice, NvimGrid, NvimFrame,
      // NvimCmdline, NvimPopupMenu, NvimMessageList, NvimTabLine and NvimPrompt, and the failure a
      // request answers for a pane of another kind; cqp00010 adds NvimConfiguration, the editor
      // configuration a window brings a machine; cqp00011 adds the explorer's files: ListDirectory,
      // MeasureDirectory, QueryChanges, InspectFile, ChangeFiles, UndoFileChanges, CommitChanges,
      // LocateHome, ReadFile, WriteFile, EndFileWrite, QueryTouches, KeepPlaces and QueryPlaces, with their answers,
      // what an editor tells the explorer: NvimOpenFiles and NvimExplore, and the explorer as a
      // pane: CreateExplorerPane, KeepExplorer and ExplorerKept; cqp00012 gives NvimPreview where
      // the query matched its line, adds the providers of CompleteWords that read one directory,
      // path, directory and executable, and reference, which names revisions, and
      // DeleteHistoryCommand; cqp00013 adds PaneFacts, the command, directory and repository of
      // every pane the pane list names, and lets ReportAgent say a turn failed or was interrupted;
      // cqp00014 gives MonitorSnapshot the processor's history, the agents, the processes the runtime
      // may not read with the CPU no process it read accounts for, and the runtime's user;
      // cqp00015 adds PaneTypeahead, the line a shell's editor held when a PaneCommand cleared it,
      // gives each CommandBlock where and when its command started, adds CompleteWords' shell
      // provider, which the pane's own shell answers, and the files and shell words of a pane `ssh`
      // reached, gives QueryHistory its search modes, order, filters, output search and raw listing,
      // HistoryEntry its match ranges, machine, branch, shell, runs and excerpt, PruneHistory the
      // runs it keeps, gives ImportHistoryEntry the directory, exit status and duration its source knew, adds
      // WatchHistory, HistoryChanged, ChooseHistoryEntry and RewriteHistory, which passes stored
      // entries through today's filters, adds QueryHistoryCommandStats and HistoryCommandStats,
      // how one command's runs went, and adds RunPaneCommand, a PaneCommand the runtime
      // answers; cqp00016 adds StageAttachment and AttachmentStaged, the image a window pastes
      // into an agent's pane of another machine; cqp00017 adds QueryWorktrees and
      // RepositoryWorktrees, the checkouts git lists of a repository, and the explorer's lens of
      // worktrees; cqp00018 adds the review of a change set: QueryReview, ReviewChangeSet,
      // ReviewChanged, ReviewComment and ReviewCommented, the explorer's review lens, and the
      // editor's NvimReview, NvimSlots, NvimCard, NvimSlotMeasured and NvimCardAction; cqp00019
      // adds NvimMessageKind::echo, what Neovim says of what was just done, and
      // NvimPickSource::messages, the picker of the editor's notices; cqp00020 adds
      // NvimFilesWritten, the files an editor wrote, which the explorer reads again; cqp00021 adds
      // ReviewCommentState::resolved, a thread the person closed, ReviewAction's resolve and
      // reopen, NvimThreadAgent, the agent a thread was sent to, and NvimGoTo, a pane the editor
      // goes to; cqp00022 adds the HTML documents of panes: PutHtml, WriteHtmlState, RemoveHtml,
      // ReadHtml, ListHtml, WatchHtml and CreateHtmlPane, with HtmlStored, HtmlChanged,
      // HtmlDocument, HtmlList and HtmlPane, the html pane kind, and the window's html_measure and html_open.
      // Peers without them reject the messages.
      inline constexpr SchemaId schema_id{'c', 'q', 'p', '0', '0', '0', '2', '2'};

      // The schemas a client of this build can speak with a runtime, oldest first. Each added
      // messages to the one before it and left the layouts of the others alone, so a client that
      // sends an older runtime only the requests it knows speaks its dialect. The last is this
      // build's. A new schema joins the enum, dialect_schemas and, for each request it adds, additions.
      enum class Dialect : std::uint8_t {
        schema87,
        cqp00002,
        cqp00003,
        cqp00004,
        cqp00005,
        cqp00006,
        cqp00007,
        cqp00008,
        cqp00009,
        cqp00010,
        cqp00011,
        cqp00012,
        cqp00013,
        cqp00014,
        cqp00015,
        cqp00016,
        cqp00017,
        cqp00018,
        cqp00019,
        cqp00020,
        cqp00021,
        cqp00022,
      };

      inline constexpr Dialect current_dialect = Dialect::cqp00022;

      // The first dialect whose runtime completes from one directory, CompleteWords' path,
      // directory and executable providers; an older one is asked with FindPaths.
      inline constexpr Dialect directory_words = Dialect::cqp00012;

      // The first dialect whose runtime names revisions, CompleteWords' reference provider; an
      // older one is asked for branches.
      inline constexpr Dialect reference_words = Dialect::cqp00012;

      // The first dialect whose runtime asks the pane's own shell, CompleteWords' shell provider.
      inline constexpr Dialect shell_words = Dialect::cqp00015;

      // The first dialect whose runtime completes a pane `ssh` reached on its host, through the
      // connection the session shares: CompleteWords' path, directory, executable and shell
      // providers there. An older one answers them with no words.
      inline constexpr Dialect remote_words = Dialect::cqp00015;

      // The first dialect whose runtime keeps an explorer's window on the lens of worktrees; an
      // older one is given the tree instead.
      inline constexpr Dialect worktree_lens = Dialect::cqp00017;

      // The first dialect whose runtime reviews a change set and keeps an explorer on its lens;
      // an older one is given the tree instead.
      inline constexpr Dialect review_lens = Dialect::cqp00018;

      inline constexpr ds::Array<SchemaId, 22> dialect_schemas{
          SchemaId{'8', '7', '6', 'b', '4', '8', '0', 'd'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '2'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '3'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '4'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '5'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '6'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '7'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '8'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '0', '9'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '0'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '1'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '2'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '3'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '4'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '5'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '6'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '7'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '8'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '1', '9'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '2', '0'},
          SchemaId{'c', 'q', 'p', '0', '0', '0', '2', '1'},
          schema_id,
      };

      [[nodiscard]] constexpr const SchemaId& schemaOf(Dialect dialect) noexcept {
        return dialect_schemas[std::to_underlying(dialect)];
      }

      // The dialect of a runtime that answers with `schema`; nothing for one this build cannot speak.
      [[nodiscard]] constexpr ds::Option<Dialect> dialectOf(const SchemaId& schema) noexcept {
        for (std::size_t index = 0; index < dialect_schemas.size(); ++index) {
          if (dialect_schemas[index] == schema) {
            return static_cast<Dialect>(index);
          }
        }

        return ds::none;
      }

      // A request a schema added, and the first dialect whose runtime understands it.
      struct Addition {
        ClientTag tag;
        Dialect dialect;
      };

      // What each schema added, in one place. A request it does not name is one every dialect has.
      inline constexpr ds::Array additions{
          Addition{.tag = ClientTag::hold_tab, .dialect = Dialect::cqp00002},
          Addition{.tag = ClientTag::read_pane_rows, .dialect = Dialect::cqp00003},
          Addition{.tag = ClientTag::search_pane_rows, .dialect = Dialect::cqp00003},
          Addition{.tag = ClientTag::pane_command, .dialect = Dialect::cqp00003},
          Addition{.tag = ClientTag::configure_shell_prompt, .dialect = Dialect::cqp00003},
          // Its layout gained the editor colors with the schema that added ReadPaneTheme.
          Addition{.tag = ClientTag::configure_terminal_colors, .dialect = Dialect::cqp00005},
          Addition{.tag = ClientTag::read_pane_theme, .dialect = Dialect::cqp00005},
          Addition{.tag = ClientTag::request_process_signal, .dialect = Dialect::cqp00006},
          Addition{.tag = ClientTag::request_process_priority, .dialect = Dialect::cqp00006},
          Addition{.tag = ClientTag::query_history_workspaces, .dialect = Dialect::cqp00007},
          // Its layout and its answer's gained the monitor's layouts, owners and lineage with
          // cqp00008, and its answer the processor's history, the agents, the CPU no process
          // accounts for and the runtime's user with cqp00014.
          Addition{.tag = ClientTag::query_monitor, .dialect = Dialect::cqp00014},
          Addition{.tag = ClientTag::create_nvim_pane, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_input, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_paste, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_mouse, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_focus, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_prompt_reply, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_open, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_navigate, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_menu_select, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::find_text, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_buffers, .dialect = Dialect::cqp00009},
          // Its layout gained where the query matched the line it shows.
          Addition{.tag = ClientTag::nvim_preview, .dialect = Dialect::cqp00012},
          Addition{.tag = ClientTag::nvim_list, .dialect = Dialect::cqp00009},
          Addition{.tag = ClientTag::nvim_configuration, .dialect = Dialect::cqp00010},
          Addition{.tag = ClientTag::list_directory, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::measure_directory, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::query_changes, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::inspect_file, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::change_files, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::undo_file_changes, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::commit_changes, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::locate_home, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::read_file, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::write_file, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::end_file_write, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::query_touches, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::keep_places, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::query_places, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::create_explorer_pane, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::keep_explorer, .dialect = Dialect::cqp00011},
          Addition{.tag = ClientTag::delete_history_command, .dialect = Dialect::cqp00012},
          // Their layouts gained the search's modes, order and filters and the runs a prune keeps.
          Addition{.tag = ClientTag::query_history, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::prune_history, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::watch_history, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::choose_history_entry, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::run_pane_command, .dialect = Dialect::cqp00015},
          // Its entries gained the directory, exit status and duration.
          Addition{.tag = ClientTag::import_history, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::rewrite_history, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::query_history_command_stats, .dialect = Dialect::cqp00015},
          Addition{.tag = ClientTag::stage_attachment, .dialect = Dialect::cqp00016},
          Addition{.tag = ClientTag::query_worktrees, .dialect = Dialect::cqp00017},
          Addition{.tag = ClientTag::query_review, .dialect = Dialect::cqp00018},
          Addition{.tag = ClientTag::nvim_review, .dialect = Dialect::cqp00018},
          Addition{.tag = ClientTag::nvim_slot_measured, .dialect = Dialect::cqp00018},
          Addition{.tag = ClientTag::nvim_card_action, .dialect = Dialect::cqp00018},
          Addition{.tag = ClientTag::review_comment, .dialect = Dialect::cqp00018},
          Addition{.tag = ClientTag::put_html, .dialect = Dialect::cqp00022},
          Addition{.tag = ClientTag::write_html_state, .dialect = Dialect::cqp00022},
          Addition{.tag = ClientTag::remove_html, .dialect = Dialect::cqp00022},
          Addition{.tag = ClientTag::read_html, .dialect = Dialect::cqp00022},
          Addition{.tag = ClientTag::list_html, .dialect = Dialect::cqp00022},
          Addition{.tag = ClientTag::watch_html, .dialect = Dialect::cqp00022},
          Addition{.tag = ClientTag::create_html_pane, .dialect = Dialect::cqp00022},
      };

      // The first dialect whose runtime understands `tag`.
      [[nodiscard]] constexpr Dialect since(ClientTag tag) noexcept {
        for (const auto& addition : additions) {
          if (addition.tag == tag) {
            return addition.dialect;
          }
        }

        return Dialect::schema87;
      }

      // Whether a runtime of dialect `peer` understands `tag`.
      [[nodiscard]] constexpr bool speaks(Dialect peer, ClientTag tag) noexcept {
        return peer >= since(tag);
      }

    } // namespace handshake

    enum class HandshakeTag : Byte {
      client_hello = 1,
      server_accept = 2,
      server_reject = 3,
    };

    enum class HandshakeRejectReason : Byte {
      incompatible_schema = 1,
      client_limit_reached = 2,
    };

    struct ClientHello {
      SchemaId schema = handshake::schema_id;
    };

    struct ServerAccept {
      SchemaId schema;
    };

    struct ServerReject {
      HandshakeRejectReason reason;
      SchemaId expected_schema;
    };

    using HandshakeResponse = std::variant<ServerAccept, ServerReject>;

    struct HandshakeReasonByte {
      static constexpr std::size_t width = u8::width;

      [[clang::annotate("throws:EncodingError")]] static HandshakeRejectReason validate(HandshakeRejectReason reason);

      [[clang::annotate("throws:EncodingError")]] static void encode(HandshakeRejectReason reason, std::span<Byte>& output);

      [[clang::annotate("throws:EncodingError")]] static HandshakeRejectReason decode(std::span<const Byte>& input);
    };

    template <Direction Side, HandshakeTag Tag, typename... Fields>
    struct HandshakeLayout : Schema<Side, Tag, Fields...> {
      static constexpr auto magic = handshake::magic;
      static constexpr std::size_t payload_size =
          magic.size() + Schema<Side, Tag, Fields...>::payload_size;

#ifdef TELAR_DEBUG
      template <typename Message>
      static void prettyPrint(const Message& message, std::FILE* output = stderr);
#endif
    };

    using SchemaIdCodec = FixedBytes<SchemaId{}.size()>;

    template <typename Message>
    struct HandshakeSchema;

    template <>
    struct HandshakeSchema<ClientHello>
        : HandshakeLayout<Direction::client, HandshakeTag::client_hello, Field<&ClientHello::schema, SchemaIdCodec, "schema">> {};

    template <>
    struct HandshakeSchema<ServerAccept>
        : HandshakeLayout<Direction::server, HandshakeTag::server_accept, Field<&ServerAccept::schema, SchemaIdCodec, "schema">> {};

    template <>
    struct HandshakeSchema<ServerReject>
        : HandshakeLayout<Direction::server, HandshakeTag::server_reject, Field<&ServerReject::reason, HandshakeReasonByte, "reason">, Field<&ServerReject::expected_schema, SchemaIdCodec, "expected_schema">> {};

  } // namespace telar
}

export {
  namespace telar {

    struct HandshakeCodec {
      static constexpr std::size_t max_message_size = HandshakeSchema<ServerReject>::payload_size;

      template <typename Message>
      [[clang::annotate("throws:EncodingError")]] static ds::Array<Byte, HandshakeSchema<Message>::payload_size> encode(const Message& message);

      template <typename Message>
      [[clang::annotate("throws:EncodingError")]] static Message decode(std::span<const Byte> input);

      [[clang::annotate("throws:EncodingError")]] static HandshakeResponse decodeResponse(std::span<const Byte> input);

#ifdef TELAR_DEBUG
      template <typename Message>
      static void prettyPrint(const Message& message, std::FILE* output = stderr);
#endif

    private:
      static constexpr std::size_t header_size = handshake::magic.size() + u8::width;

      [[clang::annotate("throws:EncodingError")]] static HandshakeTag decodeHeader(std::span<const Byte>& input);

      template <typename Message>
      [[clang::annotate("throws:EncodingError")]] static Message decodeBody(std::span<const Byte> input);
    };

  } // namespace telar
}

// The handshake's sizes on the wire, which a peer of any build agrees on.
namespace telar::handshake {

  inline constexpr std::size_t hello_bytes = 17;
  inline constexpr std::size_t reject_bytes = 18;

  static_assert(HandshakeSchema<ClientHello>::payload_size == hello_bytes);
  static_assert(HandshakeSchema<ServerAccept>::payload_size == hello_bytes);
  static_assert(HandshakeSchema<ServerReject>::payload_size == reject_bytes);

}

export {
}

export {
}

export {
  namespace telar {

    struct SocketError final : std::exception {
      // What a caller may act on; anything else is `other`.
      enum class Cause : std::uint8_t {
        other,
        // The runtime speaks another wire schema: it runs another telar build.
        schema_rejected,
      };

      explicit SocketError(const char* message, Cause cause = Cause::other);

      [[nodiscard]] const char* what() const noexcept override;
      [[nodiscard]] Cause cause() const noexcept;

    private:
      const char* message_;
      Cause cause_;
    };

    // Owns its socket: closed when the client goes, moved but never copied, and never inherited
    // by a program the process runs.
    class Client final {
    public:
      Client() = default;
      Client(const Client&) = delete;
      Client& operator=(const Client&) = delete;

      Client(Client&& other) noexcept;
      Client& operator=(Client&& other) noexcept;
      ~Client();

      [[clang::annotate("throws:SocketError")]] static Client init(const char* socket_path);

      [[clang::annotate("throws:std::exception")]] void handshake();

      void deinit();

      template <typename Message>
      [[tbc::generic]] inline void send(const Message& message) {
        using Schema = MessageSchema<Message>;
        static_assert(Schema::direction == Direction::client, "Can only send Client Messages");

        sendFrame(Codec::encode(message));
      }

      template <typename Message>
      [[tbc::generic]] inline void send(const Message& message, std::span<Byte> frame_buffer) {
        static_assert(MessageSchema<Message>::direction == Direction::client, "Can only send Client Messages");

        if (frame_buffer.size() < frame_prefix_size) {
          throw EncodingError{"Frame buffer too small"};
        }

        const auto payload = Codec::encode(message, frame_buffer.subspan(frame_prefix_size));
        auto prefix = frame_buffer.first(frame_prefix_size);

        u32::encode(static_cast<std::uint32_t>(payload.size()), prefix);
        writeAll(frame_buffer.first(frame_prefix_size + payload.size()));
      }

      [[clang::annotate("throws:SocketError")]] tbc::val_a<std::span<const Byte>> receiveFrame(tbc::val_a<std::span<Byte>> buffer);

      [[nodiscard]] int descriptor() const noexcept;

      void interrupt() const noexcept;

    private:
      static constexpr timeval io_timeout{
          .tv_sec = 30,
          .tv_usec = 0,
      };

      template <std::size_t N>
      [[clang::annotate("throws:SocketError")]] [[tbc::generic]] inline void sendFrame(const ds::Array<Byte, N>& payload) {
        static_assert(N > 0 && N <= max_payload_size, "Invalid runtime frame length");
        ds::Array<Byte, frame_prefix_size + N> frame{};
        std::span<Byte> output = frame.viewMut();

        u32::encode(static_cast<std::uint32_t>(payload.size()), output);

        std::ranges::copy(payload.view(), output.begin());
        writeAll(frame.view());
      }

      [[clang::annotate("throws:SocketError")]] void writeAll(std::span<const std::uint8_t> bytes) const;

      [[clang::annotate("throws:SocketError")]] void readAll(std::span<std::uint8_t> bytes) const;

      sockaddr_un address_ = {};
      int fd_ = -1;
    };

  } // namespace telar
}

export {
}
