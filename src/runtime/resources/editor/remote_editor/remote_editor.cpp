module;
#include "telar_platform/trace_macro.hpp"

module telar.runtime.resources.editor.remote_editor;

import std;
import telar.base.text;
import telar.sys.posix;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::runtime::resources::editor {

  namespace {

    // A host name, as gethostname writes it.
    constexpr std::size_t host_name_bytes = 256;

    // A path the environment names, copied with its NUL, as Rust's env::var returns its own String: a
    // later lookup may replace the environment it lives in. A path too long to use reads as absent.
    class EnvironmentPath {
    public:
      explicit EnvironmentPath(const char* name) noexcept {
        // Asked for before the lookup, which any later call into the project may replace.
        const auto destination = text_.viewMut();
        // NOLINTNEXTLINE(concurrency-mt-unsafe): POSIX has no thread-safe read of the environment
        [[tbc::unsafe("every EnvironmentPath of this file names a string literal, and getenv returns null or a NUL-terminated value")]] const char* value = std::getenv(name);
        if (value == nullptr) {
          return;
        }

        const std::string_view text{value};
        if (text.size() < PATH_MAX) {
          std::ranges::copy(text, destination.begin());
          destination[text.size()] = '\0';
          present_ = true;
        }
      }

      [[nodiscard]] const char* get() const noexcept {
        return present_ ? text_.data() : nullptr;
      }

    private:
      ds::Array<char, PATH_MAX> text_{};
      bool present_ = false;
    };
  }

  RemoteEditor::RemoteEditor(ConcurrentMemory& memory)
      : memory_(memory),
        output_(memory, output_limit),
        expression_(memory),
        path_(memory),
        editor_(memory) {
    constexpr std::size_t expression_bytes = std::size_t{10} * 1024;

    expression_.reserve(expression_bytes);
  }

  dispatch::DiskResult<> RemoteEditor::open(const OpenEditor& request, const RequestContext& context, EncodedReply<ConcurrentMemory>& reply) {
    return dispatch::onDisk([&] {
      reuseEditor(request, context, reply);
    });
  }

  void RemoteEditor::reuseEditor(const OpenEditor& request, const RequestContext& context, EncodedReply<ConcurrentMemory>& reply) {
    TELAR_TRACE("editor.open");
    path_.assign(request.path);
    editor_.assign(request.editor);
    struct stat status{};
    EditorOpened result{.request_id = request.request_id, .outcome = EditorOutcome::unavailable};
    [[tbc::unsafe("path_ is a String, whose bytes end in a NUL, and stat writes one stat into status")]] const int found = ::stat(path_.data(), &status);

    if (found != 0 || !S_ISREG(status.st_mode)) {
      result.outcome = EditorOutcome::missing;
      reply.send(result);
      return;
    }

    Session session{.request = request, .context = context, .kind = identifyEditor(request.editor), .deadline = Clock::now() + std::chrono::seconds{3}};

    try {
      if (context.editor_candidate_count != 0) {
        switch (session.kind) {
        case EditorKind::neovim:
          discoverNeovim(session);
          break;
        case EditorKind::vim:
          discoverVim(session);
          break;
        case EditorKind::emacs:
          discoverEmacs(session);
          break;
        case EditorKind::unsupported:
          break;
        }
      }

      if (session.opened != nullptr) {
        result.outcome = EditorOutcome::opened;
        result.pane_id = session.opened->pane;
        result.pane_generation = session.opened->generation;
      }
    } catch (...) {
      result.outcome = EditorOutcome::failed;
    }

    reply.send(result);
  }

  std::string_view RemoteEditor::command(Session& session, std::span<const std::string_view> arguments) {
    if (session.commands_left-- == 0 || Clock::now() >= session.deadline) {
      throw RequestError{FailureCode::resource_limit, "Editor command limit reached"};
    }

    Command launch{memory_, Launch{.cwd = "/", .arguments = arguments}, CommandPurpose::administration};
    if (output_.run(launch, session.deadline, false, session.context.cancelled) != 0) {
      throw RequestError{FailureCode::internal, "Editor command failed"};
    }

    return output_.text();
  }

  bool RemoteEditor::ownedPath(const char* path, bool directory) noexcept {
    // Group and others may write.
    constexpr mode_t shared_write = 0022;
    struct stat status{};

    [[tbc::unsafe("path is a C string by the precondition, so its first byte exists, and lstat writes one stat into status")]] {
      return path[0] == '/' && ::lstat(path, &status) == 0 && status.st_uid == ::geteuid() && (status.st_mode & shared_write) == 0 && (directory ? S_ISDIR(status.st_mode) : S_ISSOCK(status.st_mode));
    }
  }

  void RemoteEditor::scan(Session& session, std::string_view root, bool descend) { // NOLINT(misc-no-recursion): a scan descends one level at most, as the nested one does not descend
    if (session.opened != nullptr || root.size() >= PATH_MAX) {
      return;
    }

    ds::Array<char, PATH_MAX> directory{};

    std::ranges::copy(root, directory.viewMut().begin());
    [[tbc::unsafe("directory is a C string, as root is checked shorter than it and its other bytes stay zero")]] const bool owned = ownedPath(directory.data(), true);
    if (!owned) {
      return;
    }

    [[tbc::unsafe("directory is a C string, as root is checked shorter than it and its other bytes stay zero")]] FileDescriptor descriptor{::open(directory.data(), combineFlags(O_RDONLY, O_DIRECTORY, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
    if (!descriptor) {
      return;
    }

    [[tbc::unsafe("descriptor is open, checked above, and the stream closes it with closedir once fdopendir takes it")]] std::unique_ptr<DIR, decltype(&::closedir)> stream{::fdopendir(descriptor.get()), ::closedir};
    if (!stream) {
      return;
    }

    descriptor.release();
    while (session.entries_left != 0 && session.endpoints_left != 0 && session.opened == nullptr) {
      // NOLINTNEXTLINE(concurrency-mt-unsafe): readdir is unsafe only on a stream that another thread reads too, and this stream is the call's own
      [[tbc::unsafe("stream is the open directory stream this call owns, checked non-null above")]] const auto* entry = ::readdir(stream.get());
      if (entry == nullptr) {
        break;
      }

      --session.entries_left;
      const std::string_view name{std::data(entry->d_name)};
      if (name == "." || name == "..") {
        continue;
      }

      // Its bytes past the formatted path stay zero, so a path that fits is terminated.
      ds::Array<char, PATH_MAX> path{};
      const auto formatted = std::format_to_n(path.dataMut(), static_cast<std::ptrdiff_t>(path.size() - 1), "{}/{}", std::string_view{directory.data()}, name);
      if (std::cmp_greater_equal(formatted.size, path.size())) {
        continue;
      }

      [[tbc::unsafe("path is a C string, as its text is checked to fit before its last byte and its other bytes stay zero")]] {
        const bool nested = descend && ownedPath(path.data(), true);
        if (nested) {
          scan(session, path.data(), false);
        }

        // What is not a directory to descend into may be an editor's endpoint.
        const bool endpoint = !nested && ownedPath(path.data(), false);
        if (endpoint) {
          --session.endpoints_left;
        }

        if (endpoint && session.kind == EditorKind::emacs) {
          emacsEndpoint(session, path.data());
        } else if (endpoint && name.starts_with("nvim.")) {
          vimEndpoint(session, path.data());
        }
      }
    }
  }

  void RemoteEditor::discoverNeovim(Session& session) {
    if (const EnvironmentPath root{"XDG_RUNTIME_DIR"}; root.get() != nullptr) {
      scan(session, root.get(), true);
    }

    // A later lookup may overwrite what getenv returned, so the name is copied first.
    const EnvironmentPath user{"USER"};
    const std::string_view name = user.get() == nullptr ? std::string_view{} : std::string_view{user.get()};
    if (session.opened != nullptr || name.empty() || name.contains('/')) {
      return;
    }

    const EnvironmentPath temporary{"TMPDIR"};

    for (const char* root : {temporary.get(), "/tmp"}) {
      if (root == nullptr) {
        continue;
      }

      ds::Array<char, PATH_MAX> directory{};
      const auto formatted = std::format_to_n(directory.dataMut(), static_cast<std::ptrdiff_t>(directory.size() - 1), "{}/nvim.{}", std::string_view{root}, name);
      if (std::cmp_less(formatted.size, directory.size())) {
        scan(session, directory.data(), true);
      }
    }
  }

  void RemoteEditor::discoverVim(Session& session) {
    const ds::Array<std::string_view, 2> arguments{editor_, "--serverlist"};
    ds::String<ConcurrentMemory> names{memory_};

    try {
      names.assign(command(session, arguments));
    } catch (...) {
      return;
    }

    std::string_view remaining = names;

    while (!remaining.empty() && session.endpoints_left != 0 && session.opened == nullptr) {
      const auto split = remaining.find('\n');
      const auto endpoint = trimText(remaining.substr(0, split), " \r\n\t");

      remaining = split == std::string_view::npos ? std::string_view{} : remaining.substr(split + 1);
      if (endpoint.empty()) {
        continue;
      }

      --session.endpoints_left;
      vimEndpoint(session, endpoint);
    }
  }

  tbc::val_a<const EditorCandidate*> RemoteEditor::candidate(const Session& session, pid_t pid) const noexcept {
    const auto current = inspector_.identity(pid);
    if (!current) {
      return nullptr;
    }

    for (const auto& candidate : std::span{session.context.editor_candidates}.first(session.context.editor_candidate_count)) {
      if ((pid == candidate.process.pid || current->parent == candidate.process.pid) && inspector_.identity(candidate.process.pid) == candidate.process) {
        return &candidate;
      }
    }

    return nullptr;
  }

  void RemoteEditor::quote(std::string_view value, bool lisp) {
    const char delimiter = lisp ? '"' : '\'';

    expression_.push(delimiter);
    for (const char byte : value) {
      if (lisp && (byte == '"' || byte == '\\')) {
        expression_.push('\\');
      }

      expression_.push(byte);
      if (!lisp && byte == '\'') {
        expression_.push('\'');
      }
    }

    expression_.push(delimiter);
  }

  void RemoteEditor::number(std::uint32_t value) {
    constexpr std::size_t decimal_digits = 16;
    ds::Array<char, decimal_digits> bytes{};
    const auto result = std::to_chars(bytes.dataMut(), std::to_address(bytes.viewMut().end()), value);

    [[tbc::unsafe("to_chars returns a pointer within bytes, at or past its start")]] const auto length = static_cast<std::size_t>(result.ptr - bytes.data());

    expression_.append(std::string_view{bytes.data(), length});
  }

  void RemoteEditor::vimEndpoint(Session& session, std::string_view endpoint) {
    const std::string_view option = session.kind == EditorKind::neovim ? "--server" : "--servername";
    const ds::Array<std::string_view, 5> identity_arguments{editor_, option, endpoint, "--remote-expr", R"(getpid() . "\n" . hostname())"};
    std::string_view identity;

    try {
      identity = command(session, identity_arguments);
    } catch (...) {
      return;
    }

    const auto split = identity.find_first_of("\r\n");
    if (split == std::string_view::npos) {
      return;
    }

    pid_t pid = 0;
    const auto digits = identity.substr(0, split);
    const auto* const digits_end = std::to_address(digits.end());
    const auto parsed = std::from_chars(digits.data(), digits_end, pid);
    // from_chars reports success as the errc of value 0, which names no error.
    if (std::to_underlying(parsed.ec) != 0 || parsed.ptr != digits_end) {
      return;
    }

    ds::Array<char, host_name_bytes> host{};
    [[tbc::unsafe("gethostname writes at most host.size() - 1 bytes, so host's last byte stays the NUL that ends it")]] const int named = ::gethostname(host.dataMut(), host.size() - 1);
    if (named != 0 || trimText(identity.substr(split), " \r\n\t") != host.data()) {
      return;
    }

    const auto* target = candidate(session, pid);
    if (target == nullptr) {
      return;
    }

    expression_.assign("getpid() == ");
    number(static_cast<std::uint32_t>(pid));
    expression_.append(" && hostname() == ");
    quote(host.data(), false);
    expression_.append(" ? [execute('drop ' . fnameescape(");
    quote(session.request.path, false);
    expression_.append("))");
    if (session.request.line != 0) {
      expression_.append(", cursor(");
      number(session.request.line);
      expression_.append(", ");
      number(std::max(session.request.column, 1U));
      expression_.push(')');
    }

    expression_.append(", 1][-1] : 0");
    const ds::Array<std::string_view, 5> arguments{editor_, option, endpoint, "--remote-expr", expression_};
    if (trimText(command(session, arguments), " \r\n\t") != "1") {
      throw RequestError{FailureCode::internal, "Editor rejected open"};
    }

    session.opened = target;
  }

  void RemoteEditor::discoverEmacs(Session& session) {
    [[tbc::unsafe("socket.get() is null or the NUL-terminated copy socket holds, checked non-null first")]] {
      if (const EnvironmentPath socket{"EMACS_SOCKET_NAME"}; socket.get() != nullptr && ownedPath(socket.get(), false)) {
        emacsEndpoint(session, socket.get());
      }
    }

    if (const EnvironmentPath root{"XDG_RUNTIME_DIR"}; root.get() != nullptr) {
      ds::Array<char, PATH_MAX> path{};
      const auto formatted = std::format_to_n(path.dataMut(), static_cast<std::ptrdiff_t>(path.size() - 1), "{}/emacs", std::string_view{root.get()});
      if (std::cmp_less(formatted.size, path.size())) {
        scan(session, path.data(), false);
      }
    }

    const EnvironmentPath temporary{"TMPDIR"};

    for (const char* root : {temporary.get(), "/tmp"}) {
      if (root == nullptr) {
        continue;
      }

      ds::Array<char, PATH_MAX> path{};
      const auto formatted = std::format_to_n(path.dataMut(), static_cast<std::ptrdiff_t>(path.size() - 1), "{}/emacs{}", std::string_view{root}, ::getuid());
      if (std::cmp_less(formatted.size, path.size())) {
        scan(session, path.data(), false);
      }
    }
  }

  void RemoteEditor::emacsEndpoint(Session& session, std::string_view endpoint) {
    if (session.opened != nullptr) {
      return;
    }

    const auto slash = session.request.editor.rfind('/');

    editor_.assign(slash == std::string_view::npos ? std::string_view{} : session.request.editor.substr(0, slash + 1));
    editor_.append("emacsclient");
    const ds::Array<std::string_view, 6> identity_arguments{editor_, "--alternate-editor=/usr/bin/false", "--socket-name", endpoint, "--eval", "(emacs-pid)"};
    std::string_view identity;

    try {
      identity = trimText(command(session, identity_arguments), " \r\n\t");
    } catch (...) {
      return;
    }

    const auto parsed = parseExact<pid_t>(identity);
    if (!parsed) {
      return;
    }

    const auto pid = *parsed;
    ds::Array<char, host_name_bytes> host{};
    [[tbc::unsafe("gethostname writes at most host.size() - 1 bytes, so host's last byte stays the NUL that ends it")]] const int named = ::gethostname(host.dataMut(), host.size() - 1);
    if (named != 0) {
      return;
    }

    for (const auto& target : std::span{session.context.editor_candidates}.first(session.context.editor_candidate_count)) {
      if (inspector_.identity(target.process.pid) != target.process) {
        continue;
      }

      const auto terminal = inspector_.terminal(target.process.pid);
      if (terminal.view().empty()) {
        continue;
      }

      expression_.assign("(if (and (= (emacs-pid) ");
      number(static_cast<std::uint32_t>(pid));
      expression_.append(") (equal (system-name) ");
      quote(host.data(), true);
      expression_.append(")) (let ((f (catch 'found (dolist (f (frame-list)) (when (and (not (display-graphic-p f)) (equal (terminal-name (frame-terminal f)) (concat \"/dev/\" ");
      quote(terminal.view().substr(sizeof("/dev/") - 1), true);
      expression_.append("))) (throw 'found f)))))) (if f (with-selected-frame f (find-file (concat \"/:\" ");
      quote(session.request.path, true);
      expression_.append("))");
      if (session.request.line != 0) {
        expression_.append(" (goto-char (point-min)) (forward-line ");
        number(session.request.line - 1);
        expression_.append(") (move-to-column ");
        number(session.request.column == 0 ? 0 : session.request.column - 1);
        expression_.push(')');
      }

      expression_.append(" 1) 0)) 0)");
      const ds::Array<std::string_view, 6> arguments{editor_, "--alternate-editor=/usr/bin/false", "--socket-name", endpoint, "--eval", expression_};
      const auto result = trimText(command(session, arguments), " \r\n\t");
      if (result == "1") {
        session.opened = &target;
        return;
      }

      if (result != "0") {
        throw RequestError{FailureCode::internal, "Editor rejected open"};
      }
    }
  }

}
