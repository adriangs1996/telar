import std;
import telar.msgpack;
import telar.testing;
import telar.testing.test_memory;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.nvim.frames;
import telar.runtime.nvim.redraw;
import telar.runtime.nvim.screen;
import telar.wire.nvim;
import telar.wire.review;
import telar.wire.vocabulary;

namespace {

  namespace {

    using namespace telar;
    using namespace telar::runtime;
    using telar::testing::check;

    constexpr std::uint64_t pane_id = 42;

    // What a client keeps of an editor pane: for each grid its cells, as the messages left them.
    struct Client {
      struct Grid {
        std::uint16_t columns = 0;
        std::uint16_t rows = 0;
        NvimPlacement placement = NvimPlacement::hidden;
        Byte border = 0;
        std::string title;
        std::string footer;
        std::vector<std::string> text;
        std::vector<CellStyle> style;
      };

      // Applies a grid's message as it crosses the wire: decoded from its bytes.
      void applyGrid(std::span<const Byte> payload) {
        std::vector<Byte> scratch(256 * 1024);
        DecodeStorage storage{scratch};
        const auto message = Codec::decode<NvimGrid>(payload, storage);

        check(message.pane_id == pane_id, "the grid names its pane");
        ++messages;
        touched.insert(message.grid);

        auto& grid = grids[message.grid];

        if (message.full) {
          grid.text.assign(std::size_t{message.columns} * message.rows, " ");
          grid.style.assign(std::size_t{message.columns} * message.rows, CellStyle{});
        }

        check(message.full || (grid.columns == message.columns && grid.rows == message.rows), "a grid that changes size is sent whole");
        grid.columns = message.columns;
        grid.rows = message.rows;
        grid.placement = message.placement;
        grid.border = message.border;
        grid.title = std::string{message.title};
        grid.footer = std::string{message.footer};

        for (const auto& scroll : message.scrolls) {
          this->scroll(grid, scroll);
        }

        for (const auto& span : message.spans) {
          auto reader = span.reader();
          std::size_t index = span.start;

          while (const auto cell = reader.next()) {
            grid.text[index] = std::string{textView(cell->text)};
            grid.style[index] = cell->style;
            ++index;
            ++cells;
          }

          check(index == std::size_t{span.start} + span.count, "a span holds the cells it counts");
        }
      }

      // Moves the rows a scroll names, as the runtime's own screen did.
      static void scroll(Grid& grid, const NvimScroll& scroll) {
        const bool upward = scroll.rows > 0;
        const int last = upward ? scroll.bottom - scroll.rows : scroll.top - scroll.rows - 1;

        for (int row = upward ? scroll.top : scroll.bottom - 1; row != last; row += upward ? 1 : -1) {
          for (std::size_t column = scroll.left; column < scroll.right; ++column) {
            const auto source = (static_cast<std::size_t>(row + scroll.rows) * grid.columns) + column;
            const auto target = (static_cast<std::size_t>(row) * grid.columns) + column;

            grid.text[target] = grid.text[source];
            grid.style[target] = grid.style[source];
          }
        }
      }

      void applyFrame(std::span<const Byte> payload) {
        std::vector<Byte> scratch(16 * 1024);
        DecodeStorage storage{scratch};
        const auto message = Codec::decode<NvimFrame>(payload, storage);

        check(message.base_frame_id == 0 || message.base_frame_id == frame, "a frame changes the one the client has");
        if (message.base_frame_id == 0) {
          std::erase_if(grids, [&](const auto& entry) {
            return !touched.contains(entry.first);
          });
        }

        touched.clear();

        for (const auto removed : message.removed) {
          grids.erase(removed);
        }

        frame = message.frame_id;
        cursor_grid = message.cursor_grid;
        mode = std::string{message.mode};
      }

      std::map<std::uint32_t, Grid> grids;
      std::set<std::uint32_t> touched;
      std::uint64_t frame = 0;
      std::uint32_t cursor_grid = 0;
      std::string mode;
      std::size_t messages = 0;
      std::size_t cells = 0;
    };

    // Sends the client what it lacks, and says how many grid messages and cells that took.
    struct Sent {
      std::size_t messages = 0;
      std::size_t cells = 0;
    };

    Sent deliver(NvimFrames& frames, const NvimScreen& screen, Client& client) {
      const auto messages = client.messages;
      const auto cells = client.cells;

      check(screen.settled(), "a frame is made of a settled screen");
      frames.begin(screen, {.pane_id = pane_id, .seen = client.frame});
      client.touched.clear();

      for (auto payload = frames.next(screen); !payload.empty(); payload = frames.next(screen)) {
        client.applyGrid(payload);
      }

      client.applyFrame(frames.end(screen));
      return {.messages = client.messages - messages, .cells = client.cells - cells};
    }

