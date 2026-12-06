// The editor pane: a Neovim the runtime runs and this window draws natively. What the runtime
// sends of its screen is kept here, a grid for each window and float, with the surfaces Neovim
// leaves to its UI: the command line, the completion menu, the messages, the tabs and what
// vim.ui asks.
export module telar.gui.features.nvim;

import std;

import telar.base.ds;
import telar.base.memory.allocators;
import telar.tbc;
import telar.gui.foundation.core;
import telar.gui.foundation.terminal;
import telar.wire.clipboard;
import telar.wire.editor;
import telar.wire.nvim;
import telar.wire.pane_io;
import telar.wire.review;
import telar.wire.vocabulary;
import telar.render.document;

namespace telar::gui::features::nvim {

  struct Access;

}

export namespace telar::gui::features::nvim {

  // A piece of a surface's text, which holds the texts of all its entries one after another.
  struct Slice {
    std::uint32_t offset = 0;
    std::uint32_t size = 0;

    // The piece of `text` it names: it views the text, not the slice.
    [[nodiscard]] constexpr tbc::val_a<std::string_view> of(tbc::val_a<std::string_view> text) const {
      return text.substr(std::min<std::size_t>(offset, text.size()), size);
    }
  };

  // The rows a scroll took off a grid, nearest the grid first: what a view slides out of sight
  // while the rows that stayed slide to their places.
  struct DepartedRows {
    explicit DepartedRows(Memory& memory);

    [[nodiscard]] std::span<const CellValue> row(std::size_t index) const noexcept;
    // What names the cells of `row(index)`: no two rows kept ever share it.
    [[nodiscard]] std::uint64_t stamp(std::size_t index) const noexcept;

    // One slot for each row of the grid, reused in turn; `head` holds the nearest row.
    ds::Vec<CellValue, Memory> cells;
    ds::Vec<std::uint64_t, Memory> stamps;
    std::uint16_t columns = 0;
    std::uint16_t capacity = 0;
    std::uint16_t count = 0;
    std::uint16_t head = 0;
    // The rows left at the top, or at the bottom.
    bool above = false;
    std::uint64_t last_stamp = 0;
    // The rows the grid's text has moved up, summed: its change between two frames is how far
    // a view has to slide. Only scrolls of the whole grid count.
    std::int64_t moved = 0;
  };

  // One grid of an editor: the default grid, a window or a float. Its cells are a screen the
  // terminal's painter draws; the rest says where it goes and what of its buffer it shows.
  struct Grid {
    explicit Grid(Memory& memory, std::uint32_t identity);

    std::uint32_t id;
    Screen<Memory> screen;
    DepartedRows departed;
    NvimPlacement placement = NvimPlacement::hidden;
    bool mouse_enabled = false;
    // A window's place on the default grid, or a float's on the editor, in cells.
    std::int32_t row = 0;
    std::int32_t column = 0;
    std::uint16_t width = 0;
    std::uint16_t height = 0;
    std::uint32_t z_index = 0;
    std::uint32_t composition_index = 0;
    std::uint64_t window = 0;
    // The buffer lines the window shows, for a scrollbar no one asks Neovim about.
    std::uint32_t top_line = 0;
    std::uint32_t bottom_line = 0;
    std::uint32_t cursor_line = 0;
    std::uint32_t line_count = 0;
    // The lines the window's top line has moved since the grid was made, summed: its change
    // between two frames is how far the text scrolled.
    std::int64_t scrolled_lines = 0;
    std::uint16_t margin_top = 0;
    std::uint16_t margin_bottom = 0;
    std::uint16_t margin_left = 0;
    std::uint16_t margin_right = 0;
    // A float's frame as its window's configuration gives it: the sides Neovim draws a border
    // on, as top 1, right 2, bottom 4 and left 8, its title and its footer.
    Byte border = 0;
    ds::String<Memory> title;
    ds::String<Memory> footer;
    // The frame that last named it: a frame that stands alone drops the grids it does not name.
    std::uint64_t frame = 0;
    // The rows the review module keeps for its cards and hunk headers, and the ones a frame
    // under way brings, which it shows once it ends.
    ds::Vec<NvimSlot, Memory> slots;
    ds::Vec<NvimSlot, Memory> staged_slots;
    std::uint64_t slots_frame = 0;
  };

