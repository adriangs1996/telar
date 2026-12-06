module telar.runtime.nvim.editor;

import std;
import telar.tbc;
import telar.msgpack;
import telar.base.ds;
import telar.base.text.utf8;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.wire.editor;
import telar.wire.nvim;
import telar.wire.pane_io;
import telar.wire.vocabulary;
import telar.runtime.nvim.redraw;
import telar.runtime.nvim.rpc;
import telar.runtime.nvim.screen;

namespace telar::runtime {

  namespace {

    // The bytes a call needs besides the text it carries: its head, its method and its numbers.
    constexpr std::size_t call_overhead = 128;
    constexpr std::size_t paste_piece = std::size_t{32} * 1024;
    constexpr std::size_t attach_room = 256;
    constexpr std::uint64_t version_major_weight = 1000;
    constexpr tbc::val_static<std::string_view> unreadable_api = "Neovim described its API in a form the runtime does not read";

    // One request: its id, its method, how many parameters follow and the bytes they may take.
    struct Call {
      std::uint32_t id = 0;
      std::string_view method;
      std::uint32_t parameters = 0;
      std::size_t room = 0;
    };

    // Writes a message into the queue through `write`; nothing is queued when it does not fit.
    template <typename Write>
    bool enqueue(ByteQueue<ConcurrentMemory>& output, std::size_t capacity, Write write) {
      const auto before = output.readable().size();

      try {
        msgpack::Writer writer{output.appendUninitialized(capacity)};

        write(writer);

        const bool fits = !writer.overflowed();
        const auto size = writer.written().size();

        output.truncate(fits ? before + size : before);
        return fits;
      } catch (const std::exception&) {
        output.truncate(before);
        return false;
      }
    }

    // Queues `[0, id, method, [parameters...]]`, the parameters by `write`.
    template <typename Write>
    bool request(ByteQueue<ConcurrentMemory>& output, const Call& call, Write write) {
      return enqueue(output, call_overhead + call.method.size() + call.room, [&](msgpack::Writer& writer) {
        constexpr std::uint32_t request_items = 4;

        writer.array(request_items);
        writer.unsignedInteger(static_cast<std::uint64_t>(NvimMessageType::request));
        writer.unsignedInteger(call.id);
        writer.string(call.method);
        writer.array(call.parameters);
        write(writer);
      });
    }

    // What an embedded Neovim is taught: `bootstrap`, run before it reads the user's
    // configuration, and telar's modules, which it loads from the runtime instead of from disk.
#include "nvim_scripts.inc"

    // The modules, by the name Lua requires each with.
    using Module = std::pair<std::string_view, std::string_view>;
    constexpr ds::Array<Module, 5> modules{
        Module{"telar", module_telar},
        Module{"telar.theme", module_theme},
        Module{"telar.tint", module_tint},
        Module{"telar.navigate", module_navigate},
        Module{"telar.review", module_review},
    };

    constexpr std::string_view answer_script = "__telar_prompt_answer(...)";

    constexpr std::string_view sideName(PaneDirection direction) noexcept {
      switch (direction) {
      case PaneDirection::left:
        return "left";
      case PaneDirection::right:
        return "right";
      case PaneDirection::up:
        return "up";
      case PaneDirection::down:
        return "down";
      }

      return "left";
    }

    constexpr ds::Option<PaneDirection> sideOf(std::string_view name) noexcept {
      for (const auto direction : {PaneDirection::left, PaneDirection::right, PaneDirection::up, PaneDirection::down}) {
        if (sideName(direction) == name) {
          return direction;
        }
      }

      return ds::none;
    }

    // Text a client lists as it is: UTF-8 without a control character.
    bool displayable(std::string_view text) noexcept {
      constexpr unsigned char first_printable = 0x20;
      constexpr unsigned char delete_character = 0x7f;

      return inspectUtf8(text) == Utf8Validation::valid && std::ranges::none_of(text, [](char character) {
        const auto byte = static_cast<unsigned char>(character);

        return byte < first_printable || byte == delete_character;
      });
    }

    // A color as Neovim writes one: `#rrggbb`.
    struct HexColor {
      static constexpr std::size_t size = 7;

      explicit constexpr HexColor(std::span<const Byte> rgb) noexcept {
        constexpr std::string_view digits = "0123456789abcdef";
        constexpr unsigned nibble = 4;
        constexpr unsigned low = 0xf;

        text.atMut(0) = '#';
        for (std::size_t index = 0; index < 3; ++index) {
          const unsigned channel = rgb[index];

          text.atMut(1 + (index * 2)) = digits[channel >> nibble];
          text.atMut(2 + (index * 2)) = digits[channel & low];
        }
      }

      [[nodiscard]] constexpr std::string_view view() const noexcept {
        return std::string_view{text.view()};
      }

      ds::Array<char, size> text{};
    };

    // The start of `text` that fits `limit` bytes.
    constexpr std::string_view clipped(std::string_view text, std::size_t limit) {
      return text.substr(0, std::min(text.size(), limit));
    }

    constexpr std::string_view buttonName(NvimMouseButton button) noexcept {
      switch (button) {
      case NvimMouseButton::left:
        return "left";
      case NvimMouseButton::right:
        return "right";
      case NvimMouseButton::middle:
        return "middle";
      case NvimMouseButton::wheel:
        return "wheel";
      case NvimMouseButton::move:
        return "move";
      }

      return "left";
    }

    constexpr std::string_view actionName(NvimMouseAction action) noexcept {
      switch (action) {
      case NvimMouseAction::press:
        return "press";
      case NvimMouseAction::drag:
        return "drag";
      case NvimMouseAction::release:
        return "release";
      case NvimMouseAction::up:
        return "up";
      case NvimMouseAction::down:
        return "down";
      case NvimMouseAction::left:
        return "left";
      case NvimMouseAction::right:
        return "right";
      }

      return "press";
    }