    // A message of the frame, decoded from the bytes the encoder wrote; what it views lasts
    // until the encoder writes the next.
    template <typename Message>
    Message decoded(std::span<const Byte> payload, std::span<Byte> scratch) {
      DecodeStorage storage{scratch};

      check(!payload.empty(), "the message was written");
      return Codec::decode<Message>(payload, storage);
    }

    // Writes the frame's grids and leaves the encoder ready for what follows them.
    void skipGrids(NvimFrames& frames, const NvimScreen& screen) {
      while (!frames.next(screen).empty()) {
      }
    }

    std::string cellText(const NvimScreen& screen, const NvimCell& cell) {
      ds::Array<char, NvimCell::text_capacity> storage{};
      const auto size = screen.copyText(cell, storage.viewMut());

      return {storage.data(), size};
    }

    // Whether the client shows, cell for cell, what the screen holds.
    bool mirrors(const NvimScreen& screen, const Client& client) {
      if (client.grids.size() != screen.grids().size() || client.frame != screen.flushed()) {
        return false;
      }

      for (const auto& grid : screen.grids()) {
        const auto found = client.grids.find(grid->id);
        if (found == client.grids.end() || found->second.columns != grid->columns || found->second.rows != grid->rows || found->second.placement != grid->placement) {
          return false;
        }

        for (std::size_t index = 0; index < grid->cells.size(); ++index) {
          if (found->second.text[index] != cellText(screen, grid->cells[index])) {
            return false;
          }
        }
      }

      return true;
    }

    // One redraw notification: `events` writes `count` `[name, [parameters]]` events.
    template <typename Events>
    void redraw(NvimScreen& screen, ConcurrentMemory& memory, std::uint32_t count, Events events) {
      std::vector<std::uint8_t> bytes(4 * 1024 * 1024);
      msgpack::Writer writer{bytes};

      writer.array(count + 1);
      events(writer);
      writer.array(2);
      writer.string("flush");
      writer.array(0);
      check(!writer.overflowed(), "the notification fits");
      check(applyRedraw(screen, writer.written(), memory).accepted, "the redraw is applied");
    }

    void event(msgpack::Writer& writer, std::string_view name, std::initializer_list<std::int64_t> values) {
      writer.array(2);
      writer.string(name);
      writer.array(static_cast<std::uint32_t>(values.size()));

      for (const auto value : values) {
        writer.integer(value);
      }
    }

    // A grid_line that fills `columns` cells of a row with one character and highlight.
    void fill(msgpack::Writer& writer, std::uint32_t grid, std::uint32_t row, std::string_view text, std::uint32_t columns, std::uint32_t highlight = 0) {
      writer.array(2);
      writer.string("grid_line");
      writer.array(5);
      writer.unsignedInteger(grid);
      writer.unsignedInteger(row);
      writer.unsignedInteger(0);
      writer.array(1);
      writer.array(3);
      writer.string(text);
      writer.unsignedInteger(highlight);
      writer.unsignedInteger(columns);
      writer.boolean(false);
    }

    void snapshotThenChanges() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;

      redraw(screen, memory, 6, [](msgpack::Writer& writer) {
        event(writer, "default_colors_set", {0xdcdccc, -1, -1, 0, 0});
        writer.array(3);
        writer.string("hl_attr_define");
        writer.array(4);
        writer.unsignedInteger(7);
        writer.map(3);
        writer.string("foreground");
        writer.unsignedInteger(0xf0dfaf);
        writer.string("bold");
        writer.boolean(true);
        writer.string("undercurl");
        writer.boolean(true);
        writer.map(0);
        writer.array(0);
        writer.array(4);
        writer.unsignedInteger(8);
        writer.map(1);
        writer.string("url");
        writer.string("https://example.com/docs");
        writer.map(0);
        writer.array(0);
        event(writer, "grid_resize", {1, 8, 3});
        fill(writer, 1, 0, "a", 8);
        fill(writer, 1, 1, "b", 8, 7);
        fill(writer, 1, 2, "c", 8, 8);
      });

      check(NvimFrames::pending(screen, client.frame), "a client without a frame lacks the screen");

      const auto first = deliver(frames, screen, client);

      check(mirrors(screen, client) && first.messages == 1 && first.cells == 24, "a client without a frame is sent every cell");
      check(!NvimFrames::pending(screen, client.frame), "and then lacks nothing");

      const auto& highlighted = client.grids[1].style[8];
      const CellColor accent{.kind = CellColor::Kind::rgb, .channels = {0xf0, 0xdf, 0xaf}};

      check(highlighted.foreground == accent && highlighted.background == CellColor{}, "a highlight's color, and the client's own for the one Neovim leaves unset");
      check((highlighted.flags & std::to_underlying(CellAttribute::bold)) != 0 && (highlighted.flags >> 8U) == std::to_underlying(UnderlineStyle::curly), "its attributes and its underline");
      check(client.grids[1].style[0].foreground == CellColor{} && client.grids[1].style[0].background == CellColor{}, "a cell without a highlight is drawn in the client's own colors, whatever Neovim's defaults are");