  // A comment card, or a hunk's header, of the review an editor shows: what the window draws in
  // the rows its slot keeps.
  struct ReviewCard {
    explicit ReviewCard(Memory& memory);

    ReviewSlotKind kind{};
    // The slot: a thread's first comment, or a hunk's index.
    std::uint64_t id = 0;
    // The comment this card shows; zero for a hunk's header.
    std::uint64_t comment = 0;
    std::uint64_t parent = 0;
    ReviewAuthor author_kind{};
    ds::String<Memory> author;
    ds::String<Memory> state;
    ds::String<Memory> anchor;
    ds::String<Memory> detail;
    Byte flags = 0;
    std::uint16_t actions = 0;
    std::uint16_t replies = 0;
    ReviewSeverity severity{};
    // The lines its suggestion replaces, which the card draws as removed above the suggestion's.
    ds::String<Memory> removed;
    // The extension of the comment's file, which names the language of its suggestion's lines.
    ds::String<Memory> language;
    // The comment rendered, or its source when it is `plain`.
    render::Document<Memory> document;
    ds::String<Memory> text;
    // Names this version of the document: another card, or this one changed, has another.
    std::uint64_t document_key = 0;
    // The agent the thread was sent to, on its first comment's card: see NvimThreadAgent.
    std::uint64_t agent = 0;
    std::uint64_t agent_generation = 0;
    Byte agent_flags = 0;
    std::uint16_t agent_changed = 0;
  };

  struct Cmdline {
    explicit Cmdline(Memory& memory);

    bool visible = false;
    std::uint32_t level = 0;
    // `:` `/` or `?`; zero for a prompt of input().
    char first = 0;
    char special = 0;
    // The cursor, as a byte of `text`.
    std::uint32_t position = 0;
    std::uint32_t indent = 0;
    ds::String<Memory> prompt;
    ds::String<Memory> text;
    ds::String<Memory> block;
    // How `text` is drawn, run after run; none when all of it is in the default style.
    ds::Vec<NvimTextRun, Memory> runs;
  };

  struct MenuItem {
    Slice word;
    Slice kind;
    Slice menu;
  };

  struct PopupMenu {
    explicit PopupMenu(Memory& memory);

    bool visible = false;
    // The item selected among all the menu has, -1 for none.
    std::int32_t selected = -1;
    // The cell it hangs from: on a grid, or on the command line when `grid` is -1.
    std::int32_t grid = 0;
    std::int32_t row = 0;
    std::int32_t column = 0;
    // The index of the first of `items` among all the menu has, and how many it has.
    std::uint32_t first = 0;
    std::uint32_t total = 0;
    ds::Vec<char, Memory> text;
    ds::Vec<MenuItem, Memory> items;
    // What the selected item says of itself.
    ds::String<Memory> info;
  };

  struct Message {
    std::uint64_t id = 0;
    NvimMessageKind kind = NvimMessageKind::plain;
    Slice text;
    // Its id, kind and text as one value: the same message, sent again, has the same key.
    std::uint64_t key = 0;
  };

  struct Messages {
    explicit Messages(Memory& memory);

    // "-- INSERT --", the keys of a command being typed, and the ruler; each empty when hidden.
    ds::String<Memory> mode;
    ds::String<Memory> command;
    ds::String<Memory> ruler;
    ds::Vec<char, Memory> text;
    // The messages shown now, oldest first.
    ds::Vec<Message, Memory> items;
    // The keys of the items the person saw go: the pane's next view shows them no more.
    ds::Vec<std::uint64_t, Memory> dismissed;
  };

  // A notice the editor gave, kept after it went from sight for the picker of notices. Echoes,
  // search counts and the output of commands that list are not notices.
  struct Notice {
    explicit Notice(Memory& memory);