    // The `{major, minor, ...}` of a version as one number; none for a map that is not one.
    ds::Option<std::uint64_t> versionOf(msgpack::Reader& reader) noexcept {
      std::uint32_t fields = 0;
      std::uint64_t major = 0;
      std::uint64_t minor = 0;

      if (!reader.map(fields)) {
        return ds::none;
      }

      for (std::uint32_t field = 0; field < fields; ++field) {
        const auto name = reader.string();
        const auto value = reader.value();

        if (!name || !value || value->kind == msgpack::Kind::array || value->kind == msgpack::Kind::map) {
          return ds::none;
        }

        if (*name == "major") {
          major = value->bits;
        } else if (*name == "minor") {
          minor = value->bits;
        }
      }

      return (major * version_major_weight) + minor;
    }

    // The version in what nvim_get_api_info describes, a map of which it is one value.
    ds::Option<std::uint64_t> describedVersion(msgpack::Reader& reader) noexcept {
      std::uint32_t pairs = 0;

      if (!reader.map(pairs)) {
        return ds::none;
      }

      for (std::uint32_t pair = 0; pair < pairs; ++pair) {
        const auto key = reader.string();
        if (!key) {
          return ds::none;
        }

        if (*key == "version") {
          return versionOf(reader);
        }

        if (!reader.skip()) {
          return ds::none;
        }
      }

      return ds::none;
    }

  }

  NvimBufferList::NvimBufferList(ConcurrentMemory& memory)
      : text(memory),
        names(memory) {}

  NvimWritten::NvimWritten(ConcurrentMemory& memory)
      : text(memory),
        paths(memory) {}

  NvimPromptRequest::NvimPromptRequest(ConcurrentMemory& memory)
      : title(memory),
        initial(memory),
        origin(memory),
        text(memory),
        choices(memory) {}

  NvimEditor::NvimEditor(ConcurrentMemory& memory, NvimSize size, NvimSurfaces surfaces)
      : memory_(memory),
        inbox_(memory),
        screen_(memory),
        output_(memory, output_limit),
        size_(size),
        surfaces_(surfaces),
        prompt_(memory),
        agents_(memory),
        clipboard_(memory),
        link_(memory),
        explored_(memory),
        reviews_(memory),
        review_ends_(memory),
        typed_(memory, input_limit),
        buffers_(memory),
        written_(memory),
        will_moves_(memory) {
    request(output_, {.id = identify_request_, .method = "nvim_get_api_info"}, [](msgpack::Writer&) {});
  }

  bool NvimEditor::fail(tbc::val_static<std::string_view> reason) noexcept {
    state_ = NvimState::failed;
    failure_ = reason;
    return false;
  }

  bool NvimEditor::receive(std::span<const std::uint8_t> bytes) {
    if (state_ == NvimState::failed) {
      return false;
    }

    const bool whole = inbox_.feed(bytes, [&](std::span<const std::uint8_t> message) {
      return handle(message);
    });
    if (!whole && state_ != NvimState::failed) {
      return fail("Neovim wrote bytes that are not its protocol");
    }

    if (screen_.takeClusterOverflow()) {
      command("redraw!");
    }

    return whole;
  }

  bool NvimEditor::handle(std::span<const std::uint8_t> message) {
    constexpr std::uint32_t notification_items = 3;
    constexpr std::uint32_t call_items = 4;
    msgpack::Reader reader{message};
    std::uint32_t items = 0;
    std::uint64_t type = 0;

    if (!reader.array(items) || !reader.unsignedInteger(type)) {
      return fail("Neovim wrote a message that is not a call");
    }

    if (type == static_cast<std::uint64_t>(NvimMessageType::notification) && items == notification_items) {
      return notified(reader, message);
    }

    if (type == static_cast<std::uint64_t>(NvimMessageType::response) && items == call_items) {
      return answered(reader, message);
    }

    if (type == static_cast<std::uint64_t>(NvimMessageType::request) && items == call_items) {
      std::uint64_t id = 0;

      if (!reader.unsignedInteger(id)) {
        return fail("Neovim wrote a request without an id");
      }

      // Anything running in Neovim can call the runtime: a request it does not offer is refused.
      refuse(id);
      return true;
    }

    return fail("Neovim wrote a message of no known type");
  }

  bool NvimEditor::notified(msgpack::Reader& reader, std::span<const std::uint8_t> message) {
    const auto method = reader.string();
    if (!method) {
      return fail("Neovim wrote a notification without a name");
    }

    if (*method == "telar_prompt") {
      return prompted(message.subspan(reader.offset()));
    }

    if (*method != "redraw") {
      told(*method, message.subspan(reader.offset()));
      return true;
    }

    const auto outcome = applyRedraw(screen_, message.subspan(reader.offset()), memory_);
    if (!outcome.accepted) {
      return fail("Neovim wrote a redraw the runtime refuses");
    }

    pulse_.flushed = pulse_.flushed || outcome.flushes != 0;
    pulse_.bell = pulse_.bell || outcome.bell;
    if (outcome.flushes != 0) {
      frameFloats();
      drew();
    }

    return true;
  }

  // Anything in Neovim can send these, so what does not read as what it names is passed over,
  // and what does is cut to what a client is sent.
  void NvimEditor::told(std::string_view method, std::span<const std::uint8_t> parameters) {
    msgpack::Reader reader{parameters};

    if (method == "telar_clipboard") {
      copied(reader);
    } else if (method == "telar_clipboard_read") {
      pulse_.clipboard_read = true;
    } else if (method == "telar_open") {
      opened(reader);
    } else if (method == "telar_directory") {
      moved(reader);
    } else if (method == "telar_float") {
      framed(reader);
    } else if (method == "telar_tabs") {
      changed(reader, false);
    } else if (method == "telar_buffer_marks") {
      changed(reader, true);
    } else if (method == "telar_files") {
      filed(reader);
    } else if (method == "telar_explore") {
      explore(reader);
    } else if (method == "telar_written") {
      wrote(reader);
    } else if (method == "telar_review") {
      reviewed(reader);
    } else if (method == "telar_slot") {
      slotted(reader);
    } else if (method == "telar_status") {
      placedStatus(reader);
    } else if (method == "telar_cmdline") {
      colored(reader);
    } else if (method == "telar_buffers") {
      listed(reader);
    } else if (method == "telar_navigate") {
      if (const auto side = reader.tuple(1) ? reader.string() : ds::none) {
        pulse_.navigated = sideOf(*side);
      }
    } else if (method == "telar_pick") {
      picked(reader);
    }
  }

