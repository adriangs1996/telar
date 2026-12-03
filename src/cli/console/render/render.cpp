module telar.cli.console.render;

import telar.sys.posix;
import telar.sys.process;
import telar.platform.paths;
import telar.platform.primitives;
import telar.render.document;
import telar.render.markdown;
import telar.render.terminal;
import telar.base.ds;
import telar.base.text;

namespace telar::runtime::cli::render_command {

  RenderOptions RenderOptions::parse(std::span<char* const> words) {
    if (words.empty()) {
      throw std::invalid_argument{"MissingRenderKind"};
    }

    RenderOptions self;

    if (std::string_view{words.front()} != "markdown") {
      throw std::invalid_argument{"UnknownRenderKind"};
    }

    bool path_given = false;

    for (std::size_t index = 1; index < words.size(); ++index) {
      const std::string_view word = words[index];
      const auto value = [&](const char* missing) -> std::string_view {
        if (index + 1 >= words.size()) {
          throw std::invalid_argument{missing};
        }

        return words[++index];
      };

      if (word == "--format") {
        const auto format = value("MissingRenderFormat");
        if (format == "auto") {
          self.format = Format::automatic;
        } else if (format == "native") {
          self.format = Format::native;
        } else if (format == "ansi") {
          self.format = Format::ansi;
        } else {
          throw std::invalid_argument{"InvalidRenderFormat"};
        }
      } else if (word == "--pager") {
        self.pager = true;
      } else if (word == "--width") {
        const auto text = value("MissingRenderWidth");
        const auto width = parseExact<std::uint16_t>(text).valueOr(0);
        if (width < render::terminal::min_width) {
          throw std::invalid_argument{"InvalidRenderWidth"};
        }

        self.width = width;
      } else if ((word.starts_with('-') && word != "-") || path_given) {
        throw std::invalid_argument{"UnknownRenderOption"};
      } else {
        self.path = word;
        path_given = true;
      }
    }

    return self;
  }

  namespace {

    bool writeAll(int descriptor, std::string_view bytes) noexcept {
      while (!bytes.empty()) {
        const auto written = sys::write(descriptor, bytes);
        if (written < 0) {
          if (sys::lastError() == EINTR) {
            continue;
          }

          return false;
        }

        if (written == 0) {
          return false; // a descriptor that takes no byte would never drain bytes
        }

        bytes.remove_prefix(static_cast<std::size_t>(written));
      }

      return true;
    }

    // Reads all of descriptor, up to one byte past the limit so an oversized
    // source is detected without reading the rest of it.
    template <Allocator Memory>
    bool readSource(int descriptor, ds::String<Memory>& source) {
      constexpr std::size_t chunk = std::size_t{64} * 1024;
      const auto limit = render::markdown::max_source_bytes + 1;

      while (source.size() < limit) {
        const auto offset = source.size();

        source.resize(std::min(offset + chunk, limit));
        const auto free = source.viewMut().subspan(offset);
        const auto got = sys::read(descriptor, free);
        if (got < 0) {
          source.resize(offset);
          if (sys::lastError() == EINTR) {
            continue;
          }

          return false;
        }

        source.resize(offset + static_cast<std::size_t>(got));
        if (got == 0) {
          break;
        }
      }

      return true;
    }

    std::uint16_t terminalWidth(int descriptor) noexcept {
      constexpr std::uint16_t default_width = 80;
      winsize size{};
      [[tbc::unsafe("TIOCGWINSZ writes one winsize, the one passed")]] const bool known = ::ioctl(descriptor, TIOCGWINSZ, &size) == 0; // NOLINT(cppcoreguidelines-pro-type-vararg): ioctl's C signature is variadic
      if (known && size.ws_col != 0) {
        return size.ws_col;
      }

      return default_width;
    }

    std::atomic<int> stop_signal{0}; // NOLINT(cppcoreguidelines-avoid-non-const-global-variables): a signal handler reaches only a global