    NvimMessageKind kind = NvimMessageKind::plain;
    // The key of the message it was last: a message that says more under its id updates it.
    std::uint64_t key = 0;
    ds::String<Memory> text;
  };

  // The notices an editor keeps, the oldest leaving first.
  inline constexpr std::size_t max_notices = 200;

  struct Tab {
    std::uint64_t handle = 0;
    Slice name;
    bool modified = false;
    std::uint16_t diagnostics = 0;
  };

  struct TabLine {
    explicit TabLine(Memory& memory);

    std::uint64_t current_tab = 0;
    std::uint64_t current_buffer = 0;
    ds::Vec<char, Memory> text;
    ds::Vec<Tab, Memory> tabs;
    ds::Vec<Tab, Memory> buffers;
  };

  // A file one of the editor's listed buffers shows, by its path on the editor's machine,
  // whether that buffer has changes not written, and whether it is the one being edited.
  struct OpenFile {
    Slice path;
    bool modified = false;
    bool current = false;
  };

  struct OpenFiles {
    explicit OpenFiles(Memory& memory);

    ds::Vec<char, Memory> text;
    ds::Vec<OpenFile, Memory> files;
  };

  // A word of the status line, as the window draws it in place of the line's cells: cells side
  // by side in one style, or one icon of the Nerd Fonts' private area. The window draws the line
  // flat, on one background, so `ink` is the color the word keeps there: its own, or the
  // background of its piece when that stands apart from the line's more, as the name of the mode
  // on a background of the mode's color does.
  struct StatusToken {
    Slice text;
    CellStyle style;
    CellColor ink;
    bool icon = false;
    // The blank cells between it and the token before it in its piece.
    std::uint8_t gap = 0;
  };

  // Tokens that go together: the cells that share a background other than the line's own, as a
  // section of a statusline is, or a stretch on the line's own background. `right` pieces come
  // after the gap Neovim fills between the line's two sides.
  struct StatusPiece {
    std::uint32_t first = 0;
    std::uint32_t count = 0;
    ds::Option<CellColor> background;
    bool right = false;
  };

  struct StatusLine {
    explicit StatusLine(Memory& memory);

    ds::Vec<char, Memory> text;
    ds::Vec<StatusToken, Memory> tokens;
    ds::Vec<StatusPiece, Memory> pieces;
  };

  // Reads the cells of the status line Neovim drew, whatever draws it: its background is the one
  // most of its cells have, and the longest blank stretch on it parts its two sides.
  void readStatusLine(std::span<const CellValue> row, StatusLine& line);

  // What vim.ui.select or vim.ui.input asks; `id` is zero while nothing is asked.
  struct Prompt {
    explicit Prompt(Memory& memory);

    std::uint64_t id = 0;
    std::uint64_t serial = 0;
    NvimPromptKind kind = NvimPromptKind::none;
    ds::String<Memory> title;
    ds::String<Memory> initial;
    // Who asks: a language server, or the caller's kind.
    ds::String<Memory> origin;
    ds::Vec<char, Memory> text;
    ds::Vec<Slice, Memory> choices;
  };

  // One thing a picker lists: a file, a buffer or a line of a file, as pieces of the picker's
  // text.
  struct PickMatch {
    Slice path;
    // The line and the column of a match of text, counted from one; zero for a file or a buffer.
    std::uint32_t line = 0;
    std::uint32_t column = 0;
    Slice text;
    // The bytes of the path the query matched, as a piece of the picker's positions.
    std::uint32_t first_position = 0;
    std::uint16_t position_count = 0;
    // What git says of the file; none for a line of text or a buffer.
    PathChange change = PathChange::none;
    // A notice, in `text`: its kind and the key it is kept by.
    NvimMessageKind kind = NvimMessageKind::plain;
    std::uint64_t notice = 0;
    // A file the editor has open, listed before the others while nothing is typed, and whether
    // it is the one being edited.
    bool open = false;
    bool current = false;
  };