  // `[source]`: the picker a key of the editor asked for.
  void NvimEditor::picked(msgpack::Reader& reader) {
    const auto source = reader.tuple(1) ? reader.string() : ds::none;

    if (source && *source == "files") {
      pulse_.pick = NvimPickSource::files;
    } else if (source && *source == "grep") {
      pulse_.pick = NvimPickSource::text;
    } else if (source && *source == "buffers") {
      pulse_.pick = NvimPickSource::buffers;
    } else if (source && *source == "messages") {
      pulse_.pick = NvimPickSource::messages;
    }
  }

  // `[text]`: what was yanked to a clipboard register.
  void NvimEditor::copied(msgpack::Reader& reader) {
    const auto text = reader.tuple(1) ? reader.string() : ds::none;
    if (!text || text->size() > max_nvim_paste_bytes) {
      return;
    }

    clipboard_.assign(*text);
    pulse_.copied = true;
  }

  // `[uri]`: a link of the web or of mail to open where the person is.
  void NvimEditor::opened(msgpack::Reader& reader) {
    const auto uri = reader.tuple(1) ? reader.string() : ds::none;
    const bool known = uri && (uri->starts_with("https://") || uri->starts_with("http://") || uri->starts_with("mailto:"));

    if (!known || uri->size() > max_nvim_path_bytes || !std::exchange(asked_, false)) {
      return;
    }

    link_.assign(*uri);
    pulse_.opened = true;
  }

  // `[path]`: the directory of the current window.
  void NvimEditor::moved(msgpack::Reader& reader) {
    const auto path = reader.tuple(1) ? reader.string() : ds::none;
    if (!path || !path->starts_with('/') || *path == screen_.directory()) {
      return;
    }

    const bool settled = screen_.settled();

    screen_.directory(*path);
    publish(settled);
  }

  // `[row]`: the row of the default grid the status line of the whole editor is drawn on; -1
  // while there is none.
  void NvimEditor::placedStatus(msgpack::Reader& reader) {
    std::int64_t row = -1;

    if (!reader.tuple(1) || !reader.integer(row) || row < -1 || std::cmp_greater_equal(row, size_.rows)) {
      return;
    }

    const auto current = screen_.statusLine();
    if (row < 0 ? !current : current && std::cmp_equal(*current, row)) {
      return;
    }

    const bool settled = screen_.settled();

    screen_.statusLine(row < 0 ? ds::Option<std::uint16_t>{} : ds::Option<std::uint16_t>{static_cast<std::uint16_t>(row)});
    publish(settled);
  }

  // `[[handle, modified, diagnostics]...]`: what is marked on each tab page that has something,
  // or on each listed buffer.
  void NvimEditor::changed(msgpack::Reader& reader, bool buffers) {
    constexpr std::uint32_t fields = 3;
    ds::Array<NvimTabs::Mark, max_nvim_tabs> marks{};
    std::uint32_t count = 0;

    if (!reader.tuple(1) || !reader.array(count) || count > max_nvim_tabs) {
      return;
    }

    for (std::uint32_t index = 0; index < count; ++index) {
      auto& mark = marks.atMut(index);
      std::uint64_t diagnostics = 0;

      if (!reader.tuple(fields) || !reader.unsignedInteger(mark.handle) || !reader.boolean(mark.modified) || !reader.unsignedInteger(diagnostics)) {
        return;
      }

      mark.diagnostics = static_cast<std::uint16_t>(std::min<std::uint64_t>(diagnostics, std::numeric_limits<std::uint16_t>::max()));
    }

    const bool settled = screen_.settled();

    if (screen_.markTabs(marks.view().first(count), buffers)) {
      publish(settled);
    }
  }

  // `[[path, modified]...]`: the files the listed buffers show.
  void NvimEditor::filed(msgpack::Reader& reader) {
    ds::Array<NvimOpenFile, max_nvim_open_files> files{};
    std::uint32_t count = 0;
    std::size_t kept = 0;

    if (!reader.tuple(1) || !reader.array(count) || count > max_nvim_open_files) {
      return;
    }

    for (std::uint32_t index = 0; index < count; ++index) {
      if (!reader.tuple(3)) {
        return;
      }

      const auto path = reader.string();
      bool modified = false;
      bool current = false;

      if (!path || !reader.boolean(modified) || !reader.boolean(current)) {
        return;
      }

      // Only what can be a file of this machine and a client can show: an absolute path.
      if (path->starts_with('/') && path->size() <= max_nvim_path_bytes && displayable(*path)) {
        files.atMut(kept++) = {.path = *path, .modified = modified, .current = current};
      }
    }

    const bool settled = screen_.settled();

    if (screen_.showFiles(files.view().first(kept))) {
      pulse_.files = true;
      publish(settled);
    }
  }