    void onStopSignal(int signal) noexcept {
      stop_signal.store(signal, std::memory_order_relaxed);
    }

    // Holds the controlling terminal in raw mode on the alternate screen, and
    // restores both however the command ends.
    class Viewer {
    public:
      explicit Viewer(FileDescriptor descriptor) noexcept
          : descriptor_(std::move(descriptor)) {}

      Viewer(const Viewer&) = delete;
      Viewer& operator=(const Viewer&) = delete;
      Viewer(Viewer&&) = delete;
      Viewer& operator=(Viewer&&) = delete;

      ~Viewer() {
        if (entered_) {
          static_cast<void>(writeAll(descriptor_.get(), "\x1b[?25h\x1b[?1049l"));
          [[tbc::unsafe("entered_ says saved_ holds the attributes tcgetattr read from descriptor_")]] {
            ::tcsetattr(descriptor_.get(), TCSAFLUSH, &saved_);
          }
        }
      }

      bool enter() noexcept {
        [[tbc::unsafe("tcgetattr writes one termios, saved_")]] const bool saved = ::tcgetattr(descriptor_.get(), &saved_) == 0;
        if (!saved) {
          return false;
        }

        termios raw = saved_;

        [[tbc::unsafe("cfmakeraw and tcsetattr take one termios, raw")]] {
          ::cfmakeraw(&raw);
          if (::tcsetattr(descriptor_.get(), TCSAFLUSH, &raw) != 0) {
            return false;
          }
        }

        entered_ = true;
        return writeAll(descriptor_.get(), "\x1b[?1049h\x1b[?25l\x1b[H\x1b[2J");
      }

      // Waits until the user quits: q, Escape, Ctrl-C or Ctrl-D, a hang-up or a stop signal. A
      // blocking read, as poll() rejects /dev/tty on macOS; the signal handlers are installed
      // without SA_RESTART, so a signal interrupts the read.
      void wait() noexcept {
        constexpr std::size_t key_bytes = 64;
        ds::Array<char, key_bytes> keys{};

        while (stop_signal.load(std::memory_order_relaxed) == 0) {
          const auto got = sys::read(descriptor_.get(), keys.viewMut());
          if (got < 0 && (sys::lastError() == EINTR || sys::lastError() == EAGAIN)) {
            continue;
          }

          if (got <= 0) {
            return;
          }

          const std::string_view typed{keys.data(), static_cast<std::size_t>(got)};
          // A lone Escape quits; an escape sequence (an arrow key) does not.
          if (typed == "\x1b" || typed.find_first_of("qQ\x03\x04") != std::string_view::npos) {
            return;
          }
        }
      }

    private:
      FileDescriptor descriptor_;
      termios saved_{};
      bool entered_ = false;
    };

    // Writes `telar render: ` and the formatted line to stderr, ignoring a failed write as stdio does.
    template <Allocator Memory, typename... Arguments>
    void report(Memory& memory, std::format_string<Arguments...> format, Arguments&&... arguments) {
      auto line = ds::format(memory, "telar render: ");

      ds::formatTo(line, format, std::forward<Arguments>(arguments)...);
      line.push('\n');
      static_cast<void>(writeAll(STDERR_FILENO, line));
    }

    // Reports `what` failed with the system error `code`.
    template <Allocator Memory>
    void reportError(Memory& memory, std::string_view what, int code) {
      constexpr std::size_t error_text_bytes = 128;
      ds::Array<char, error_text_bytes> text{};
      const auto* const message = sys::errorText(code, text.dataMut(), text.size());

      report(memory, "{}: {}", what, std::string_view{message});
    }

    template <Allocator Memory>
    void reportDocumentLimit(Memory& memory) {
      constexpr std::size_t kibibyte = 1024;

      report(memory, "the document exceeds the {} KiB limit render.max_document_bytes", render::max_document_bytes / kibibyte);
    }

    bool insidePane() noexcept {
      return !process_environment.lookup("TELAR_PANE_ID").empty();
    }

