export module telar.wire.review;

// The review of a change set: what the explorer's review lens and `telar review` read, and the
// cards and hunk headers a window draws in the rows an editor pane keeps for them.

import std;
import telar.wire.vocabulary;
import telar.base.ds;

export namespace telar {
  using telar::MessageSchema;
}

export {
  namespace telar {

    struct ReviewWireLimits {
      static constexpr std::size_t source_bytes = 256;
      static constexpr std::size_t path_bytes = 4096;
      static constexpr std::size_t label_bytes = 512;
      static constexpr std::size_t commit_bytes = 64;
      // The files one change set lists: the runtime's own cap.
      static constexpr std::size_t files = 1024;
      static constexpr std::size_t hunks = 4096;
      // The comments a ReviewChangeSet carries, each at most `comment_bytes`, so the whole fits
      // a frame.
      static constexpr std::size_t comments = 128;
      static constexpr std::size_t comment_bytes = std::size_t{16} * 1024;
      // A card's document: a comment that renders larger shows its source instead. A source of
      // `comment_bytes` renders to a few hundred KiB at most.
      static constexpr std::size_t document_bytes = std::size_t{1024} * 1024;
      static constexpr std::size_t slots = 64;
      static constexpr std::size_t chip_bytes = 128;
      // A file's flags: at most 16 names of at most 32 bytes, separated by spaces.
      static constexpr std::size_t flag_bytes = std::size_t{16} * 33;
      // The command line an evidence names, cut to what a line of the lens shows.
      static constexpr std::size_t evidence_bytes = 80;
    };

    // Where a file is listed: code first, then its tests, its docs, and what is listed but never
    // diffed (binary, generated, or marked -diff).
    enum class ReviewGroup : Byte {
      code,
      tests,
      docs,
      folded,
    };

    enum class ReviewStatus : Byte {
      added,
      modified,
      deleted,
      renamed,
      type_changed,
    };

    enum class ReviewCommentState : Byte {
      pending,
      sent,
      draft,
      accepted,
      dismissed,
      outdated,
      // Its suggestion was put in the buffer in place of the lines it is on.
      applied,
      // The person closed their own thread: what it asked is done. Since cqp00021.
      resolved,
    };

    // What the first alert of a comment makes it: `[!CAUTION]` a blocker, `[!WARNING]` should
    // fix, `[!NOTE]` and `[!TIP]` a note.
    enum class ReviewSeverity : Byte {
      none,
      note,
      should_fix,
      blocker,
    };

    // What a review row of an editor pane keeps for the window: a comment thread or a hunk's header.
    enum class ReviewSlotKind : Byte {
      card,
      hunk,
    };

    // What a click on a card asks; the key that does the same is named beside it. `expand`,
    // `show_all` and `toggle_viewed` are what windows of cqp00018 to cqp00020 sent, when cards
    // stood between the lines: no window sends them now.
    enum class ReviewAction : Byte {
      open,
      reply,
      edit,
      remove,
      accept,
      dismiss,
      apply,
      expand,
      show_all,
      toggle_viewed,
      // Close the person's own thread, and open it again. Since cqp00021.
      resolve,
      reopen,
    };

    // The review of the worktree `path` is in: its `source` (`uncommitted`, `worktree:NAME`, `A..B`),
    // or, when empty, the one last opened there, else its uncommitted changes. Answered with
    // ReviewChangeSet, or RequestFailed outside a repository or for a source that does not resolve.
    struct QueryReview {
      std::uint64_t request_id{};
      std::string_view path;
      std::string_view source;
    };

    template <>
    struct MessageSchema<QueryReview>
        : Schema<
              Direction::client,
              ClientTag::query_review,
              Field<&QueryReview::request_id, NonzeroU64, "request_id">,
              Field<&QueryReview::path, Text16<ReviewWireLimits::path_bytes, false>, "path">,
              Field<&QueryReview::source, DisplayText16<ReviewWireLimits::source_bytes>, "source">> {};

    struct ReviewFileRow {
      std::string_view path;
      // Where a renamed file was; empty for the others.
      std::string_view old_path;
      ReviewStatus status{};
      ReviewGroup group{};
      std::uint32_t added{};
      std::uint32_t removed{};
      bool binary{};
      bool folded{};
      // Its hunks passed the runtime's cap: it shows none.
      bool too_large{};
      std::uint32_t hunks{};
      std::uint32_t viewed{};
      // Its comments that are blockers and still open: pending, sent or drafts.
      std::uint32_t blockers{};
      // The names of the flags the runtime's configuration raised on it, separated by spaces; the
      // change set lists flagged files first.
      std::string_view flags;
    };

    template <>
    struct BodySchema<ReviewFileRow>
        : Serializer<
              Field<&ReviewFileRow::path, Text16<ReviewWireLimits::path_bytes, false>, "path">,
              Field<&ReviewFileRow::old_path, Text16<ReviewWireLimits::path_bytes>, "old_path">,
              Field<&ReviewFileRow::status, EnumByte<ReviewStatus, std::to_underlying(ReviewStatus::type_changed)>, "status">,
              Field<&ReviewFileRow::group, EnumByte<ReviewGroup, std::to_underlying(ReviewGroup::folded)>, "group">,
              Field<&ReviewFileRow::added, u32, "added">,
              Field<&ReviewFileRow::removed, u32, "removed">,
              Field<&ReviewFileRow::binary, BoolByte, "binary">,
              Field<&ReviewFileRow::folded, BoolByte, "folded">,
              Field<&ReviewFileRow::too_large, BoolByte, "too_large">,
              Field<&ReviewFileRow::hunks, u32, "hunks">,
              Field<&ReviewFileRow::viewed, u32, "viewed">,
              Field<&ReviewFileRow::blockers, u32, "blockers">,
              Field<&ReviewFileRow::flags, DisplayText16<ReviewWireLimits::flag_bytes>, "flags">> {};

    // A hunk, by the index of its file among the change set's; `id` follows its text, not its lines.
    struct ReviewHunkRow {
      std::uint32_t file{};
      std::uint64_t id{};
      std::uint32_t old_start{};
      std::uint32_t old_count{};
      std::uint32_t new_start{};
      std::uint32_t new_count{};
      bool viewed{};
      bool staged{};
    };

    template <>
    struct BodySchema<ReviewHunkRow>
        : Serializer<
              Field<&ReviewHunkRow::file, u32, "file">,
              Field<&ReviewHunkRow::id, u64, "id">,
              Field<&ReviewHunkRow::old_start, u32, "old_start">,
              Field<&ReviewHunkRow::old_count, u32, "old_count">,
              Field<&ReviewHunkRow::new_start, u32, "new_start">,
              Field<&ReviewHunkRow::new_count, u32, "new_count">,
              Field<&ReviewHunkRow::viewed, BoolByte, "viewed">,
              Field<&ReviewHunkRow::staged, BoolByte, "staged">> {};

    // A comment on lines `from` to `to` of a file's new side; a reply names its thread's first
    // comment as `parent`. `author` is `you`, or the agent's provider for a comment an agent wrote.
    struct ReviewCommentRow {
      std::uint64_t id{};
      std::uint64_t parent{};
      std::string_view path;
      std::uint32_t from{};
      std::uint32_t to{};
      std::string_view author;
      ReviewCommentState state{};
      // Who a sent comment went to, as `codex · pane 3`.
      std::string_view sent_to;
      std::uint64_t created_at{};
      std::string_view source;
    };

    template <>
    struct BodySchema<ReviewCommentRow>
        : Serializer<
              Field<&ReviewCommentRow::id, NonzeroU64, "id">,
              Field<&ReviewCommentRow::parent, u64, "parent">,
              Field<&ReviewCommentRow::path, Text16<ReviewWireLimits::path_bytes>, "path">,
              Field<&ReviewCommentRow::from, u32, "from">,
              Field<&ReviewCommentRow::to, u32, "to">,
              Field<&ReviewCommentRow::author, DisplayText16<ReviewWireLimits::chip_bytes>, "author">,
              Field<&ReviewCommentRow::state, EnumByte<ReviewCommentState, std::to_underlying(ReviewCommentState::resolved)>, "state">,
              Field<&ReviewCommentRow::sent_to, DisplayText16<ReviewWireLimits::chip_bytes>, "sent_to">,
              Field<&ReviewCommentRow::created_at, u64, "created_at">,
              Field<&ReviewCommentRow::source, MessageText16<ReviewWireLimits::comment_bytes>, "source">> {};

    // The last build or test command a pane in the worktree ran: its first line, cut and without
    // control bytes, its exit code, when it finished in milliseconds since the epoch, and how many
    // files of the change set were modified after that.
    struct ReviewEvidence {
      std::string_view command;
      std::int32_t exit_code{};
      std::uint64_t finished{};
      std::uint32_t changed{};
    };

    template <>
    struct BodySchema<ReviewEvidence>
        : Serializer<
              Field<&ReviewEvidence::command, DisplayText16<ReviewWireLimits::evidence_bytes, false>, "command">,
              Field<&ReviewEvidence::exit_code, i32, "exit_code">,
              Field<&ReviewEvidence::finished, u64, "finished">,
              Field<&ReviewEvidence::changed, u32, "changed">> {};

    // A change set: what changed from `base` in the worktree `root`, its files in the order the
    // review lens lists them, every hunk with whether it was viewed or staged, and the comments.
    struct ReviewChangeSet {
      std::uint64_t request_id{};
      std::string_view source;
      std::string_view label;
      std::string_view root;
      std::string_view base;
      // A range: nothing can be staged or reverted.
      bool readonly{};
      bool truncated{};
      std::span<const ReviewFileRow> files;
      std::span<const ReviewHunkRow> hunks;
      std::span<const ReviewCommentRow> comments;
      // None when no pane in the worktree built or tested.
      ds::Option<ReviewEvidence> evidence;
    };

    template <>
    struct MessageSchema<ReviewChangeSet>
        : Schema<
              Direction::server,
              ServerTag::review_change_set,
              Field<&ReviewChangeSet::request_id, NonzeroU64, "request_id">,
              Field<&ReviewChangeSet::source, DisplayText16<ReviewWireLimits::source_bytes>, "source">,
              Field<&ReviewChangeSet::label, DisplayText16<ReviewWireLimits::label_bytes>, "label">,
              Field<&ReviewChangeSet::root, Text16<ReviewWireLimits::path_bytes>, "root">,
              Field<&ReviewChangeSet::base, DisplayText16<ReviewWireLimits::commit_bytes>, "base">,
              Field<&ReviewChangeSet::readonly, BoolByte, "readonly">,
              Field<&ReviewChangeSet::truncated, BoolByte, "truncated">,
              Field<&ReviewChangeSet::files, CountedSpan<u16, ValueCodec<ReviewFileRow>, ReviewWireLimits::files>, "files">,
              Field<&ReviewChangeSet::hunks, CountedSpan<u16, ValueCodec<ReviewHunkRow>, ReviewWireLimits::hunks>, "hunks">,
              Field<&ReviewChangeSet::comments, CountedSpan<u16, ValueCodec<ReviewCommentRow>, ReviewWireLimits::comments>, "comments">,
              Field<&ReviewChangeSet::evidence, OptionalValue<ValueCodec<ReviewEvidence>>, "evidence">> {};

    // What a review of the worktree `root` shows changed: a hunk viewed, a comment written. A
    // client that shows it asks again.
    struct ReviewChanged {
      std::string_view root;
    };

    template <>
    struct MessageSchema<ReviewChanged>
        : Schema<Direction::server, ServerTag::review_changed, Field<&ReviewChanged::root, Text16<ReviewWireLimits::path_bytes, false>, "root">> {};

    // Opens the review `source` in an editor pane, on `path` when it names a file of it, as
    // `:Telar review` does there.
    struct NvimReview {
      std::uint64_t pane_id{};
      std::string_view source;
      std::string_view path;
    };

    template <>
    struct MessageSchema<NvimReview>
        : Schema<
              Direction::client,
              ClientTag::nvim_review,
              Field<&NvimReview::pane_id, NonzeroU64, "pane_id">,
              Field<&NvimReview::source, DisplayText16<ReviewWireLimits::source_bytes>, "source">,
              Field<&NvimReview::path, Text16<ReviewWireLimits::path_bytes>, "path">> {};

    // Rows of a grid that carry a thread's sign: from `row`, `rows` of them, the sign at column
    // `indent`. The client puts the thread's card beside them. `hidden_above`, the rows a card
    // kept above the grid's top when cards stood between the lines, is always 0 now.
    struct NvimSlot {
      ReviewSlotKind kind{};
      std::uint64_t id{};
      std::uint16_t row{};
      std::uint16_t rows{};
      std::uint16_t hidden_above{};
      std::uint16_t indent{};

      friend bool operator==(const NvimSlot&, const NvimSlot&) = default;
    };

    template <>
    struct BodySchema<NvimSlot>
        : Serializer<
              Field<&NvimSlot::kind, EnumByte<ReviewSlotKind, std::to_underlying(ReviewSlotKind::hunk)>, "kind">,
              Field<&NvimSlot::id, u64, "id">,
              Field<&NvimSlot::row, u16, "row">,
              Field<&NvimSlot::rows, u16, "rows">,
              Field<&NvimSlot::hidden_above, u16, "hidden_above">,
              Field<&NvimSlot::indent, u16, "indent">> {};

    // The slots of a grid sent in frame `frame_id`, which take effect with that NvimFrame. Sent
    // with every NvimGrid of an editor that kept a slot once; none for an editor that never did.
    struct NvimSlots {
      std::uint64_t pane_id{};
      std::uint64_t frame_id{};
      std::uint32_t grid{};
      std::span<const NvimSlot> slots;
    };

    template <>
    struct MessageSchema<NvimSlots>
        : Schema<
              Direction::server,
              ServerTag::nvim_slots,
              Field<&NvimSlots::pane_id, NonzeroU64, "pane_id">,
              Field<&NvimSlots::frame_id, NonzeroU64, "frame_id">,
              Field<&NvimSlots::grid, u32, "grid">,
              Field<&NvimSlots::slots, CountedSpan<u8, ValueCodec<NvimSlot>, ReviewWireLimits::slots>, "slots">> {};

    enum class ReviewAuthor : Byte {
      you,
      agent,
      reviewer,
    };

    // What a card shows: its header chips, the actions it offers, and its body, in parts as
    // PaneDocument sends a document. A comment's card sends `size` bytes of document from
    // `offset` 0 on, one part after another, each with the same chips; the client shows it once
    // `offset + bytes` reaches `size`. A hunk's header has no document. Size 0 withdraws a
    // comment's card.
    struct NvimCard {
      static constexpr auto max_size = static_cast<std::uint32_t>(ReviewWireLimits::document_bytes);
      // Small enough that a part never holds a pane's frames back for long.
      static constexpr std::uint32_t chunk_bytes = std::uint32_t{64} * 1024;

      // Bits of `flags`.
      static constexpr Byte open = 1;
      static constexpr Byte collapsed = 2;
      static constexpr Byte viewed = 4;
      static constexpr Byte staged = 8;
      // The document is the comment's source, as text: it could not be rendered.
      static constexpr Byte plain = 32;
      // Show the whole thread over the pane, once: what runtimes of cqp00018 to cqp00020 sent;
      // none sends it now.
      static constexpr Byte show = 64;

      std::uint64_t pane_id{};
      ReviewSlotKind kind{};
      // The slot's id: a thread's first comment, or a hunk's index in the review, from one.
      std::uint64_t id{};
      // The comment the card shows, which is `id` for the thread's first; zero for a hunk.
      std::uint64_t comment{};
      std::uint64_t parent{};
      ReviewAuthor author_kind{};
      std::string_view author;
      std::string_view state;
      std::string_view anchor;
      std::string_view detail;
      Byte flags{};
      // One bit for each ReviewAction it offers, by its value.
      std::uint16_t actions{};
      std::uint16_t replies{};
      ReviewSeverity severity{};
      // The lines a `suggestion` block of the comment replaces, as the file holds them; empty when
      // it holds none, or they changed since the comment was written.
      std::string_view removed;
      // The extension of the file the comment is on, which names the language its suggestion's
      // lines are coloured in (telar.render.highlight); empty when it has none.
      std::string_view language;
      // The document telar.render.document encodes, or plain text: `bytes` of it from `offset`.
      std::uint32_t size{};
      std::uint32_t offset{};
      std::span<const Byte> bytes;

      void validate() const;
    };

    template <>
    struct MessageSchema<NvimCard>
        : Schema<
              Direction::server,
              ServerTag::nvim_card,
              Field<&NvimCard::pane_id, NonzeroU64, "pane_id">,
              Field<&NvimCard::kind, EnumByte<ReviewSlotKind, std::to_underlying(ReviewSlotKind::hunk)>, "kind">,
              Field<&NvimCard::id, NonzeroU64, "id">,
              Field<&NvimCard::comment, u64, "comment">,
              Field<&NvimCard::parent, u64, "parent">,
              Field<&NvimCard::author_kind, EnumByte<ReviewAuthor, std::to_underlying(ReviewAuthor::reviewer)>, "author_kind">,
              Field<&NvimCard::author, DisplayText16<ReviewWireLimits::chip_bytes>, "author">,
              Field<&NvimCard::state, DisplayText16<ReviewWireLimits::chip_bytes>, "state">,
              Field<&NvimCard::anchor, DisplayText16<ReviewWireLimits::label_bytes>, "anchor">,
              Field<&NvimCard::detail, DisplayText16<ReviewWireLimits::chip_bytes>, "detail">,
              Field<&NvimCard::flags, u8, "flags">,
              Field<&NvimCard::actions, u16, "actions">,
              Field<&NvimCard::replies, u16, "replies">,
              Field<&NvimCard::severity, EnumByte<ReviewSeverity, std::to_underlying(ReviewSeverity::blocker)>, "severity">,
              Field<&NvimCard::removed, MessageText16<ReviewWireLimits::comment_bytes>, "removed">,
              Field<&NvimCard::language, DisplayText16<ReviewWireLimits::chip_bytes>, "language">,
              Field<&NvimCard::size, u32, "size">,
              Field<&NvimCard::offset, u32, "offset">,
              Field<&NvimCard::bytes, SizedBytes<u32, NvimCard::chunk_bytes, 0>, "bytes">> {};

    // The agent a thread was sent to, sent after the card of the thread's first comment: the card
    // shows what the window knows of that agent while it works on the thread, and what its turn
    // changed once it ends. `agent` is zero for a thread no agent holds. Since cqp00021.
    struct NvimThreadAgent {
      // Bits of `flags`.
      // The agent's turn ended after the thread was sent.
      static constexpr Byte ended = 1;
      // The thread asks a question: the agent answers with a reply.
      static constexpr Byte asked = 2;

      std::uint64_t pane_id{};
      // The thread's first comment.
      std::uint64_t id{};
      std::uint64_t agent{};
      std::uint64_t generation{};
      Byte flags{};
      // The hunks the ended turn changed.
      std::uint16_t changed{};
    };

    template <>
    struct MessageSchema<NvimThreadAgent>
        : Schema<
              Direction::server,
              ServerTag::nvim_thread_agent,
              Field<&NvimThreadAgent::pane_id, NonzeroU64, "pane_id">,
              Field<&NvimThreadAgent::id, NonzeroU64, "id">,
              Field<&NvimThreadAgent::agent, u64, "agent">,
              Field<&NvimThreadAgent::generation, u64, "generation">,
              Field<&NvimThreadAgent::flags, u8, "flags">,
              Field<&NvimThreadAgent::changed, u16, "changed">> {};

    // How many rows a card takes at the width the client drew it: what windows of cqp00018 to
    // cqp00020 sent, when cards stood between the lines. The runtime takes it and does nothing.
    struct NvimSlotMeasured {
      std::uint64_t pane_id{};
      ReviewSlotKind kind{};
      std::uint64_t id{};
      std::uint16_t rows{};
    };

    template <>
    struct MessageSchema<NvimSlotMeasured>
        : Schema<
              Direction::client,
              ClientTag::nvim_slot_measured,
              Field<&NvimSlotMeasured::pane_id, NonzeroU64, "pane_id">,
              Field<&NvimSlotMeasured::kind, EnumByte<ReviewSlotKind, std::to_underlying(ReviewSlotKind::hunk)>, "kind">,
              Field<&NvimSlotMeasured::id, NonzeroU64, "id">,
              Field<&NvimSlotMeasured::rows, BoundedInteger<u16, 1>, "rows">> {};

    // A click on a card's button or a hunk header's, which runs what its key runs.
    struct NvimCardAction {
      std::uint64_t pane_id{};
      ReviewSlotKind kind{};
      std::uint64_t id{};
      // The comment of the thread the button is on; zero for the thread's first.
      std::uint64_t comment{};
      ReviewAction action{};
    };

    template <>
    struct MessageSchema<NvimCardAction>
        : Schema<
              Direction::client,
              ClientTag::nvim_card_action,
              Field<&NvimCardAction::pane_id, NonzeroU64, "pane_id">,
              Field<&NvimCardAction::kind, EnumByte<ReviewSlotKind, std::to_underlying(ReviewSlotKind::hunk)>, "kind">,
              Field<&NvimCardAction::id, NonzeroU64, "id">,
              Field<&NvimCardAction::comment, u64, "comment">,
              Field<&NvimCardAction::action, EnumByte<ReviewAction, std::to_underlying(ReviewAction::reopen)>, "action">> {};

    enum class ReviewCommentTarget : Byte {
      // Lines `from` to `to` of `file`.
      lines,
      // The hunk holding line `from` of `file`.
      hunk,
      // The whole review.
      global,
      // A reply to comment `reply_to`.
      reply,
    };

    // A comment an agent, or a script, adds to the review of the worktree `path` is in, as a
    // draft the person accepts or dismisses. `pane_id` is the pane it says it runs in, a label.
    // Answered with ReviewCommented, or RequestFailed for a target outside the change set.
    struct ReviewComment {
      std::uint64_t request_id{};
      std::string_view path;
      std::string_view source;
      ReviewCommentTarget target{};
      std::string_view file;
      std::uint32_t from{};
      std::uint32_t to{};
      std::uint64_t reply_to{};
      std::uint64_t pane_id{};
      std::string_view text;
    };

    template <>
    struct MessageSchema<ReviewComment>
        : Schema<
              Direction::client,
              ClientTag::review_comment,
              Field<&ReviewComment::request_id, NonzeroU64, "request_id">,
              Field<&ReviewComment::path, Text16<ReviewWireLimits::path_bytes, false>, "path">,
              Field<&ReviewComment::source, DisplayText16<ReviewWireLimits::source_bytes>, "source">,
              Field<&ReviewComment::target, EnumByte<ReviewCommentTarget, std::to_underlying(ReviewCommentTarget::reply)>, "target">,
              Field<&ReviewComment::file, Text16<ReviewWireLimits::path_bytes>, "file">,
              Field<&ReviewComment::from, u32, "from">,
              Field<&ReviewComment::to, u32, "to">,
              Field<&ReviewComment::reply_to, u64, "reply_to">,
              Field<&ReviewComment::pane_id, u64, "pane_id">,
              Field<&ReviewComment::text, MessageText16<ReviewWireLimits::comment_bytes>, "text">> {};

    struct ReviewCommented {
      std::uint64_t request_id{};
      std::uint64_t id{};
    };

    template <>
    struct MessageSchema<ReviewCommented>
        : Schema<Direction::server, ServerTag::review_commented, Field<&ReviewCommented::request_id, NonzeroU64, "request_id">, Field<&ReviewCommented::id, NonzeroU64, "id">> {};

  }
}