  // `[text, [[bytes, rgb or -1, attributes]...], completion type]`: the configuration's colors
  // for a text of the command line, and what it completes.
  void NvimEditor::colored(msgpack::Reader& reader) {
    constexpr std::uint32_t fields = 3;
    constexpr std::int64_t largest_color = 0xFF'FFFF;
    constexpr std::uint64_t bold = 1;
    constexpr std::uint64_t italic = 2;
    constexpr std::size_t completion_bytes = 64;
    ds::Array<NvimColoredRun, max_nvim_text_runs> runs{};
    std::uint32_t count = 0;

    const auto text = reader.tuple(fields) ? reader.string() : ds::none;
    if (!text || text->size() > max_nvim_line_bytes || !reader.array(count) || count > max_nvim_text_runs) {
      return;
    }

    for (std::uint32_t index = 0; index < count; ++index) {
      std::uint64_t bytes = 0;
      std::int64_t color = -1;
      std::uint64_t attributes = 0;

      if (!reader.tuple(fields) || !reader.unsignedInteger(bytes) || !reader.integer(color) || !reader.unsignedInteger(attributes) || bytes > text->size() || color < -1 || color > largest_color) {
        return;
      }

      auto& run = runs.atMut(index);

      run.bytes = static_cast<std::uint32_t>(bytes);
      run.highlight.foreground = color < 0 ? NvimHighlight::unset : static_cast<std::uint32_t>(color);
      run.highlight.attributes = static_cast<std::uint16_t>(((attributes & bold) != 0 ? NvimHighlight::bold : 0U) | ((attributes & italic) != 0 ? NvimHighlight::italic : 0U));
    }

    const auto completes = reader.string();
    if (!completes || completes->size() > completion_bytes) {
      return;
    }

    const bool settled = screen_.settled();

    if (screen_.colorCommandLine(*text, runs.view().first(count), *completes)) {
      publish(settled);
    }
  }

  // `[path]`: the file to show in the explorer, or nothing for the editor's directory.
  void NvimEditor::explore(msgpack::Reader& reader) {
    const auto path = reader.tuple(1) ? reader.string() : ds::none;
    if (!path || path->size() > max_nvim_path_bytes || !displayable(*path)) {
      return;
    }

    explored_.assign(path->starts_with('/') ? *path : std::string_view{});
    pulse_.explore = true;
  }

  // `[paths]`: the files the editor wrote, kept until the runtime takes them. No path says it
  // wrote more than Neovim's side tells, as do more than a message holds.
  void NvimEditor::wrote(msgpack::Reader& reader) {
    std::uint32_t count = 0;

    if (!reader.tuple(1) || !reader.array(count)) {
      return;
    }

    written_.everything = written_.everything || count == 0 || count > max_nvim_open_files;
    for (std::uint32_t index = 0; index < count && !written_.everything; ++index) {
      const auto path = reader.string();
      if (!path) {
        return;
      }

      // Only what can be a file of this machine and a client can show: an absolute path.
      if (!path->starts_with('/') || path->size() > max_nvim_path_bytes || !displayable(*path)) {
        continue;
      }

      if (written_.paths.size() == max_nvim_open_files || written_.text.size() + path->size() > NvimWritten::maximum_bytes) {
        written_.everything = true;
        break;
      }

      written_.paths.push({.offset = static_cast<std::uint32_t>(written_.text.size()), .size = static_cast<std::uint32_t>(path->size())});
      written_.text.extend(std::span<const char>{*path});
    }

    if (written_.everything) {
      written_.text.clear();
      written_.paths.clear();
    }

    pulse_.written = written_.everything || !written_.paths.empty();
  }

  // `[name, rows]`: the review module keeps `rows` rows for the slot its group `name` marks.
  void NvimEditor::slotted(msgpack::Reader& reader) {
    const auto name = reader.tuple(2) ? reader.string() : ds::none;
    std::uint64_t rows = 0;

    if (name && reader.unsignedInteger(rows) && rows <= std::numeric_limits<std::uint16_t>::max()) {
      screen_.slotRows(*name, static_cast<std::uint16_t>(rows));
    }
  }

  // `[json]`: what the review module asks the runtime. Kept as it came, to the review's worker,
  // which reads it: here only its size and count are bounded.
  void NvimEditor::reviewed(msgpack::Reader& reader) {
    constexpr std::size_t most_bytes = std::size_t{64} * 1024;
    constexpr std::size_t most_waiting = 32;
    const auto json = reader.tuple(1) ? reader.string() : ds::none;

    if (!json || json->empty() || json->size() > most_bytes || review_ends_.size() >= most_waiting) {
      return;
    }

    reviews_.extend(std::span<const char>{*json});
    review_ends_.push(static_cast<std::uint32_t>(reviews_.size()));
    pulse_.review = true;
  }

  void NvimEditor::framed(msgpack::Reader& reader) {
    constexpr std::uint32_t fields = 4;
    std::uint64_t window = 0;
    std::uint64_t sides = 0;

    if (!reader.tuple(fields) || !reader.unsignedInteger(window) || !reader.unsignedInteger(sides) || sides > max_nvim_border) {
      return;
    }

    const auto title = reader.string();
    const auto footer = reader.string();
    if (!title || !footer) {
      return;
    }

    const bool settled = screen_.settled();

    if (screen_.decorate(window, {.border = static_cast<std::uint8_t>(sides), .title = clipped(*title, max_nvim_label_bytes), .footer = clipped(*footer, max_nvim_label_bytes)})) {
      publish(settled);
    }
  }

  // `[token, [name...]]`: the listed buffers.
  void NvimEditor::listed(msgpack::Reader& reader) {
    std::uint64_t token = 0;
    std::uint32_t count = 0;

    // A list asked before the last one is not what anyone waits for: it would take its place.
    if (!reader.tuple(2) || !reader.unsignedInteger(token) || token != buffers_asked_ || !reader.array(count)) {
      return;
    }

    buffers_.token = token;
    buffers_.text.clear();
    buffers_.names.clear();
    for (std::uint32_t index = 0; index < count; ++index) {
      const auto name = reader.string();
      if (!name) {
        break;
      }

      if (buffers_.names.size() < max_nvim_choices && !name->empty() && name->size() <= TextMatch::maximum_path_bytes && displayable(*name)) {
        buffers_.names.push({.offset = static_cast<std::uint32_t>(buffers_.text.size()), .size = static_cast<std::uint32_t>(name->size())});
        buffers_.text.extend(std::span<const char>{*name});
      }
    }

    pulse_.listed = true;
  }

  void NvimEditor::publish(bool was_settled) noexcept {
    if (was_settled) {
      screen_.flush();
      pulse_.flushed = true;
    }
  }