      const auto& linked = client.grids[1].style[16];

      check((linked.flags & CellStyle::link) != 0 && ((linked.flags >> 8U) & 7U) == std::to_underlying(UnderlineStyle::single), "a cell whose highlight names a URL says it is a link, and is underlined");
      check((highlighted.flags & CellStyle::link) == 0, "and no other cell does");

      redraw(screen, memory, 1, [](msgpack::Writer& writer) {
        fill(writer, 1, 2, "z", 8);
      });

      const auto second = deliver(frames, screen, client);

      check(mirrors(screen, client) && second.messages == 1 && second.cells == 8, "then only the row that changed");
    }

    // msg_set_pos names grid zero while Neovim has no grid for messages, and a window may be
    // placed before it is given a size: neither is a grid a client can be sent.
    void unsizedGridsAreNotSent() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;

      redraw(screen, memory, 3, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 4, 2});
        writer.array(2);
        writer.string("msg_set_pos");
        writer.array(6);
        writer.unsignedInteger(0);
        writer.unsignedInteger(1);
        writer.boolean(false);
        writer.string("");
        writer.unsignedInteger(200);
        writer.unsignedInteger(0);
        event(writer, "win_pos", {7, 1000, 0, 0, 4, 2});
      });

      check(screen.grid(0) == nullptr, "no grid is made for the messages Neovim has no grid for");
      check(deliver(frames, screen, client).messages == 1 && client.grids.size() == 1 && client.grids.contains(1), "a grid without a size is not sent");
      redraw(screen, memory, 1, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {7, 4, 2});
      });
      check(deliver(frames, screen, client).messages == 1 && client.grids.contains(7) && client.grids[7].placement == NvimPlacement::window, "once it has one, it is sent with where it goes");
    }

    void placementAloneSendsNoCells() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;

      redraw(screen, memory, 2, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 4, 2});
        event(writer, "grid_resize", {2, 4, 2});
      });
      deliver(frames, screen, client);
      redraw(screen, memory, 1, [](msgpack::Writer& writer) {
        event(writer, "win_pos", {2, 1000, 0, 0, 4, 2});
      });

      const auto sent = deliver(frames, screen, client);

      check(mirrors(screen, client) && sent.messages == 1 && sent.cells == 0, "a grid that only moved is sent without cells");
      check(client.grids[2].placement == NvimPlacement::window, "the client learns where it is shown");
    }

    // A float's frame comes from its window's configuration, after the float is placed: it is
    // asked for once for each place, and sent when it changes.
    void floatFrameIsSentWhenItChanges() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;
      constexpr std::uint64_t window = 1004;

      redraw(screen, memory, 3, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 8, 4});
        event(writer, "grid_resize", {4, 6, 3});
        writer.array(2);
        writer.string("win_float_pos");
        writer.array(11);
        writer.unsignedInteger(4);
        writer.unsignedInteger(window);
        writer.string("NW");
        writer.unsignedInteger(1);
        writer.floating(1);
        writer.floating(1);
        writer.boolean(true);
        writer.unsignedInteger(50);
        writer.unsignedInteger(1);
        writer.integer(1);
        writer.integer(1);
      });
      deliver(frames, screen, client);
      check(client.grids[4].placement == NvimPlacement::floating && client.grids[4].border == 0 && client.grids[4].title.empty(), "a float starts without a frame");
      check(screen.nextUnframed() == window && screen.nextUnframed() == 0, "its frame is asked for once");
      check(!screen.decorate(77, {.border = max_nvim_border, .title = "Other"}), "a frame for a window no float shows changes nothing");
      check(screen.settled() && screen.decorate(window, {.border = max_nvim_border, .title = "Keys", .footer = "esc close"}), "the frame of the float is taken");
      check(!screen.settled(), "and waits for a flush as any change does");
      screen.flush();

      const auto sent = deliver(frames, screen, client);

      check(sent.messages == 1 && sent.cells == 0, "the frame alone is sent without cells");
      check(client.grids[4].border == max_nvim_border && client.grids[4].title == "Keys" && client.grids[4].footer == "esc close", "the client learns the frame");
      check(!screen.decorate(window, {.border = max_nvim_border, .title = "Keys", .footer = "esc close"}) && screen.nextUnframed() == 0, "the same frame again changes nothing and is not asked for again");
    }

    // What an agent reads of an editor pane is what its screen shows: windows and floats over
    // the default grid, each row without the blanks it ends with.
    void screenTextIsComposed() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};

      redraw(screen, memory, 7, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 8, 3});
        fill(writer, 1, 0, "b", 8);
        fill(writer, 1, 2, "s", 8);
        event(writer, "grid_resize", {2, 4, 2});
        event(writer, "win_pos", {2, 1000, 0, 2, 4, 2});
        fill(writer, 2, 0, "w", 4);
        fill(writer, 2, 1, "x", 2);
      });

      ds::String<ConcurrentMemory> text{memory};

      check(composeText(screen, 3, text, 4096) && text.view() == "bbwwwwbb\n  xx\nssssssss\n", "a window's cells stand over the grid under it");
      text.clear();
      check(composeText(screen, 1, text, 4096) && text.view() == "bbwwwwbb\n", "only the rows asked for");
      text.clear();
      check(!composeText(screen, 3, text, 8), "what does not fit says so");
    }

    void scrollIsReplayed() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;

      redraw(screen, memory, 4, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 4, 3});
        fill(writer, 1, 0, "a", 4);
        fill(writer, 1, 1, "b", 4);
        fill(writer, 1, 2, "c", 4);
      });
      deliver(frames, screen, client);
      redraw(screen, memory, 2, [](msgpack::Writer& writer) {
        event(writer, "grid_scroll", {1, 0, 3, 0, 4, 1, 0});
        fill(writer, 1, 2, "d", 4);
      });

      const auto sent = deliver(frames, screen, client);

      check(mirrors(screen, client) && sent.cells == 4, "a client one scroll behind moves its rows and is sent the new one");

      // Two scrolls in flushes of their own: a client that missed the first cannot replay the second.
      Client behind = client;

      redraw(screen, memory, 2, [](msgpack::Writer& writer) {
        event(writer, "grid_scroll", {1, 0, 3, 0, 4, 1, 0});
        fill(writer, 1, 2, "e", 4);
      });
      deliver(frames, screen, client);
      redraw(screen, memory, 2, [](msgpack::Writer& writer) {
        event(writer, "grid_scroll", {1, 0, 3, 0, 4, -1, 0});
        fill(writer, 1, 0, "f", 4);
      });
      check(mirrors(screen, client) == false && deliver(frames, screen, client).cells == 4 && mirrors(screen, client), "a scroll down is replayed as well");
      check(deliver(frames, screen, behind).cells == 12 && mirrors(screen, behind), "a client that missed a scroll is sent the grid whole");
    }

    void removedGridsAreForgotten() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;

      redraw(screen, memory, 2, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 4, 2});
        event(writer, "grid_resize", {9, 4, 2});
      });
      deliver(frames, screen, client);
      check(client.grids.contains(9));
      redraw(screen, memory, 1, [](msgpack::Writer& writer) {
        event(writer, "grid_destroy", {9});
      });
      deliver(frames, screen, client);
      check(mirrors(screen, client) && !client.grids.contains(9), "a grid Neovim destroyed leaves the client");

      // A client that reconnects with nothing is sent the grids that are left, and no others.
      Client late;

      late.grids[9] = {};
      deliver(frames, screen, late);
      check(mirrors(screen, late), "a client that starts over forgets the grids it is not sent");
    }

    void largeGridCrossesInSeveralMessages() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};
      Client client;
      constexpr std::uint32_t columns = 400;
      constexpr std::uint32_t rows = 300;

      redraw(screen, memory, rows + 1, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, columns, rows});

        for (std::uint32_t row = 0; row < rows; ++row) {
          fill(writer, 1, row, row % 2 == 0 ? "x" : "ñ", columns, row % 5);
        }
      });

      const auto sent = deliver(frames, screen, client);

      check(mirrors(screen, client) && sent.cells == std::size_t{columns} * rows, "every cell of a large grid arrives");
      check(sent.messages == (std::size_t{columns} * rows + NvimFrames::message_cells - 1) / (NvimFrames::message_cells / columns * columns), "in as many messages as its cells need");
      check(client.frame == screen.flushed() && frames.frame() == screen.flushed(), "all of them one frame");
    }

    void cursorAndMode() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};

      redraw(screen, memory, 4, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 4, 2});
        writer.array(2);
        writer.string("mode_info_set");
        writer.array(2);
        writer.boolean(true);
        writer.array(2);
        writer.map(1);
        writer.string("cursor_shape");
        writer.string("block");
        writer.map(2);
        writer.string("cursor_shape");
        writer.string("vertical");
        writer.string("cell_percentage");
        writer.unsignedInteger(25);
        writer.array(2);
        writer.string("mode_change");
        writer.array(2);
        writer.string("insert");
        writer.unsignedInteger(1);
        event(writer, "grid_cursor_goto", {1, 1, 3});
      });

      std::vector<Byte> scratch(16 * 1024);

      frames.begin(screen, {.pane_id = pane_id, .seen = 0});
      skipGrids(frames, screen);
      const auto frame = decoded<NvimFrame>(frames.end(screen), scratch);

      check(frame.frame_id == 1 && frame.base_frame_id == 0 && frame.cursor_grid == 1 && frame.cursor_row == 1 && frame.cursor_column == 3 && frame.cursor_visible, "where the cursor is");
      check(frame.cursor_shape == CursorShape::bar && frame.cursor_percentage == 25 && frame.mode == "insert", "its shape in the mode Neovim is in");
      check(!frame.status_line, "no status line of the whole editor until Neovim's side says where it is");

      screen.statusLine(std::uint16_t{1});
      frames.begin(screen, {.pane_id = pane_id, .seen = frame.frame_id});
      skipGrids(frames, screen);
      const auto placed = decoded<NvimFrame>(frames.end(screen), scratch);

      check(placed.status_line && placed.status_row == 1, "each frame says on which row it is");
    }

  }

  namespace {

    void surfacesAreSentWhenTheyChange() {
      testing::TestMemory adapter;
      ConcurrentMemory& memory = adapter;
      NvimScreen screen{memory};
      NvimFrames frames{memory};

      redraw(screen, memory, 4, [](msgpack::Writer& writer) {
        event(writer, "grid_resize", {1, 20, 4});
        // cmdline_show: content, position, first character, prompt, indent, level.
        writer.array(2);
        writer.string("cmdline_show");
        writer.array(6);
        writer.array(1);
        writer.array(2);
        writer.unsignedInteger(0);
        writer.string("write");
        writer.unsignedInteger(5);
        writer.string(":");
        writer.string("");
        writer.unsignedInteger(0);
        writer.unsignedInteger(1);
        // popupmenu_show: items of word, kind, menu and info, then selected, row, column, grid.
        writer.array(2);
        writer.string("popupmenu_show");
        writer.array(5);
        writer.array(2);
        for (const auto word : {"write", "wall"}) {
          writer.array(4);
          writer.string(word);
          writer.string("cmd");
          writer.string("");
          writer.string(std::string_view{word} == "wall" ? "writes every buffer" : "");
        }
        writer.integer(0);
        writer.unsignedInteger(0);
        writer.unsignedInteger(0);
        writer.integer(-1);
        // tabline_update: current tab, tabs, current buffer, buffers.
        writer.array(2);
        writer.string("tabline_update");
        writer.array(4);
        writer.unsignedInteger(1);
        writer.array(1);
        writer.map(2);
        writer.string("tab");
        writer.unsignedInteger(1);
        writer.string("name");
        writer.string("main.cpp");
        writer.unsignedInteger(3);
        writer.array(0);
      });

      std::vector<Byte> scratch(64 * 1024);

      frames.begin(screen, {.pane_id = pane_id, .seen = 0});
      skipGrids(frames, screen);

      const auto line = decoded<NvimCmdline>(frames.cmdline(screen), scratch);

      check(line.visible && line.first == ':' && line.text == "write" && line.position == 5 && line.level == 1 && line.frame_id == 1, "the command line as Neovim has it");
      check(line.runs.empty(), "text without a highlight is sent without runs");

      const auto menu = decoded<NvimPopupMenu>(frames.popupMenu(screen), scratch);

      check(menu.visible && !menu.keeps_items && menu.selected == 0 && menu.grid == -1 && menu.total == 2 && menu.items.size() == 2 && menu.items[1].word == "wall" && menu.items[0].kind == "cmd", "the completion menu with its items");

      const auto tabs = decoded<NvimTabLine>(frames.tabLine(screen), scratch);

      check(tabs.current_tab == 1 && tabs.tabs.size() == 1 && tabs.tabs[0].name == "main.cpp", "the tabs by name");
      check(frames.messageList(screen).empty(), "a surface that never changed is not sent");
      check(frames.openFiles(screen).empty(), "nor are the files of an editor that told none");

      // The files its buffers show go to a client that has not seen them, and once.
      const std::array shown{NvimOpenFile{.path = "/work/main.cpp", .modified = true}, NvimOpenFile{.path = "/work/README.md"}};

      check(screen.showFiles(shown) && !screen.showFiles(shown));

      const auto files = decoded<NvimOpenFiles>(frames.openFiles(screen), scratch);

      check(files.pane_id == pane_id && files.files.size() == 2 && files.files[0].path == "/work/main.cpp" && files.files[0].modified && files.files[1].path == "/work/README.md" && !files.files[1].modified);

      // The selection moves: the client keeps the items it has.
      redraw(screen, memory, 1, [](msgpack::Writer& writer) {
        event(writer, "popupmenu_select", {1});
      });
      frames.begin(screen, {.pane_id = pane_id, .seen = 1});
      skipGrids(frames, screen);

      const auto moved = decoded<NvimPopupMenu>(frames.popupMenu(screen), scratch);

      check(moved.keeps_items && moved.items.empty() && moved.selected == 1, "a selection that moved is sent without the items");
      check(menu.info.empty() && moved.info == "writes every buffer", "but with what the item now selected says of itself");
      check(frames.cmdline(screen).empty() && frames.tabLine(screen).empty(), "and the surfaces that did not change are left alone");

      redraw(screen, memory, 2, [](msgpack::Writer& writer) {
        event(writer, "popupmenu_hide", {});
        event(writer, "cmdline_hide", {1, 0});
      });
      frames.begin(screen, {.pane_id = pane_id, .seen = 2});
      skipGrids(frames, screen);
      check(!decoded<NvimPopupMenu>(frames.popupMenu(screen), scratch).visible, "a menu that closed says so");
      check(!decoded<NvimCmdline>(frames.cmdline(screen), scratch).visible, "and so does the command line");
    }

  }

  // The command line's text keeps Neovim's highlights, run after run, in the styles they draw.
  void commandLineKeepsItsHighlights() {
    testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    NvimScreen screen{memory};
    NvimFrames frames{memory};

    redraw(screen, memory, 3, [](msgpack::Writer& writer) {
      event(writer, "grid_resize", {1, 20, 4});
      writer.array(2);
      writer.string("hl_attr_define");
      writer.array(4);
      writer.unsignedInteger(7);
      writer.map(2);
      writer.string("foreground");
      writer.unsignedInteger(0xf0dfaf);
      writer.string("bold");
      writer.boolean(true);
      writer.map(0);
      writer.array(0);
      writer.array(2);
      writer.string("cmdline_show");
      writer.array(6);
      writer.array(2);
      for (const auto& [highlight, text] : {std::pair{7U, "wr"}, std::pair{0U, "ite"}}) {
        writer.array(2);
        writer.unsignedInteger(highlight);
        writer.string(text);
      }
      writer.unsignedInteger(5);
      writer.string(":");
      writer.string("");
      writer.unsignedInteger(0);
      writer.unsignedInteger(1);
    });

    std::vector<Byte> scratch(16 * 1024);

    frames.begin(screen, {.pane_id = 3, .seen = 0});
    skipGrids(frames, screen);
    const auto line = decoded<NvimCmdline>(frames.cmdline(screen), scratch);
    const CellColor highlighted{.kind = CellColor::Kind::rgb, .channels = {0xf0, 0xdf, 0xaf}};

    check(line.text == "write" && line.runs.size() == 2, "a run for each piece of the line");
    check(line.runs[0].bytes == 2 && line.runs[0].style.foreground == highlighted && (line.runs[0].style.flags & std::to_underlying(CellAttribute::bold)) != 0, "the highlighted piece in its style");
    check(line.runs[1].bytes == 3 && line.runs[1].style.foreground.kind == CellColor::Kind::default_color, "the rest in the default one");
  }

  // Neovim sends `:` uncolored: the configuration's colors stand in while they are of the text
  // the line shows, and what the line completes names the kind of each word.
  void commandLineTakesTheConfigurationsColors() {
    testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    NvimScreen screen{memory};
    NvimFrames frames{memory};
    const ds::Array<NvimColoredRun, 2> runs{
        NvimColoredRun{.bytes = 3, .highlight = {.foreground = 0x7aa2f7, .attributes = NvimHighlight::bold}},
        NvimColoredRun{.bytes = 5},
    };

    redraw(screen, memory, 3, [](msgpack::Writer& writer) {
      event(writer, "grid_resize", {1, 20, 4});
      writer.array(2);
      writer.string("cmdline_show");
      writer.array(6);
      writer.array(1);
      writer.array(2);
      writer.unsignedInteger(0);
      writer.string("lua x()");
      writer.unsignedInteger(7);
      writer.string(":");
      writer.string("");
      writer.unsignedInteger(0);
      writer.unsignedInteger(1);
      writer.array(2);
      writer.string("popupmenu_show");
      writer.array(5);
      writer.array(2);
      for (const auto* word : {"src/", "main.rs"}) {
        writer.array(4);
        writer.string(word);
        writer.string("");
        writer.string("");
        writer.string("");
      }
      writer.integer(-1);
      writer.integer(0);
      writer.integer(0);
      writer.integer(-1);
    });

    check(!screen.colorCommandLine("lua y()", runs.view(), "file"), "colors of another text leave the line as it is");
    check(screen.colorCommandLine("lua x()", runs.view(), "file"), "colors of the text shown send it again");

    std::vector<Byte> scratch(16 * 1024);

    frames.begin(screen, {.pane_id = 3, .seen = 0});
    skipGrids(frames, screen);
    const auto line = decoded<NvimCmdline>(frames.cmdline(screen), scratch);
    const CellColor colored{.kind = CellColor::Kind::rgb, .channels = {0x7a, 0xa2, 0xf7}};

    check(line.runs.size() == 2 && line.runs[0].bytes == 3 && line.runs[0].style.foreground == colored, "the colored piece in its color");
    check((line.runs[0].style.flags & std::to_underlying(CellAttribute::bold)) != 0, "and its attributes");
    check(line.runs[1].style.foreground.kind == CellColor::Kind::default_color, "the rest in the default one");

    std::vector<Byte> menu_scratch(16 * 1024);
    const auto menu = decoded<NvimPopupMenu>(frames.popupMenu(screen), menu_scratch);

    check(menu.items.size() == 2 && menu.items[0].kind == "folder" && menu.items[1].kind == "file", "a completed path is a folder or a file");
  }

  const telar::testing::Case case_highlights{"nvim_frames.command_line_keeps_its_highlights", commandLineKeepsItsHighlights};
  const telar::testing::Case case_colors{"nvim_frames.command_line_takes_the_configurations_colors", commandLineTakesTheConfigurationsColors};
  const telar::testing::Case case_surfaces{"nvim_frames.surfaces_are_sent_when_they_change", surfacesAreSentWhenTheyChange};
  const telar::testing::Case case_snapshot{"nvim_frames.snapshot_then_changes", snapshotThenChanges};
  const telar::testing::Case case_unsized{"nvim_frames.unsized_grids_are_not_sent", unsizedGridsAreNotSent};
  const telar::testing::Case case_placement{"nvim_frames.placement_alone_sends_no_cells", placementAloneSendsNoCells};
  const telar::testing::Case case_scroll{"nvim_frames.scroll_is_replayed", scrollIsReplayed};
  const telar::testing::Case case_frame{"nvim_frames.float_frame_is_sent_when_it_changes", floatFrameIsSentWhenItChanges};
  const telar::testing::Case case_text{"nvim_frames.screen_text_is_composed", screenTextIsComposed};
  // hl_attr_define of highlight `id`, made of the groups `names` as ext_hlstate says.
  void defineSlot(msgpack::Writer& writer, std::uint32_t id, std::initializer_list<std::string_view> names) {
    writer.array(2);
    writer.string("hl_attr_define");
    writer.array(4);
    writer.unsignedInteger(id);
    writer.map(1);
    writer.string("background");
    writer.unsignedInteger(0x3f3f3f);
    writer.map(0);
    writer.array(static_cast<std::uint32_t>(names.size()));
    for (const auto name : names) {
      writer.map(2);
      writer.string("kind");
      writer.string("syntax");
      writer.string("hi_name");
      writer.string(name);
    }
  }

  // A row of grid 2 of a slot: four blank cells, then one of the slot's, then five blank.
  void slotLine(msgpack::Writer& writer, std::uint32_t row, std::uint32_t highlight) {
    writer.array(2);
    writer.string("grid_line");
    writer.array(5);
    writer.unsignedInteger(2);
    writer.unsignedInteger(row);
    writer.unsignedInteger(0);
    writer.array(3);
    writer.array(3);
    writer.string(" ");
    writer.unsignedInteger(0);
    writer.unsignedInteger(4);
    writer.array(2);
    writer.string(" ");
    writer.unsignedInteger(highlight);
    writer.array(3);
    writer.string(" ");
    writer.unsignedInteger(0);
    writer.unsignedInteger(5);
    writer.boolean(false);
  }

  // The slots a frame for a client that has frame `seen` sends.
  std::vector<NvimSlot> slotsOf(NvimFrames& frames, const NvimScreen& screen, std::uint64_t seen) {
    std::vector<NvimSlot> found;
    std::vector<Byte> scratch(64 * 1024);

    frames.begin(screen, {.pane_id = pane_id, .seen = seen});
    while (!frames.next(screen).empty()) {
    }

    for (auto payload = frames.slots(screen); !payload.empty(); payload = frames.slots(screen)) {
      DecodeStorage storage{scratch};
      const auto message = Codec::decode<NvimSlots>(payload, storage);

      check(message.pane_id == pane_id && message.grid == 2, "the slots name their pane and grid");
      found.insert(found.end(), message.slots.begin(), message.slots.end());
    }

    static_cast<void>(frames.end(screen));
    return found;
  }

  // The review module's slots: rows whose cells use a highlight its groups made, found by the
  // group's name that ext_hlstate gives, and sent with the grid's frame.
  void reviewSlots() {
    testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    NvimScreen screen{memory};
    NvimFrames frames{memory};

    redraw(screen, memory, 2, [](msgpack::Writer& writer) {
      event(writer, "grid_resize", {2, 10, 6});
      fill(writer, 2, 0, "a", 10);
    });
    check(slotsOf(frames, screen, 0).empty(), "an editor that never defined a slot sends none");

    redraw(screen, memory, 6, [&](msgpack::Writer& writer) {
      defineSlot(writer, 9, {"TelarReviewSlot_12"});
      defineSlot(writer, 10, {"Normal", "TelarReviewHunk_3"});
      defineSlot(writer, 11, {"TelarReviewSlot_x"});
      slotLine(writer, 1, 10);
      slotLine(writer, 2, 9);
      slotLine(writer, 3, 9);
    });

    const auto found = slotsOf(frames, screen, 0);

    check(found.size() == 2, "a hunk header and one thread");
    check(found[0].kind == ReviewSlotKind::hunk && found[0].id == 3 && found[0].row == 1 && found[0].rows == 1 && found[0].indent == 4, "the header, at its column");
    check(found[1].kind == ReviewSlotKind::card && found[1].id == 12 && found[1].row == 2 && found[1].rows == 2 && found[1].indent == 4, "the thread's rows, in one slot");
    check(!screen.slotOf(11), "a name that is not a slot's marks nothing");
    check(slotsOf(frames, screen, screen.flushed()).empty(), "a grid that did not change sends no slots again");

    redraw(screen, memory, 2, [&](msgpack::Writer& writer) {
      fill(writer, 2, 2, "b", 10);
      fill(writer, 2, 3, "b", 10);
    });

    const auto after = slotsOf(frames, screen, screen.flushed() - 1);

    check(after.size() == 1 && after[0].kind == ReviewSlotKind::hunk, "a grid whose slot went says so");
  }

  // Issue #30's table, as Neovim 0.12.5 drew it (`nvim-embed-probe --slots`): a slot of 3 rows
  // under line 50 of a 200-line buffer, in a window of 12 rows, scrolled by grid_line and
  // grid_scroll. A slot the top cuts says how many of its rows are above it.
  void reviewSlotViews() {
    testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    NvimScreen screen{memory};
    NvimFrames frames{memory};
    constexpr std::uint32_t rows = 12;
    constexpr std::uint32_t slot_highlight = 9;

    // The rows of the buffer as the window shows them, from 0: lines 1 to 50, the slot's 3, then
    // lines 51 to 200.
    const auto draw = [&](msgpack::Writer& writer, std::uint32_t row, std::uint32_t shown) {
      if (shown >= 50 && shown < 53) {
        slotLine(writer, row, slot_highlight);
      } else {
        fill(writer, 2, row, "x", 10);
      }
    };
    const auto view = [&](std::uint32_t top) {
      redraw(screen, memory, rows, [&](msgpack::Writer& writer) {
        for (std::uint32_t row = 0; row < rows; ++row) {
          draw(writer, row, top + row);
        }
      });
      return slotsOf(frames, screen, 0);
    };
    const auto scrolled = [&](std::uint32_t top) {
      redraw(screen, memory, 2, [&](msgpack::Writer& writer) {
        event(writer, "grid_scroll", {2, 0, rows, 0, 10, 1, 0});
        draw(writer, rows - 1, top + rows - 1);
      });
      return slotsOf(frames, screen, 0);
    };
    const auto is = [](const std::vector<NvimSlot>& found, std::uint16_t row, std::uint16_t count, std::uint16_t hidden) {
      return found.size() == 1 && found[0].id == 7 && found[0].row == row && found[0].rows == count && found[0].hidden_above == hidden;
    };

    redraw(screen, memory, 2, [&](msgpack::Writer& writer) {
      event(writer, "grid_resize", {2, 10, rows});
      defineSlot(writer, slot_highlight, {"TelarReviewSlot_7"});
    });
    check(is(view(51), 0, 2, 0), "rows the top cuts, before the editor says how many it keeps, hide none");
    screen.slotRows("TelarReviewSlot_7", 3);

    check(is(view(44), 6, 3, 0), "line 45 at the top: rows 6 to 8, right under line 50");
    check(is(view(39), 11, 1, 0), "line 40 at the top: row 11 alone, the bottom cuts the rest");
    check(is(view(49), 1, 3, 0), "line 50 at the top: rows 1 to 3");
    check(is(scrolled(50), 0, 3, 0), "one Ctrl-E with smoothscroll: rows 0 to 2, the view starts in the slot");
    check(is(scrolled(51), 0, 2, 1), "one more: rows 0 and 1, one hidden above");
    check(is(scrolled(52), 0, 1, 2), "and one more: row 0, two hidden above");
    check(view(99).empty(), "line 100 at the top: no slot");
  }

  const telar::testing::Case case_review_slots{"nvim_frames.review_slots", reviewSlots};
  const telar::testing::Case case_review_slot_views{"nvim_frames.review_slot_views", reviewSlotViews};
  const telar::testing::Case case_removed{"nvim_frames.removed_grids_are_forgotten", removedGridsAreForgotten};
  const telar::testing::Case case_large{"nvim_frames.large_grid_crosses_in_several_messages", largeGridCrossesInSeveralMessages};
  const telar::testing::Case case_cursor{"nvim_frames.cursor_and_mode", cursorAndMode};

}