  // The picker of an editor pane: the files, the lines or the buffers a query finds under a
  // directory, which the runtime searches. The list is never the whole of what there is.
  struct Picker {
    explicit Picker(Memory& memory);

    bool open = false;
    // The first search of files since the picker opened reads the directory again, so what was
    // made or changed since the last one shows, and says so.
    bool fresh = false;
    NvimPickSource source = NvimPickSource::files;
    ds::String<Memory> root;
    ds::String<Memory> query;
    // The request whose answer the list waits for; zero when none is under way.
    std::uint64_t awaited = 0;
    bool truncated = false;
    ds::Vec<char, Memory> text;
    ds::Vec<std::uint16_t, Memory> positions;
    ds::Vec<PickMatch, Memory> matches;
  };

  struct EditorCursor {
    std::uint32_t grid = 0;
    std::uint16_t row = 0;
    std::uint16_t column = 0;
    bool visible = false;
    CursorShape shape = CursorShape::block;
    // A cursor that covers its whole cell, in hundredths.
    static constexpr Byte whole_cell = 100;

    // How much of its cell a bar or an underline covers, in hundredths.
    Byte percentage = whole_cell;
    std::uint16_t blink_wait_ms = 0;
    std::uint16_t blink_on_ms = 0;
    std::uint16_t blink_off_ms = 0;

    bool operator==(const EditorCursor&) const = default;
  };

  // A read of this window's clipboard the runtime asks for an editor: the person allows it first
  // while `asking`, and the window reads its clipboard once the runtime executes it.
  struct ClipboardRead {
    ClipboardTicket ticket;
    bool asking = false;
    bool executing = false;
  };

  // One editor pane as the window draws it. Each `*_revision` changes when what it names does,
  // so a view redraws only what changed.
  struct Editor {
    explicit Editor(Memory& made_in, std::uint64_t pane);

    [[nodiscard]] const Grid* grid(std::uint32_t id) const noexcept;

    // What its grids are made in.
    Memory& memory;
    std::uint64_t pane_id;
    // The grids, in the order Neovim made them.
    ds::Vec<ds::Box<Grid, Memory>, Memory> grids;
    // The last frame applied; zero before the first and after the connection was lost.
    std::uint64_t frame = 0;
    // The runtime was asked for the screen whole: what does not start over is passed by.
    bool resyncing = false;
    EditorCursor cursor;
    ds::String<Memory> mode;
    Cmdline cmdline;
    PopupMenu menu;
    Messages messages;
    // The notices given, oldest first.
    ds::Vec<Notice, Memory> notices;
    TabLine tabs;
    // The row of the default grid the status line of the whole editor is on; none while there
    // is no such line, and the window draws what Neovim drew.
    ds::Option<std::uint16_t> status_row;
    Prompt prompt;
    // What the window asks the person before the clipboard is read, shown in place of `prompt`.
    ds::Option<ClipboardRead> clipboard;
    Prompt consent;
    Picker picker;
    // A link the editor opened, until the window opens it.
    ds::String<Memory> link;
    // The files its buffers show, as the runtime last said them.
    OpenFiles files;
    // `:Telar explore` asked for the explorer, on this file or on the editor's directory, until
    // the window opens it. A review an agent's card opened asks for it on its worktree, in the
    // review's lens.
    bool explores = false;
    bool explores_review = false;
    ds::String<Memory> explore;
    // The review the window opened in it, by its worktree and source; empty when none.
    ds::String<Memory> review_root;
    ds::String<Memory> review_source;
    // The cards of the review it shows, in the order the runtime sent them.
    ds::Vec<ds::Box<ReviewCard, Memory>, Memory> cards;
    // The document of the card whose parts are coming, until it is whole.
    ds::Vec<Byte, Memory> card_parts;
    std::uint64_t next_document = 0;
    // Every frame applied.
    std::uint64_t revision = 0;
    // The grids there are, where each is placed and what of its buffer it shows.
    std::uint64_t layout_revision = 0;
    std::uint64_t cmdline_revision = 0;
    std::uint64_t menu_revision = 0;
    std::uint64_t messages_revision = 0;
    std::uint64_t tabs_revision = 0;
    std::uint64_t prompt_revision = 0;
    std::uint64_t picker_revision = 0;
    // The review's slots shown; its cards.
    std::uint64_t review_revision = 0;
    std::uint64_t cards_revision = 0;
  };