  void NvimEditor::frameFloats() {
    constexpr std::string_view script = "__telar_float(...)";
    constexpr std::size_t room = 64;

    for (auto window = screen_.nextUnframed(); window != 0; window = screen_.nextUnframed()) {
      request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room}, [&](msgpack::Writer& writer) {
        writer.string(script);
        writer.array(1);
        writer.unsignedInteger(window);
      });
    }
  }

  bool NvimEditor::answered(msgpack::Reader& reader, std::span<const std::uint8_t> message) {
    std::uint64_t id = 0;

    if (!reader.unsignedInteger(id)) {
      return fail("Neovim wrote a response without an id");
    }

    const auto error = reader.value();
    if (!error) {
      return fail("Neovim wrote a response without a result");
    }

    if (id == input_request_ && id != 0) {
      took(error->kind != msgpack::Kind::nil, reader);
      return true;
    }

    if (id == click_request_ && id != 0) {
      click_request_ = 0;
      return true;
    }

    // A move it was told of, answered whether its language servers had anything to say or not.
    if (std::ranges::contains(will_moves_.view(), id)) {
      will_moves_.retain([id](std::uint64_t asked) {
        return asked != id;
      });

      ++pulse_.heard;
      return true;
    }

    // Without telar's side of the conversation the editor would attach half taught.
    if (id == bootstrap_request_ && error->kind != msgpack::Kind::nil) {
      return fail("Neovim could not run what the runtime teaches it");
    }

    if (id != identify_request_ || state_ != NvimState::identifying) {
      return true;
    }

    if (error->kind != msgpack::Kind::nil) {
      return fail("Neovim refused to describe its API");
    }

    return identified(message.subspan(reader.offset()));
  }

  // What vim.ui asks: `[id, kind, title, initial, [choice...]]`. Anything in Neovim can send
  // one, so what does not read as a prompt is passed over, and what does is cut to what a
  // client is sent.
  bool NvimEditor::prompted(std::span<const std::uint8_t> parameters) {
    // The id, the kind, the title, the initial text, the choices and, after them, who asks.
    constexpr std::uint32_t fields = 5;
    constexpr std::uint32_t fields_with_origin = 6;
    msgpack::Reader reader{parameters};
    std::uint64_t id = 0;
    std::uint32_t count = 0;
    std::uint32_t given = 0;

    if (!reader.array(given) || (given != fields && given != fields_with_origin) || !reader.unsignedInteger(id) || id == 0) {
      return true;
    }

    const auto kind = reader.string();
    const auto title = reader.string();
    const auto initial = reader.string();
    if (!kind || !title || !initial || !reader.array(count) || (*kind != "select" && *kind != "input")) {
      return true;
    }

    // One prompt is open at a time: whatever asked before is told nothing was chosen.
    dismissPrompt();
    prompt_.id = id;
    prompt_.kind = *kind == "select" ? NvimPromptKind::select : NvimPromptKind::input;
    prompt_.title.assign(clipped(*title, max_nvim_label_bytes));
    prompt_.initial.assign(clipped(*initial, max_nvim_line_bytes));

    for (std::uint32_t index = 0; index < count; ++index) {
      const auto choice = reader.string();
      if (!choice) {
        break;
      }

      if (prompt_.choices.size() < max_nvim_choices) {
        const auto kept = clipped(*choice, max_nvim_label_bytes);

        prompt_.choices.push({.offset = static_cast<std::uint32_t>(prompt_.text.size()), .size = static_cast<std::uint32_t>(kept.size())});
        prompt_.text.extend(std::span<const char>{kept});
      }
    }

    prompt_.origin.clear();
    if (given == fields_with_origin) {
      if (const auto who = reader.string()) {
        prompt_.origin.assign(clipped(*who, max_nvim_label_bytes));
      }
    }

    ++prompt_serial_;
    return true;
  }

  void NvimEditor::dismissPrompt() {
    if (prompt_.id != 0) {
      static_cast<void>(answer({.id = prompt_.id}));
    }
  }

  bool NvimEditor::answer(const NvimAnswer& answer) {
    constexpr std::uint32_t parameter_count = 2;
    constexpr std::uint32_t argument_count = 4;
    constexpr std::size_t room = 64;

    if (answer.id == 0 || answer.id != prompt_.id || answer.text.size() > max_nvim_line_bytes) {
      return false;
    }

    prompt_.id = 0;
    prompt_.kind = NvimPromptKind::none;
    prompt_.title.clear();
    prompt_.initial.clear();
    prompt_.origin.clear();
    prompt_.text.clear();
    prompt_.choices.clear();
    ++prompt_serial_;
    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = parameter_count, .room = room + answer_script.size() + answer.text.size()}, [&](msgpack::Writer& writer) {
      writer.string(answer_script);
      writer.array(argument_count);
      writer.unsignedInteger(answer.id);
      writer.boolean(answer.accepted);
      // Lua counts from one.
      writer.unsignedInteger(std::uint64_t{answer.index} + 1);
      writer.string(answer.text);
    });
  }

  bool NvimEditor::open(const NvimPlace& place) {
    constexpr std::uint32_t parameter_count = 2;
    constexpr std::uint32_t argument_count = 4;
    constexpr std::size_t room = 64;

    if (state_ == NvimState::failed || place.path.empty() || place.path.size() > max_nvim_path_bytes) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = parameter_count, .room = room + open_script.size() + place.path.size()}, [&](msgpack::Writer& writer) {
      writer.string(open_script);
      writer.array(argument_count);
      writer.string(place.path);
      writer.unsignedInteger(place.line);
      writer.unsignedInteger(place.column);
      writer.unsignedInteger(std::to_underlying(place.in));
    });
  }

  bool NvimEditor::theme(const TerminalTheme& colors) {
    if (state_ == NvimState::failed || !colors.foreground || !colors.background || !colors.palette || !colors.syntax || !colors.chrome || (theme_ && *theme_ == colors)) {
      return false;
    }

    theme_ = colors;
    // A Neovim that has not attached yet is told as it does.
    return state_ == NvimState::attached && sendTheme();
  }

  bool NvimEditor::sendTheme() {
    constexpr std::string_view script = "__telar_theme(...)";
    constexpr std::size_t room = 4096;
    constexpr std::uint32_t ansi_colors = 16;
    constexpr std::uint32_t style_fields = 3;
    const auto& colors = *theme_;

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room}, [&](msgpack::Writer& writer) {
      const auto hex = [](msgpack::Writer& out, std::span<const Byte> bytes, std::size_t index) {
        out.string(HexColor{bytes.subspan(index * 3, 3)}.view());
      };

      writer.string(script);
      writer.array(1);
      // The foreground, the background, the selection's two and the palette; the cursor's when
      // the theme names one.
      constexpr std::size_t always = 5;

      writer.map(always + (colors.cursor ? 1 : 0));
      writer.string("foreground");
      hex(writer, colors.foreground->view(), 0);
      writer.string("background");
      hex(writer, colors.background->view(), 0);
      if (colors.cursor) {
        writer.string("cursor");
        hex(writer, colors.cursor->view(), 0);
      }

      writer.string("ansi");
      writer.array(ansi_colors);
      for (std::uint32_t index = 0; index < ansi_colors; ++index) {
        hex(writer, colors.palette->view(), index);
      }

      writer.string("syntax");
      writer.map(TerminalTheme::syntax_roles);
      for (std::size_t role = 0; role < TerminalTheme::syntax_roles; ++role) {
        writer.string(TerminalTheme::syntax_names[role]);
        writer.map(style_fields);
        writer.string("color");
        hex(writer, colors.syntax->view(), role);
        writer.string("italic");
        writer.boolean((colors.syntax_italic & (1U << role)) != 0);
        writer.string("bold");
        writer.boolean((colors.syntax_bold & (1U << role)) != 0);
      }

      writer.string("chrome");
      writer.map(TerminalTheme::chrome_roles);
      for (std::size_t role = 0; role < TerminalTheme::chrome_roles; ++role) {
        writer.string(TerminalTheme::chrome_names[role]);
        hex(writer, colors.chrome->view(), role);
      }
    });
  }

  bool NvimEditor::navigate(PaneDirection direction) {
    constexpr std::string_view script = "__telar_navigate(...)";
    constexpr std::size_t room = 64;

    if (state_ != NvimState::attached) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.string(sideName(direction));
    });
  }

  bool NvimEditor::answerClipboard(std::span<const std::uint8_t> reply) {
    constexpr std::string_view script = "__telar_clipboard(...)";
    constexpr std::size_t room = 64;

    if (state_ != NvimState::attached) {
      return true;
    }

    const auto text = textView(reply);

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room + text.size()}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.string(text);
    });
  }

  bool NvimEditor::review(std::string_view json) {
    constexpr std::string_view script = "return __telar_review(...)";
    constexpr std::size_t room = 64;

    if (state_ != NvimState::attached) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room + json.size()}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.string(json);
    });
  }

  bool NvimEditor::agents(std::string_view json) {
    if (state_ == NvimState::failed || agents_.view() == json) {
      return false;
    }

    agents_.assign(json);
    return state_ == NvimState::attached && sendAgents();
  }

  bool NvimEditor::sendAgents() {
    constexpr std::string_view script = "__telar_agents(...)";
    constexpr std::size_t room = 64;

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room + agents_.size()}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.string(agents_.view());
    });
  }

  bool NvimEditor::follow(std::string_view from, std::string_view target) {
    constexpr std::string_view script = "__telar_moved(...)";
    constexpr std::size_t room = 64;

    if (state_ != NvimState::attached || from.size() > max_nvim_path_bytes || target.size() > max_nvim_path_bytes) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room + from.size() + target.size()}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(2);
      writer.string(from);
      writer.string(target);
    });
  }

  bool NvimEditor::willMove(std::span<const FileOperation> operations) {
    constexpr std::string_view script = "return __telar_will_move(...)";
    constexpr std::size_t room = 64;
    std::uint32_t count = 0;
    std::size_t bytes = 0;

    for (const auto& operation : operations) {
      if (operation.kind == FileOperationKind::move && !operation.source.empty()) {
        ++count;
        bytes += operation.source.size() + operation.target.size() + room;
      }
    }

    if (state_ != NvimState::attached || count == 0) {
      return false;
    }

    const auto id = next_request_++;
    const bool asked = request(output_, {.id = id, .method = "nvim_exec_lua", .parameters = 2, .room = room + bytes}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.array(count);
      for (const auto& operation : operations) {
        if (operation.kind == FileOperationKind::move && !operation.source.empty()) {
          writer.array(2);
          writer.string(operation.source);
          writer.string(operation.target);
        }
      }
    });

    if (asked) {
      will_moves_.push(id);
    }

    return asked;
  }

  bool NvimEditor::selectMenu(std::uint32_t item, bool accept) {
    constexpr std::uint32_t parameter_count = 4;
    constexpr std::size_t room = 32;

    if (state_ != NvimState::attached) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_select_popupmenu_item", .parameters = parameter_count, .room = room}, [&](msgpack::Writer& writer) {
      writer.unsignedInteger(item);
      // The item's text goes in the buffer, as a key that selects it would put it.
      writer.boolean(true);
      writer.boolean(accept);
      writer.map(0);
    });
  }

  bool NvimEditor::listBuffers(std::uint64_t token) {
    constexpr std::string_view script = "__telar_buffers(...)";
    constexpr std::size_t room = 64;

    if (state_ != NvimState::attached) {
      return false;
    }

    const bool queued = request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.unsignedInteger(token);
    });

    if (queued) {
      buffers_asked_ = token;
    }

    return queued;
  }

  bool NvimEditor::preview(const NvimPlace& place, NvimArea area, std::uint16_t marked) {
    constexpr std::string_view script = "__telar_preview(...)";
    constexpr std::uint32_t argument_count = 8;
    constexpr std::size_t room = 112;

    if (state_ != NvimState::attached || place.path.size() > max_nvim_path_bytes) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room + place.path.size()}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(argument_count);
      writer.string(place.path);
      writer.unsignedInteger(place.line);
      writer.unsignedInteger(area.row);
      writer.unsignedInteger(area.column);
      writer.unsignedInteger(area.columns);
      writer.unsignedInteger(area.rows);
      writer.unsignedInteger(place.column);
      writer.unsignedInteger(marked);
    });
  }

  bool NvimEditor::list(std::span<const TextMatch> places) {
    constexpr std::string_view script = "__telar_list(...)";
    constexpr std::uint32_t place_fields = 4;
    constexpr std::size_t place_room = 32;
    std::size_t room = place_room;

    if (state_ != NvimState::attached || places.empty()) {
      return false;
    }

    for (const auto& place : places) {
      room += place_room + place.path.size() + place.text.size();
    }

    return request(output_, {.id = next_request_++, .method = "nvim_exec_lua", .parameters = 2, .room = room}, [&](msgpack::Writer& writer) {
      writer.string(script);
      writer.array(1);
      writer.array(static_cast<std::uint32_t>(places.size()));
      for (const auto& place : places) {
        writer.array(place_fields);
        writer.string(place.path);
        writer.unsignedInteger(place.line);
        writer.unsignedInteger(place.column);
        writer.string(place.text);
      }
    });
  }

  std::string_view NvimEditor::clipboard() const noexcept {
    return clipboard_.view();
  }

  std::string_view NvimEditor::link() const noexcept {
    return link_.view();
  }

  std::string_view NvimEditor::explored() const noexcept {
    return explored_.view();
  }

  const NvimBufferList& NvimEditor::buffers() const noexcept {
    return buffers_;
  }

  const NvimWritten& NvimEditor::written() const noexcept {
    return written_;
  }

  void NvimEditor::forgetWritten() noexcept {
    written_.text.clear();
    written_.paths.clear();
    written_.everything = false;
  }

  const NvimPromptRequest& NvimEditor::prompt() const noexcept {
    return prompt_;
  }

  std::uint64_t NvimEditor::promptSerial() const noexcept {
    return prompt_serial_;
  }

  // The result of nvim_get_api_info: `[channel, {version: {major, minor, ...}, ...}]`.
  bool NvimEditor::identified(std::span<const std::uint8_t> result) {
    msgpack::Reader reader{result};

    if (!reader.tuple(2) || !reader.unsignedInteger(channel_)) {
      return fail(unreadable_api);
    }

    const auto version = describedVersion(reader);
    if (!version) {
      return fail(unreadable_api);
    }

    if (*version < minimum_version) {
      return fail("This Neovim is older than the runtime's editor needs");
    }

    attach();
    return true;
  }

  void NvimEditor::attach() {
    constexpr std::uint32_t option_count = 9;
    constexpr std::size_t variable_room = 32;

    // Before the user's configuration loads, it learns the channel to call the runtime on.
    request(output_, {.id = next_request_++, .method = "nvim_set_var", .parameters = 2, .room = variable_room}, [&](msgpack::Writer& writer) {
      writer.string("telar_channel");
      writer.unsignedInteger(channel_);
    });

    std::size_t scripts = bootstrap.size();

    for (const auto& [name, source] : modules) {
      scripts += name.size() + source.size() + variable_room;
    }

    bootstrap_request_ = next_request_++;
    request(output_, {.id = bootstrap_request_, .method = "nvim_exec_lua", .parameters = 2, .room = variable_room + scripts}, [&](msgpack::Writer& writer) {
      writer.string(bootstrap);
      writer.array(2);
      writer.unsignedInteger(channel_);
      writer.map(static_cast<std::uint32_t>(modules.size()));
      for (const auto& [name, source] : modules) {
        writer.string(name);
        writer.string(source);
      }
    });

    // The colorscheme is the window's before the configuration loads, and after whatever it sets.
    if (theme_) {
      sendTheme();
    }

    if (!agents_.empty()) {
      sendAgents();
    }

    request(output_, {.id = next_request_++, .method = "nvim_ui_attach", .parameters = 3, .room = attach_room}, [&](msgpack::Writer& writer) {
      writer.unsignedInteger(size_.columns);
      writer.unsignedInteger(size_.rows);
      writer.map(option_count);
      writer.string("rgb");
      writer.boolean(true);
      writer.string("ext_linegrid");
      writer.boolean(true);
      writer.string("ext_multigrid");
      writer.boolean(true);
      // An unset default color arrives as unset, and is drawn with the pane's theme.
      writer.string("ext_termcolors");
      writer.boolean(true);
      writer.string("ext_cmdline");
      writer.boolean(surfaces_.command_line);
      writer.string("ext_popupmenu");
      writer.boolean(surfaces_.completion);
      writer.string("ext_messages");
      writer.boolean(surfaces_.messages);
      writer.string("ext_tabline");
      writer.boolean(surfaces_.tabs);
      // Each highlight says the groups it is made of: the review's slots are known by name.
      writer.string("ext_hlstate");
      writer.boolean(true);
    });

    state_ = NvimState::attached;
    if (!focused_) {
      focus(false);
    }
  }

  void NvimEditor::refuse(std::uint64_t id) {
    enqueue(output_, call_overhead, [&](msgpack::Writer& writer) {
      constexpr std::uint32_t response_items = 4;

      writer.array(response_items);
      writer.unsignedInteger(static_cast<std::uint64_t>(NvimMessageType::response));
      writer.unsignedInteger(id);
      writer.string("telar does not offer this request");
      writer.nil();
    });
  }

  std::span<const std::uint8_t> NvimEditor::pending() const noexcept {
    return output_.readable();
  }

  void NvimEditor::written(std::size_t count) noexcept {
    output_.consume(count);
  }

  bool NvimEditor::input(std::string_view keys) {
    // Keys typed before Neovim attached wait in its input, as typeahead does.
    if (state_ == NvimState::failed || keys.empty() || typed_.size() + keys.size() > input_limit) {
      return false;
    }

    const auto before = typed_.size();

    typed_.append(byteView(keys));
    // Behind keys under way, or that wait for Neovim to read its input, these wait too.
    if (input_request_ != 0 || input_stalled_ || sendTyped()) {
      asked_ = true;
      return true;
    }

    typed_.truncate(before);
    return false;
  }

  bool NvimEditor::sendTyped() {
    const auto keys = textView(typed_.readable());
    const auto id = next_request_++;
    const bool queued = request(output_, {.id = id, .method = "nvim_input", .parameters = 1, .room = keys.size()}, [&](msgpack::Writer& writer) {
      writer.string(keys);
    });

    if (queued) {
      input_request_ = id;
      input_sent_ = keys.size();
      input_stalled_ = false;
    }

    return queued;
  }

  void NvimEditor::took(bool refused, msgpack::Reader& reader) {
    std::uint64_t taken = 0;

    // What Neovim refused would be refused again: it is dropped, as an answer that does not say
    // how much it took.
    if (refused || !reader.unsignedInteger(taken) || taken > input_sent_) {
      taken = input_sent_;
    }

    typed_.consume(static_cast<std::size_t>(taken));
    input_request_ = 0;
    input_sent_ = 0;
    if (!typed_.empty()) {
      // Room for some is room for more: the rest goes at once. Room for none waits for a flush.
      input_stalled_ = taken == 0 || !sendTyped();
    }
  }

  void NvimEditor::drew() {
    if (input_stalled_) {
      static_cast<void>(sendTyped());
    }

    // Neovim answered the keys or the click and drew what they did: a link it opens from now on
    // is not the person's.
    if (input_request_ == 0 && click_request_ == 0 && typed_.empty()) {
      asked_ = false;
    }
  }

  bool NvimEditor::paste(std::string_view text) {
    // The phases of a paste Neovim joins: one call, or a first piece, more of them and the last.
    constexpr std::int64_t whole = -1;
    constexpr std::int64_t first = 1;
    constexpr std::int64_t middle = 2;
    constexpr std::int64_t last = 3;

    if (state_ != NvimState::attached || text.empty()) {
      return false;
    }

    const bool single = text.size() <= paste_piece;
    std::int64_t phase = single ? whole : first;

    while (!text.empty()) {
      const auto piece = text.substr(0, paste_piece);

      text.remove_prefix(piece.size());
      if (!single && text.empty()) {
        phase = last;
      }

      const bool queued = request(output_, {.id = next_request_++, .method = "nvim_paste", .parameters = 3, .room = piece.size()}, [&](msgpack::Writer& writer) {
        writer.string(piece);
        writer.boolean(false);
        writer.integer(phase);
      });
      if (!queued) {
        return false;
      }

      phase = middle;
    }

    return true;
  }

  bool NvimEditor::mouse(const NvimMouse& event) {
    constexpr std::uint32_t parameter_count = 6;
    constexpr std::size_t room = 64;

    if (state_ != NvimState::attached) {
      return false;
    }

    ds::Array<char, 4> modifiers{};
    std::size_t count = 0;

    for (const auto [bit, letter] : {std::pair{nvim_mouse_shift, 'S'}, std::pair{nvim_mouse_control, 'C'}, std::pair{nvim_mouse_alt, 'A'}, std::pair{nvim_mouse_command, 'D'}}) {
      if ((event.modifiers & bit) != 0) {
        modifiers.atMut(count++) = letter;
      }
    }

    const auto id = next_request_++;
    const bool queued = request(output_, {.id = id, .method = "nvim_input_mouse", .parameters = parameter_count, .room = room}, [&](msgpack::Writer& writer) {
      writer.string(buttonName(event.button));
      writer.string(actionName(event.action));
      writer.string(std::string_view{modifiers.view()}.substr(0, count));
      writer.unsignedInteger(event.grid);
      writer.unsignedInteger(event.row);
      writer.unsignedInteger(event.column);
    });

    if (queued) {
      asked_ = true;
      click_request_ = id;
    }

    return queued;
  }

  void NvimEditor::resize(NvimSize size) {
    constexpr std::size_t room = 16;

    if (size == size_ || size.columns == 0 || size.rows == 0) {
      return;
    }

    size_ = size;
    if (state_ != NvimState::attached) {
      return;
    }

    request(output_, {.id = next_request_++, .method = "nvim_ui_try_resize", .parameters = 2, .room = room}, [&](msgpack::Writer& writer) {
      writer.unsignedInteger(size.columns);
      writer.unsignedInteger(size.rows);
    });
  }

  void NvimEditor::focus(bool focused) {
    focused_ = focused;
    if (state_ != NvimState::attached) {
      return;
    }

    request(output_, {.id = next_request_++, .method = "nvim_ui_set_focus", .parameters = 1}, [&](msgpack::Writer& writer) {
      writer.boolean(focused);
    });
  }

  bool NvimEditor::command(std::string_view command) {
    if (state_ != NvimState::attached || command.size() > input_limit) {
      return false;
    }

    return request(output_, {.id = next_request_++, .method = "nvim_command", .parameters = 1, .room = command.size()}, [&](msgpack::Writer& writer) {
      writer.string(command);
    });
  }

  NvimState NvimEditor::state() const noexcept {
    return state_;
  }

  const NvimScreen& NvimEditor::screen() const noexcept {
    return screen_;
  }

  NvimSize NvimEditor::size() const noexcept {
    return size_;
  }

  std::uint64_t NvimEditor::channel() const noexcept {
    return channel_;
  }

  tbc::val_static<std::string_view> NvimEditor::failure() const noexcept {
    return failure_;
  }

  NvimPulse NvimEditor::takePulse() noexcept {
    return std::exchange(pulse_, {});
  }

}