    template <Allocator Memory>
    int showPager(Memory& memory, const render::Document<Memory>& document, std::string_view name) {
      constexpr unsigned char first_printable = 0x20;
      constexpr char delete_character = 0x7f;
      FileDescriptor descriptor{openPath("/dev/tty", combineFlags(O_RDWR, O_CLOEXEC, O_NOCTTY))};
      if (!descriptor) {
        report(memory, "native rendering needs a controlling terminal; use --format ansi");
        return 1;
      }

      ds::String<Memory> output{memory};

      // Clients that cannot show documents still show what is running.
      output.append("\x1b[2mtelar render \xc2\xb7 ");
      for (const char byte : name) {
        if (static_cast<unsigned char>(byte) >= first_printable && byte != delete_character) {
          output.push(byte);
        }
      }

      output.append(" \xc2\xb7 q to quit\x1b[0m");
      if (!render::appendSequence(document, output)) {
        reportDocumentLimit(memory);
        return 1;
      }

      const int terminal_fd = descriptor.get();
      Viewer viewer{std::move(descriptor)};
      struct sigaction action{};

      sys::signalHandler(action) = onStopSignal;
      [[tbc::unsafe("sigemptyset writes the mask of action, a sigaction of this frame, and sigaction copies it")]] {
        sigemptyset(&action.sa_mask);
        for (const int signal : {SIGTERM, SIGHUP, SIGINT, SIGQUIT}) {
          ::sigaction(signal, &action, nullptr);
        }
      }

      if (!viewer.enter() || !writeAll(terminal_fd, output)) {
        report(memory, "could not write to the terminal");
        return 1;
      }

      viewer.wait();
      return 0;
    }

  }

  int run(Memory& memory, const RenderOptions& options) {
    const bool from_stdin = options.path.empty() || options.path == "-";
    if (from_stdin && sys::isatty(STDIN_FILENO)) {
      report(memory, "give a FILE or pipe the content to standard input");
      return 1;
    }

    ds::String<Memory> source{memory};

    {
      const FileDescriptor opened{from_stdin ? -1 : openPath(options.path, combineFlags(O_RDONLY, O_CLOEXEC))};
      if (!from_stdin && !opened) {
        reportError(memory, options.path, sys::lastError());
        return 1;
      }

      const bool read = readSource(from_stdin ? STDIN_FILENO : opened.get(), source);
      const auto error = sys::lastError();

      if (!read) {
        reportError(memory, "could not read the source", error);
        return 1;
      }
    }

    render::Document<Memory> document{memory};

    switch (render::markdown::render(source, document)) {
    case render::markdown::Error::none:
      break;
    case render::markdown::Error::too_large:
      report(memory, "the source exceeds the 4 MiB limit render.max_markdown_bytes");
      return 1;
    case render::markdown::Error::document_too_large:
      reportDocumentLimit(memory);
      return 1;
    case render::markdown::Error::parser:
      report(memory, "the Markdown parser failed");
      return 1;
    }

    const bool native =
        options.format == RenderOptions::Format::native ||
        (options.format == RenderOptions::Format::automatic && insidePane() && sys::isatty(STDOUT_FILENO));
    if (native && options.pager) {
      return showPager(memory, document, from_stdin ? std::string_view{"stdin"} : options.path);
    }

    // Natively, the styled text sits between the OSCs that begin and end the document's zone:
    // a client that draws documents shows the document in place of the text, any other the text.
    ds::String<Memory> output{memory};
    if (native && !render::appendSequence(document, output)) {
      reportDocumentLimit(memory);
      return 1;
    }

    render::terminal::render(document, options.width.valueOr(terminalWidth(STDOUT_FILENO)), output);
    if (native) {
      render::appendEnd(output);
    }

    if (!writeAll(STDOUT_FILENO, output)) {
      reportError(memory, "could not write the output", sys::lastError());
      return 1;
    }

    return 0;
  }

}