  // Cells of a grid: `rows` rows from `row`, of `columns` columns from `column`.
  struct CellArea {
    std::int32_t row = 0;
    std::int32_t column = 0;
    std::int32_t rows = 0;
    std::int32_t columns = 0;
  };

  // The lines that part a window from the ones beside it, on the cells of the default grid
  // Neovim draws them with: the column on its left when it does not start at the editor's left
  // edge, and the row above it when Neovim rules a line there, where no status line stands.
  struct WindowSeparators {
    ds::Option<CellArea> left;
    ds::Option<CellArea> above;
  };

  [[nodiscard]] WindowSeparators separators(const Editor& editor, const Grid& window) noexcept;

  // Marks the cells of row `row` of the default grid that are not drawn from it, one flag for
  // each of the row's cells: the ones under a window, which keep whatever Neovim drew there
  // before the window came, and the separators and the status line of the whole editor, which
  // the window draws itself.
  void coverDefaultRow(const Editor& editor, std::size_t row, std::span<Byte> covered) noexcept;

  // A key as Neovim names keys: one of its named keys or a character, and what is held with it.
  struct Key {
    // "Esc", "CR", "F5" and the like; empty for a character.
    std::string_view name;
    std::uint32_t codepoint = 0;
    bool control = false;
    bool alt = false;
    bool shift = false;
    bool super = false;
  };

  // A key in the notation nvim_input() reads: `a`, `<lt>`, `<C-w>`, `<S-Tab>`, `<D-s>`.
  struct KeyText {
    static constexpr std::size_t capacity = 32;

    [[nodiscard]] constexpr std::string_view view() const noexcept {
      return std::string_view{bytes.data(), size};
    }

    ds::Array<char, capacity> bytes{};
    std::uint8_t size = 0;
  };

  // How Neovim is told the key. A character typed with nothing but shift goes as itself, so
  // every combination a keyboard makes reaches Neovim and none is mistaken for another.
  [[nodiscard]] KeyText notation(const Key& key);

  // What a message of the runtime did to an editor.
  enum class Received : std::uint8_t {
    // It names no editor of this window, or it is older than what is shown.
    ignored,
    // Kept, to be shown with the frame it belongs to.
    staged,
    // A frame ended, or a prompt changed: the view shows what the editor holds now.
    presented,
    // It does not follow what the editor holds: the runtime is to send its screen whole. Said
    // once; what arrives until the screen does is ignored.
    lost,
  };

  // A review to open once its new editor shows its first frame. The tab reply names its pane.
  struct AwaitedReview {
    explicit AwaitedReview(Memory& memory);

    bool waiting = false;
    std::uint64_t pane = 0;
    std::uint64_t workspace = 0;
    // The worktree reviewed, where its tab is made.
    ds::String<Memory> root;
    ds::String<Memory> source;
    ds::String<Memory> path;
    // The worktree of a review an agent's card opened, whose tab is made at it: the explorer shows
    // the review's lens there once it opens. While `arriving`, the window is going to `workspace`,
    // and the tab is made once it shows.
    ds::String<Memory> directory;
    bool arriving = false;
  };

  // The editors of a session's panes. Opaque: only the use cases below reach it.
  class State {
    friend struct Access;

  public:
    explicit State(Memory& memory);

  private:
    Memory& memory_;
    ds::Vec<ds::Box<Editor, Memory>, Memory> editors_;
    // Counts each change of the files the editors hold: one that told its files, or left.
    std::uint64_t files_revision_ = 0;
    AwaitedReview awaited_;
  };

  // A review for awaitReview, optionally after going to its workspace.
  struct ReviewToAwait {
    std::uint64_t workspace = 0;
    std::string_view root;
    std::string_view source;
    std::string_view path;
    std::string_view directory;
    bool arriving = false;
  };

