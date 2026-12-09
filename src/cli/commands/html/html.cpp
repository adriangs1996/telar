module telar.cli.commands.html;

import std;
import telar.tbc;
import telar.sys.posix;
import telar.base.text;
import telar.base.text.json;

import telar.cli.console.command_limit;
import telar.cli.session.control_session;
import telar.cli.console.output;
import telar.platform.paths;
import telar.platform.primitives;
import telar.wire.clients;
import telar.wire.html;
import telar.wire.vocabulary;
import telar.wire.runtime;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime::cli::html {
  namespace {

    constexpr unsigned reply_timeout_seconds = 30;
    // A window measures a page in about half a second; one that takes longer leaves the default.
    constexpr unsigned measure_timeout_seconds = 5;
    constexpr std::uint16_t default_rows = 12;
    constexpr ds::Array<std::string_view, 3> change_names{"page", "state", "removed"};
    constexpr ds::Array<std::string_view, 2> origin_names{"agent", "user"};

    template <typename Enum, std::size_t Size>
    std::string_view nameOf(Enum value, const ds::Array<std::string_view, Size>& names) noexcept {
      const auto index = static_cast<std::size_t>(value);

      return index < Size ? names[index] : names[0];
    }

    // A document's id as the tags and the commands write it, `t:` before it or not.
    std::uint64_t documentId(std::string_view word) {
      if (word.starts_with("t:")) {
        word.remove_prefix(2);
      }

      const auto id = html_tag::parseId(word);
      if (!id || *id == 0) {
        usage("InvalidDocument");
      }

      return *id;
    }

    std::string_view idText(const ds::Array<char, html_tag::id_characters>& id) noexcept {
      return {id.data(), id.size()};
    }

    // The pane the command runs in, as the window set it; 0 outside one.
    std::uint64_t callingPane() {
      return parseExact<std::uint64_t>(ProcessEnvironment{}.lookup("TELAR_PANE_ID")).valueOr(0);
    }

    // Each value `arguments` gives set, past the options, their values and the document's id.
    template <typename Consume>
    void eachValue(Arguments arguments, Consume consume) {
      Cursor cursor{arguments};
      bool past_id = false;

      while (const auto word = cursor.next()) {
        if (*word == "--socket") {
          static_cast<void>(cursor.next());
        } else if (*word != "--json" && past_id) {
          consume(*word);
        } else if (*word != "--json") {
          past_id = true;
        }
      }
    }

    // The page, from FILE or standard input, refused past the bytes a document holds.
    tbc::val_a<Text> readPage(tbc::mut_a<Memory> memory, std::string_view path) {
      constexpr std::size_t chunk = std::size_t{64} * 1024;
      const bool from_stdin = path.empty() || path == "-";
      if (from_stdin && sys::isatty(STDIN_FILENO)) {
        throw Failure{"give a FILE or pipe the page to standard input"};
      }

      const FileDescriptor opened{from_stdin ? -1 : openPath(path, combineFlags(O_RDONLY, O_CLOEXEC))};
      if (!from_stdin && !opened) {
        throw Failure{"could not open the page"};
      }

      const int descriptor = from_stdin ? STDIN_FILENO : opened.get();
      const auto limit = HtmlWireLimits::html_bytes + 1;
      Text page{memory};

      while (page.size() < limit) {
        const auto offset = page.size();

        page.resize(std::min(offset + chunk, limit));
        const auto got = sys::read(descriptor, page.viewMut().subspan(offset));
        if (got < 0) {
          page.resize(offset);
          if (sys::lastError() == EINTR) {
            continue;
          }

          throw Failure{"could not read the page"};
        }

        page.resize(offset + static_cast<std::size_t>(got));
        if (got == 0) {
          break;
        }
      }

      if (page.size() > HtmlWireLimits::html_bytes) {
        throw Failure{"the page is larger than 1 MiB"};
      }

      return page;
    }

    // A conversation with the runtime the options name.
    class Runtime {
    public:
      Runtime(Memory& memory, const Options& options)
          : memory_(memory),
            options_(options),
            paths_(memory, serverOptions(options), process_environment) {}

      // Where a session connects: each command opens its own, as the history closes a control
      // client once it answered it.
      [[nodiscard]] const char* socket() const noexcept {
        return paths_.socket.data();
      }

      // Asks the window the user last typed in, or the one --client names, to run `action` on
      // document `id` for pane `pane`: the value it answered, none when there is no window or it
      // did not.
      ds::Option<std::int64_t> askWindow(ClientAction action, std::uint64_t pane, std::uint64_t id, unsigned timeout) { // NOLINT(bugprone-easily-swappable-parameters): the pane, then the document it shows, as the request orders them
        ControlSession talk{memory_, socket()};

        talk.receiveTimeout(timeout);
        const auto clients = talk.template exchange<ClientList>(QueryClients{});
        const auto chosen = options_.client != 0 ? std::ranges::find(clients.entries, options_.client, &ClientDescriptor::id) : std::ranges::max_element(clients.entries, {}, &ClientDescriptor::last_input_sequence);
        if (chosen == clients.entries.end()) {
          return ds::none;
        }

        const auto text = html_tag::formatId(id);
        RequestClientCommand request;

        request.route = {.id = chosen->id, .generation = chosen->generation};
        request.action = action;
        request.target_id = pane;
        request.text = idText(text);
        const auto reply = talk.template exchange<ClientCommandResult>(request);
        if (reply.status == ClientCommandStatus::failed) {
          return ds::none;
        }

        return reply.value;
      }

    private:
      static ServerOptions serverOptions(const Options& options) {
        ServerOptions server{};

        server.socket = options.socket.valueOr("");
        return server;
      }

      Memory& memory_;
      const Options& options_;
      RuntimePaths<Memory> paths_;
    };

    // The rows a window lays document `id` out in at the width of `pane`, or the default when no
    // window answers.
    std::uint16_t measuredRows(Runtime& runtime, std::uint64_t pane, std::uint64_t id) {
      try {
        if (const auto measured = runtime.askWindow(ClientAction::html_measure, pane, id, measure_timeout_seconds); measured && *measured > 0) {
          return static_cast<std::uint16_t>(std::min<std::int64_t>(*measured, HtmlWireLimits::rows));
        }
      } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): a window that cannot measure leaves the default
      }

      return default_rows;
    }

    // Row k of `rows` holding the tag of document `id`, one per line.
    void appendRows(Text& output, std::uint64_t id, std::uint16_t rows) {
      ds::Array<char, html_tag::max_bytes> row{};

      for (std::uint16_t index = 1; index <= rows; ++index) {
        output.append(std::string_view{row.data(), html_tag::format(row.viewMut(), id, index, rows)});
        output.push('\n');
      }
    }

    void appendEntries(Text& output, std::span<const HtmlEntry> entries) {
      output.append("[");
      for (std::size_t index = 0; index < entries.size(); ++index) {
        const auto& entry = entries[index];

        ds::formatTo(output, R"({}{{"key":{},"value":{},"origin":{}}})", index == 0 ? "" : ",", quoteJson(entry.key), entry.value.empty() ? std::string_view{"null"} : entry.value, quoteJson(nameOf(entry.origin, origin_names)));
      }

      output.append("]");
    }

    int put(Memory& memory, Runtime& runtime, const Options& options) {
      const auto page = readPage(memory, options.path);
      const auto pane = callingPane();
      ControlSession talk{memory, runtime.socket()};

      talk.receiveTimeout(reply_timeout_seconds);
      const auto stored = talk.template exchange<HtmlStored>(PutHtml{.id = options.id, .pane_id = pane, .title = options.title, .html = page.view()}).stored;
      const auto id = html_tag::formatId(stored.id);
      Text output{memory};

      // A new document is shown where it was put; a new version reloads where it already shows.
      const bool shown = options.id == 0 && pane != 0 && !options.json;
      std::uint16_t rows = 0;

      if (shown) {
        rows = options.rows != 0 ? options.rows : measuredRows(runtime, pane, stored.id);
      }

      if (options.json) {
        ds::formatTo(output, "{{\"id\":{},\"version\":{}}}\n", quoteJson(idText(id)), stored.version);
      } else if (shown) {
        appendRows(output, stored.id, rows);
      } else {
        ds::formatTo(output, "t:{} version {}\n", idText(id), stored.version);
      }

      writeText(output);
      return 0;
    }

    int show(Memory& memory, Runtime& runtime, const Options& options) {
      const auto pane = callingPane();
      Text output{memory};

      std::uint16_t rows = options.rows;

      if (rows == 0) {
        rows = pane == 0 ? default_rows : measuredRows(runtime, pane, options.id);
      }

      appendRows(output, options.id, rows);
      writeText(output);
      return 0;
    }

    int set(Memory& memory, const Runtime& runtime, const Options& options) {
      // The texts the entries view, made before any entry so that none moves under one.
      ds::Vec<Text, Memory> keys{memory};
      ds::Vec<Text, Memory> values{memory};

      eachValue(options.arguments, [&](std::string_view word) {
        if (word.starts_with('{')) {
          JsonValue::parse(word).eachMember([&](const JsonValue& key, const JsonValue& value) {
            Text name{memory};

            key.string(name);
            keys.push(std::move(name));
            values.emplace(memory, value.encoded() == "null" ? std::string_view{} : value.encoded());
          });

          return;
        }

        const auto equals = word.find('=');
        if (equals == std::string_view::npos || equals == 0) {
          usage("InvalidValue");
        }

        const auto value = word.substr(equals + 1);
        Text encoded{memory};

        // A value that is JSON is kept as it is; any other text is a JSON string; none removes the key.
        try {
          if (!value.empty()) {
            static_cast<void>(JsonValue::parse(value));
            encoded.append(value);
          }
        } catch (const std::exception&) {
          ds::formatTo(encoded, "{}", quoteJson(value));
        }

        keys.emplace(memory, word.substr(0, equals));
        values.push(std::move(encoded));
      });

      if (keys.empty() || keys.size() > HtmlWireLimits::entries) {
        usage("InvalidValue");
      }

      ds::Vec<HtmlEntry, Memory> entries{memory};

      for (std::size_t index = 0; index < keys.size(); ++index) {
        entries.push(HtmlEntry{.key = keys[index].view(), .value = values[index].view(), .origin = HtmlOrigin::agent});
      }

      ControlSession talk{memory, runtime.socket()};

      talk.receiveTimeout(reply_timeout_seconds);
      const auto stored = talk.template exchange<HtmlStored>(WriteHtmlState{.id = options.id, .entries = entries.view()}).stored;
      Text output{memory};

      if (options.json) {
        ds::formatTo(output, "{{\"revision\":{}}}\n", stored.revision);
        writeText(output);
      }

      return 0;
    }

    int get(Memory& memory, const Runtime& runtime, const Options& options) {
      ControlSession talk{memory, runtime.socket()};

      talk.receiveTimeout(reply_timeout_seconds);
      const auto document = talk.template exchange<HtmlDocument>(ReadHtml{.id = options.id});
      Text output{memory};

      if (options.page) {
        output.append(document.html);
      } else if (!options.key.empty()) {
        const auto found = std::ranges::find(document.entries, options.key, &HtmlEntry::key);
        if (found == document.entries.end()) {
          throw Failure{"KeyNotFound", 2};
        }

        output.append(found->value);
        output.push('\n');
      } else {
        const auto id = html_tag::formatId(document.id);

        ds::formatTo(output, R"({{"id":{},"title":{},"version":{},"revision":{},"pane_id":{},"state":)", quoteJson(idText(id)), quoteJson(document.title), document.version, document.revision, document.pane_id);
        appendEntries(output, document.entries);
        output.append("}\n");
      }

      writeText(output);
      return 0;
    }

    // One line of JSON for each change, as it happens, until the runtime stops.
    int watch(Memory& memory, const Runtime& runtime, const Options& options) {
      ControlSession talk{memory, runtime.socket()};

      talk.receiveTimeout(0);

      static_cast<void>(talk.template exchange<RequestCompleted>(WatchHtml{.id = options.id, .watch = true}));
      for (;;) {
        const auto change = talk.template receive<HtmlChanged>();
        const auto id = html_tag::formatId(change.id);
        Text output{memory};

        ds::formatTo(output, R"({{"id":{},"change":{},"version":{},"revision":{},"entries":)", quoteJson(idText(id)), quoteJson(nameOf(change.change, change_names)), change.version, change.revision);
        appendEntries(output, change.entries);
        output.append("}\n");
        writeText(output);
      }
    }

    int list(Memory& memory, const Runtime& runtime, const Options& options) {
      ControlSession talk{memory, runtime.socket()};

      talk.receiveTimeout(reply_timeout_seconds);
      const auto listed = talk.template exchange<HtmlList>(ListHtml{});
      Text output{memory};

      if (options.json) {
        output.append("[");
      }

      for (std::size_t index = 0; index < listed.documents.size(); ++index) {
        const auto& document = listed.documents[index];
        const auto id = html_tag::formatId(document.id);

        if (options.json) {
          ds::formatTo(output, R"({}{{"id":{},"title":{},"version":{},"pane_id":{},"updated_ms":{},"bytes":{}}})", index == 0 ? "" : ",", quoteJson(idText(id)), quoteJson(document.title), document.version, document.pane_id, document.updated_ms, document.bytes);
        } else {
          ds::formatTo(output, "t:{}  v{}  {}\n", idText(id), document.version, EscapedField{document.title.empty() ? std::string_view{"untitled"} : document.title});
        }
      }

      if (options.json) {
        output.append("]\n");
      }

      writeText(output);
      return 0;
    }

    int remove(Memory& memory, const Runtime& runtime, const Options& options) {
      ControlSession talk{memory, runtime.socket()};

      talk.receiveTimeout(reply_timeout_seconds);

      static_cast<void>(talk.template exchange<HtmlStored>(RemoveHtml{.id = options.id}));
      return 0;
    }

    int open(Runtime& runtime, const Options& options) {
      if (!runtime.askWindow(ClientAction::html_open, callingPane(), options.id, reply_timeout_seconds)) {
        throw Failure{"no window opened the document", 2};
      }

      return 0;
    }

    int respond(Memory& memory, const Options& options) {
      Runtime runtime{memory, options};

      switch (options.command) {
      case Command::put:
        return put(memory, runtime, options);
      case Command::show:
        return show(memory, runtime, options);
      case Command::set:
        return set(memory, runtime, options);
      case Command::get:
        return get(memory, runtime, options);
      case Command::watch:
        return watch(memory, runtime, options);
      case Command::list:
        return list(memory, runtime, options);
      case Command::remove:
        return remove(memory, runtime, options);
      case Command::open:
        return open(runtime, options);
      }

      return 1;
    }

    constexpr ds::Array<std::string_view, 8> command_names{"put", "show", "set", "get", "watch", "list", "rm", "open"};

    // An option `options.command` takes, read with its value; false for a word that is not one.
    bool takeOption(tbc::mut_a<Options> options, Cursor& cursor, std::string_view argument) {
      if (argument == "--socket") {
        options.socket = cursor.take("MissingSocket");
      } else if (argument == "--json") {
        options.json = true;
      } else if (argument == "--id" && options.command == Command::put) {
        options.id = documentId(cursor.take("MissingDocument"));
      } else if (argument == "--title" && options.command == Command::put) {
        options.title = cursor.take("MissingTitle");
      } else if (argument == "--rows" && (options.command == Command::put || options.command == Command::show)) {
        options.rows = number<std::uint16_t>(cursor.take("MissingRows"), "InvalidRows");
        if (options.rows == 0 || options.rows > HtmlWireLimits::rows) {
          usage("InvalidRows");
        }
      } else if (argument == "--html" && options.command == Command::get) {
        options.page = true;
      } else if (argument == "--client" && options.command == Command::open) {
        options.client = positive(cursor.take("MissingClient"), "InvalidClient");
      } else {
        return false;
      }

      return true;
    }

    // A word that is no option: the document, the file put reads or the key get reads. set takes
    // its entries from the arguments themselves.
    void takeWord(tbc::mut_a<Options> options, tbc::val_a<std::string_view> argument, bool takes_id) {
      if ((takes_id || options.command == Command::watch) && options.id == 0) {
        options.id = documentId(argument);
      } else if (options.command == Command::put && options.path.empty()) {
        options.path = argument;
      } else if (options.command == Command::get && options.key.empty() && !options.page) {
        options.key = argument;
      } else if (options.command != Command::set) {
        usage("UnexpectedArgument");
      }
    }

  }

  Options Options::parse(Arguments words) {
    Cursor cursor{words};
    Options options;

    const auto command = cursor.take("MissingCommand");
    std::size_t index = 0;

    while (index < command_names.size() && command_names[index] != command) {
      ++index;
    }

    if (index == command_names.size()) {
      usage("UnknownCommand");
    }

    options.command = static_cast<Command>(index);
    options.arguments = cursor.rest();
    const bool takes_id = options.command != Command::put && options.command != Command::list && options.command != Command::watch;

    while (const auto word = cursor.next()) {
      if (takeOption(options, cursor, *word)) {
        continue;
      }

      if (word->starts_with("--")) {
        usage("UnknownOption");
      }

      takeWord(options, *word, takes_id);
    }

    if (takes_id && options.id == 0) {
      usage("MissingDocument");
    }

    if (options.title.size() > HtmlWireLimits::title_bytes) {
      usage("TitleTooLong");
    }

    return options;
  }

  int run(Memory& memory, const Options& options) {
    try {
      return respond(memory, options);
    } catch (const std::exception& error) {
      return commandFailure("html", error);
    }
  }

}