  // The review the next editor of its tab opens; the one awaited; the tab of the review the
  // window went to another workspace for was asked for; and forgets it, once it opened in pane
  // `pane_id`, which then asks for the explorer on its worktree, or once it cannot.
  void awaitReview(State& state, const ReviewToAwait& review);
  [[nodiscard]] const AwaitedReview& awaitedReview(const State& state) noexcept;
  void arrivedForReview(State& state) noexcept;
  void openedReviewTab(State& state, std::uint64_t pane_id) noexcept;
  void forgetReview(State& state, std::uint64_t pane_id = 0);
  // The editor the window opened review `source` of `root` in, while it lives: it shows another
  // file of the review in place of a new tab.
  // shortcut: a review opened by `:Telar review` in the editor is not known here, so it gets a
  // tab of its own; ask the runtime once it says which review each editor shows.
  [[nodiscard]] ds::Option<std::uint64_t> reviewing(const State& state, std::string_view root, std::string_view source) noexcept;

  // The runtime said a pane is an editor, before the message that names it.
  void announce(State& state, const PaneKindNotice& notice);

  // The pane is gone.
  void forget(State& state, std::uint64_t pane_id) noexcept;

  // The connection was lost: each editor's next frame stands alone.
  void detach(State& state) noexcept;

  // The pane was detached, or its screen is asked for whole: its editor's next frame stands
  // alone. The runtime numbers frames by its screen, so the one it sends next may have the
  // number of the last one this editor applied.
  void detach(State& state, std::uint64_t pane_id) noexcept;

  // The editor a pane is; null for a pane that is a terminal.
  [[nodiscard]] const Editor* find(const State& state, std::uint64_t pane_id) noexcept;

  Received receive(State& state, const NvimGrid& message);
  Received receive(State& state, const NvimFrame& message);
  Received receive(State& state, const NvimCmdline& message);
  Received receive(State& state, const NvimPopupMenu& message);
  Received receive(State& state, const NvimMessageList& message);
  Received receive(State& state, const NvimTabLine& message);
  Received receive(State& state, const NvimPrompt& message);
  // The review's slots of a grid, shown with their frame, and its cards, shown at once.
  Received receive(State& state, const NvimSlots& message);
  Received receive(State& state, const NvimCard& message);
  Received receive(State& state, const NvimThreadAgent& message);

  // The card of a review's slot that shows `comment`; zero names a hunk's header.
  [[nodiscard]] const ReviewCard* card(const Editor& editor, ReviewSlotKind kind, std::uint64_t id, std::uint64_t comment) noexcept;
  // The card whose document has `key`.
  [[nodiscard]] const ReviewCard* cardOfDocument(const Editor& editor, std::uint64_t key) noexcept;

  // The reply to the prompt the editor shows, which is then closed here: the runtime confirms
  // it with a prompt of its own. None when the editor shows no prompt.
  [[nodiscard]] tbc::val_a<ds::Option<NvimPromptReply>> answer(State& state, std::uint64_t pane_id, bool accepted, std::uint32_t index, tbc::val_a<std::string_view> text);

  // The prompt the editor shows: the window's question about the clipboard, while it asks one.
  [[nodiscard]] const Prompt& shownPrompt(const Editor& editor) noexcept;

  // The runtime asks to read the clipboard for an editor. What to answer at once: the read made
  // ready when the person need not be asked, or refused when it is not a read of text for an
  // editor. None while the editor asks the person, in its consent.
  [[nodiscard]] tbc::val_static<ds::Option<CompleteClipboardDesktop>> request(State& state, const ClipboardDesktopRequest& message);

  // The person's answer to the consent the editor shows; none when it shows none. The first
  // choice allows the read.
  [[nodiscard]] tbc::val_static<ds::Option<CompleteClipboardDesktop>> allow(State& state, std::uint64_t pane_id, bool accepted, std::uint32_t index);

  // The runtime executes the read the person allowed: false when it names none of an editor.
  bool execute(State& state, const ClipboardDesktopExecute& message) noexcept;

  // The read the window is to answer with what its clipboard holds, once.
  [[nodiscard]] ds::Option<ClipboardTicket> takeRead(State& state, std::uint64_t pane_id) noexcept;

  // The runtime withdrew the read: true when an editor stopped asking the person about it.
  bool withdraw(State& state, const CancelClipboardDesktop& message) noexcept;

  // Opens the picker of an editor on a source, under a directory, or gives the one it has
  // another source. False for a pane that is no editor.
  bool pick(State& state, std::uint64_t pane_id, NvimPickSource source, std::string_view root);

  // The query typed in a picker and the request that answers it; `request` zero asks nothing,
  // and the list is empty until something is asked. False for a pane without an open picker.
  bool ask(State& state, std::uint64_t pane_id, std::string_view query, std::uint64_t request);

  // The picker's directory was read again for a search.
  void refreshed(State& state, std::uint64_t pane_id) noexcept;

  // A link the editor of a pane opened, kept until the window takes it; empty to drop it.
  // False when the pane is no editor.
  bool link(State& state, std::uint64_t pane_id, std::string_view uri);

  // The files the editor's buffers show. False when they are the ones it held, or the pane is
  // no editor.
  bool hold(State& state, const NvimOpenFiles& message);

  // A number that changes when the files the editors hold do: what reads them reads them again.
  [[nodiscard]] std::uint64_t filesRevision(const State& state) noexcept;

  // The editor asked for the explorer on `path`, or on the worktree `path` in the review's lens
  // when `review`; and the window opened it. False when the pane is no editor.
  bool explore(State& state, std::uint64_t pane_id, std::string_view path, bool review = false);
  void explored(State& state, std::uint64_t pane_id) noexcept;

  // Closes an editor's picker. False when it had none open.
  bool dismiss(State& state, std::uint64_t pane_id) noexcept;

  // The message of an editor with `key` went from sight. False when it shows none such, or
  // that one already went.
  bool dismissMessage(State& state, std::uint64_t pane_id, std::uint64_t key);

  // The notices with `keys` leave the editor's: from its picker, and from sight. False when it
  // kept none of them.
  bool forget(State& state, std::uint64_t pane_id, std::span<const std::uint64_t> keys);

  // What the runtime found for a picker: the pane whose picker waited for it, or zero.
  [[nodiscard]] std::uint64_t receive(State& state, const PathResults& message);
  [[nodiscard]] std::uint64_t receive(State& state, const TextResults& message);

  // Where `query` is in a line a search of text found, from its byte `from`, as the search
  // matches it: by its bytes, and regardless of case when the query has no capital letter.
  // None when it is not there, as in a line that answers a query typed before.
  [[nodiscard]] ds::Option<std::size_t> findInLine(std::string_view line, std::string_view query, std::size_t from = 0) noexcept;

}

namespace telar::gui::features::nvim {

  struct Access {
    [[nodiscard]] static constexpr Memory& memory(State& state) noexcept {
      return state.memory_;
    }

    [[nodiscard]] static constexpr ds::Vec<ds::Box<Editor, Memory>, Memory>& editors(State& state) noexcept {
      return state.editors_;
    }

    [[nodiscard]] static constexpr const ds::Vec<ds::Box<Editor, Memory>, Memory>& editors(const State& state) noexcept {
      return state.editors_;
    }

    [[nodiscard]] static Editor* find(State& state, std::uint64_t pane_id) noexcept;

    [[nodiscard]] static constexpr std::uint64_t& filesRevision(State& state) noexcept {
      return state.files_revision_;
    }

    [[nodiscard]] static constexpr std::uint64_t filesRevision(const State& state) noexcept {
      return state.files_revision_;
    }

    [[nodiscard]] static constexpr AwaitedReview& awaited(State& state) noexcept {
      return state.awaited_;
    }

    [[nodiscard]] static constexpr const AwaitedReview& awaited(const State& state) noexcept {
      return state.awaited_;
    }
  };

}
