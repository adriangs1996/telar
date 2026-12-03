module telar.runtime.review.service;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.base.text;
import telar.base.text.json;
import telar.base.text.utf8;
import telar.config.core;
import telar.git.checkout;
import telar.platform.fs;
import telar.platform.paths;
import telar.platform.primitives;
import telar.sys.posix;
import telar.platform.process;
import telar.render.document;
import telar.render.highlight;
import telar.runtime.review.diff;
import telar.runtime.review.flags;
import telar.runtime.review.store;
import telar.vocabulary;
import telar.wire.clients;
import telar.wire.vocabulary;
import telar.wire.runtime;
import telar.wire.review;

namespace telar::runtime {

  namespace {

    using Text = ds::String<ConcurrentMemory>;
    using Clock = std::chrono::steady_clock;

    constexpr auto git_time = std::chrono::seconds{10};
    // shortcut: a fetch holds the review's one worker this long at most; a queue of its own when PRs are large.
    constexpr auto fetch_time = std::chrono::seconds{60};
    // In a pull request's git directory: its editor starts no language server and its project
    // configuration stays off disk while it is untrusted, the marker listing what was kept off;
    // `:Telar trust` checks those out and renames it `telar-trusted`.
    constexpr std::string_view untrusted_marker = "/telar-untrusted";
    constexpr std::string_view trusted_marker = "/telar-trusted";
    constexpr auto render_time = std::chrono::seconds{2};
    // Lines of context a prompt shows around a hunk, as git does.
    constexpr std::uint32_t prompt_context = 3;
    // The width comments are rendered at, and the most rows a card is first given.
    constexpr std::size_t card_columns = 80;
    constexpr std::uint32_t card_rows_cap = 40;
    // git's empty tree: the base of a repository with no commit yet.
    constexpr std::string_view empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
    // A file read for its lines, or as an untracked file's content, is cut here.
    constexpr std::size_t file_bytes = std::size_t{4} * 1024 * 1024;

    // Writes `message` into `out`, which then holds exactly its bytes.
    template <typename Message>
    void encode(ds::Vec<Byte, ConcurrentMemory>& out, const Message& message) {
      out.resize(Codec::encodedSize(message));
      static_cast<void>(Codec::encode(message, out.viewMut()));
    }

    void pushEditor(ReviewResult& result, std::uint64_t pane, std::string_view payload) {
      result.editor.extend(std::span<const char>{payload});
      result.editor_ends.push(static_cast<std::uint32_t>(result.editor.size()));
      result.editor_panes.push(pane);
    }

    // A refusal the person reads: what an editor request is answered with when it cannot be done.
    struct Refusal {
      const char* message;
    };

    // --- JSON written for the editor.

    // Writes one JSON value at a time, with the commas between members and items.
    class JsonWriter {
    public:
      explicit JsonWriter(ConcurrentMemory& memory)
          : out_(memory) {}

      [[nodiscard]] std::string_view view() const noexcept {
        return out_.view();
      }

      // A value already written as JSON.
      JsonWriter& raw(std::string_view value) {
        separate();
        out_.append(value);
        return *this;
      }

      JsonWriter& open() {
        separate();
        out_.push('{');
        first_ = true;
        return *this;
      }

      JsonWriter& close() {
        out_.push('}');
        first_ = false;
        return *this;
      }

      JsonWriter& openArray() {
        separate();
        out_.push('[');
        first_ = true;
        return *this;
      }

      JsonWriter& closeArray() {
        out_.push(']');
        first_ = false;
        return *this;
      }

      JsonWriter& key(std::string_view name) {
        separate();
        appendJsonText(out_, name);
        out_.push(':');
        first_ = true;
        return *this;
      }

      JsonWriter& string(std::string_view value) {
        separate();
        appendJsonText(out_, value);
        return *this;
      }

      JsonWriter& number(std::uint64_t value) {
        separate();

        ds::Array<char, 24> digits{};
        const auto written = std::to_chars(digits.viewMut().data(), digits.viewMut().data() + digits.size(), value);

        out_.append(std::string_view{digits.data(), static_cast<std::size_t>(written.ptr - digits.data())});
        return *this;
      }

      JsonWriter& boolean(bool value) {
        separate();
        out_.append(value ? std::string_view{"true"} : std::string_view{"false"});
        return *this;
      }

      JsonWriter& field(std::string_view name, std::string_view value) {
        return key(name).string(value);
      }

      JsonWriter& field(std::string_view name, std::uint64_t value) {
        return key(name).number(value);
      }

      JsonWriter& flag(std::string_view name, bool value) {
        return key(name).boolean(value);
      }

    private:
      void separate() {
        if (!first_) {
          out_.push(',');
        }

        first_ = false;
      }

      Text out_;
      bool first_ = true;
    };

    // `text` as the JSON array `name` of its lines: empty text is one empty line, or none when
    // `empty_is_none`.
    void appendLines(JsonWriter& json, std::string_view name, std::string_view text, bool empty_is_none) {
      json.key(name).openArray();
      for (std::size_t start = 0; start <= text.size() && !(text.empty() && empty_is_none);) {
        const auto end = std::min(text.find('\n', start), text.size());

        json.string(text.substr(start, end - start));
        start = end + 1;
      }

      json.closeArray();
    }

    // A hunk id as the editor and `telar review --json` spell it: 16 lowercase hex digits.
    void appendId(Text& out, std::uint64_t id) {
      ds::Array<char, 16> digits{};

      for (std::size_t index = 0; index < digits.size(); ++index) {
        constexpr std::string_view hex = "0123456789abcdef";
        constexpr unsigned nibble_bits = 4;

        digits.atMut(digits.size() - 1 - index) = hex[(id >> (index * nibble_bits)) & 0xfU];
      }

      out.append(std::string_view{digits.data(), digits.size()});
    }

    void appendNumber(Text& out, std::uint64_t value) {
      ds::Array<char, 24> digits{};
      const auto written = std::to_chars(digits.viewMut().data(), digits.viewMut().data() + digits.size(), value);

      out.append(std::string_view{digits.data(), static_cast<std::size_t>(written.ptr - digits.data())});
    }

    // The last build or test command of a review, a session's evidence.
    struct Evidence {
      explicit Evidence(ConcurrentMemory& memory)
          : command(memory) {}

      // No pane in the worktree built or tested.
      bool ran = false;
      Text command;
      std::int32_t exit_code = 0;
      std::uint64_t finished = 0;
      std::uint32_t changed = 0;
    };

    // `evidence` as the editor reads it, none when nothing ran.
    void appendEvidence(JsonWriter& json, const Evidence& evidence) {
      if (!evidence.ran) {
        return;
      }

      ds::Array<char, 12> digits{};
      const auto written = std::to_chars(digits.dataMut(), digits.dataMut() + digits.size(), evidence.exit_code);

      json.key("evidence").open().field("command", evidence.command.view()).key("exit_code").raw(std::string_view{digits.data(), static_cast<std::size_t>(written.ptr - digits.data())});
      json.field("finished", evidence.finished).field("changed", evidence.changed).close();
    }

    // Who a hunk header says wrote it: the agent's turn, `t1`, or `unknown`; nothing when no
    // agent's write in the worktree is kept.
    void authorOf(bool tracked, std::uint32_t turn, Text& out) {
      out.clear();
      if (!tracked) {
        return;
      }

      out.assign(turn == 0 ? std::string_view{"unknown"} : std::string_view{"t"});
      if (turn != 0) {
        appendNumber(out, turn);
      }
    }

    // --- JSON read from the editor.

    // A member's text, unescaped into `out`; false when it is missing or not a string.
    bool readText(const JsonValue& object, std::string_view name, Text& out) {
      out.clear();

      const auto value = object.field(name);
      if (!value || !value->encoded().starts_with('"')) {
        return false;
      }

      value->string(out);
      return true;
    }

    // A member's number, written as a number or as a string of decimal or, with `hex`, hex digits.
    ds::Option<std::uint64_t> readNumber(const JsonValue& object, std::string_view name, bool hex = false) {
      const auto value = object.field(name);
      if (!value) {
        return ds::none;
      }

      auto text = value->encoded();
      if (text.size() >= 2 && text.front() == '"' && text.back() == '"') {
        text = text.substr(1, text.size() - 2);
      }

      constexpr int hex_base = 16;

      return parseExact<std::uint64_t>(text, hex ? hex_base : 10);
    }

    bool readFlag(const JsonValue& object, std::string_view name) {
      const auto value = object.field(name);

      return value && value->boolean();
    }

    // --- Text checks.

    // A comment's source as the review keeps it: valid UTF-8 within the cap, with every control
    // byte other than newline and tab removed. None when it is not UTF-8, too long or empty.
    bool cleanSource(std::string_view source, Text& out) {
      out.clear();
      if (source.size() > ReviewWireLimits::comment_bytes || inspectUtf8(source) != Utf8Validation::valid) {
        return false;
      }

      for (const char byte : source) {
        const auto code = static_cast<unsigned char>(byte);
        constexpr unsigned char delete_byte = 0x7f;
        constexpr unsigned char space = 0x20;

        if ((code < space && byte != '\n' && byte != '\t') || code == delete_byte) {
          continue;
        }

        out.push(byte);
      }

      while (!out.empty() && (out.view().back() == '\n' || out.view().back() == ' ')) {
        out.truncate(out.size() - 1);
      }

      return !out.empty();
    }

    // The longest run of backticks in `text`, so a fence around it can be longer.
    std::size_t longestTicks(std::string_view text) noexcept {
      std::size_t longest = 0;
      std::size_t run = 0;

      for (const char byte : text) {
        run = byte == '`' ? run + 1 : 0;
        longest = std::max(longest, run);
      }

      return longest;
    }

    void appendFence(Text& out, std::size_t ticks, std::string_view info) {
      for (std::size_t index = 0; index < ticks; ++index) {
        out.push('`');
      }

      out.append(info);
      out.push('\n');
    }

    // --- Files.

    // Reads at most `file_bytes` of a regular file, never through a link; false when it cannot.
    bool readFile(ConcurrentMemory& memory, std::string_view path, Text& out) {
      out.clear();

      const Text file{memory, path};
      const FileDescriptor descriptor{::open(file.data(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      if (!descriptor) {
        return false;
      }

      ds::Array<char, 16384> buffer{};

      while (out.size() < file_bytes) {
        const auto count = ::read(descriptor.get(), buffer.dataMut(), buffer.size());
        if (count < 0) {
          return false;
        }

        if (count == 0) {
          break;
        }

        out.append(std::string_view{buffer.data(), static_cast<std::size_t>(count)}.substr(0, file_bytes - out.size()));
      }

      return true;
    }

    // Line `number` of `text`, from one, without its newline; empty past the end.
    std::string_view lineOf(std::string_view text, std::uint32_t number) noexcept {
      for (std::uint32_t line = 1; line < number && !text.empty(); ++line) {
        const auto end = text.find('\n');

        text = end == std::string_view::npos ? std::string_view{} : text.substr(end + 1);
      }

      return text.substr(0, text.find('\n'));
    }

    std::uint64_t linesHash(std::string_view text, std::uint32_t from, std::uint32_t to) noexcept {
      auto hash = fnv1a64_basis;

      for (auto line = from; line <= to && line != 0; ++line) {
        hash = fnv1a64(lineOf(text, line), hash);
        hash = fnv1a64("\n", hash);
      }

      return hash;
    }

    // The lines a comment is on as `content` holds them now, each without a carriage return,
    // joined by newlines; false when it is on none, or they changed since it was written.
    bool anchoredLines(std::string_view content, const StoredComment& comment, Text& out) {
      out.clear();
      if (comment.from == 0 || comment.anchor_hash == 0 || content.empty() || linesHash(content, comment.from, comment.to) != comment.anchor_hash) {
        return false;
      }

      for (auto line = comment.from; line <= comment.to; ++line) {
        auto text = lineOf(content, line);

        if (text.ends_with('\r')) {
          text.remove_suffix(1);
        }

        if (line != comment.from) {
          out.push('\n');
        }

        out.append(text);
      }

      return true;
    }

    // What a comment's rendered document makes of it: the severity of its first alert, and
    // whether it holds a `suggestion` block, GitHub's convention for the lines to put instead.
    struct CommentFacts {
      ReviewSeverity severity = ReviewSeverity::none;
      bool suggests = false;
    };

    // The facts of a document in base64, as the store keeps it; the first suggestion's text goes
    // in `suggestion`.
    CommentFacts factsOf(ConcurrentMemory& memory, std::string_view encoded, Text& suggestion) {
      // By render::Callout: none, note, tip, important, warning, caution.
      constexpr ds::Array<ReviewSeverity, std::to_underlying(render::Callout::count)> severities{
          ReviewSeverity::none,
          ReviewSeverity::note,
          ReviewSeverity::note,
          ReviewSeverity::none,
          ReviewSeverity::should_fix,
          ReviewSeverity::blocker,
      };

      CommentFacts facts;
      ds::Vec<std::uint8_t, ConcurrentMemory> bytes{memory};
      render::Document<Memory> document{memory};

      suggestion.clear();
      bytes.resize(std::min(encoded.size(), ReviewWireLimits::document_bytes));

      const auto decoded = encoded.empty() ? ds::none : base64::decode(encoded, bytes.viewMut());
      if (!decoded || render::decode(bytes.view().first(*decoded), document) != render::DecodeError::none) {
        return facts;
      }

      bool alerted = false;

      for (const auto& block : document.blocks.view()) {
        if (!alerted && block.callout != render::Callout::none) {
          alerted = true;
          facts.severity = severities[std::to_underlying(block.callout)];
        }

        if (!facts.suggests && block.kind == render::BlockKind::code && document.view(block.info) == "suggestion") {
          facts.suggests = true;
          suggestion.assign(document.view(render::Span{.offset = block.first, .size = block.count}));
        }
      }

      return facts;
    }

    std::string_view baseName(std::string_view path) noexcept {
      while (path.size() > 1 && path.ends_with('/')) {
        path.remove_suffix(1);
      }

      const auto slash = path.find_last_of('/');

      return slash == std::string_view::npos ? path : path.substr(slash + 1);
    }

    bool inside(std::string_view path, std::string_view root) noexcept {
      return path == root || (path.starts_with(root) && path.size() > root.size() && (root.ends_with('/') || path[root.size()] == '/'));
    }

    // `path` with its symlinks resolved, as git reports a checkout's root; `path` itself when it
    // cannot be resolved.
    void realDirectory(std::string_view path, Text& out) {
      ds::Array<char, PATH_MAX> resolved{};

      // `out` holds the path NUL-terminated for realpath, then what it resolved to.
      out.assign(path);
      out.assign(::realpath(out.data(), resolved.dataMut()) != nullptr ? std::string_view{resolved.data()} : path);
    }

    // The agent CLIs telar starts as a reviewer that only reads and comments, each restriction
    // checked with real calls, in the order offered when telar does not know who wrote the change.
    // Not Codex: its read-only sandbox also refuses the Unix socket `telar review comment` connects to.
    struct NewReviewer {
      std::string_view provider;
      std::string_view label;
    };

    constexpr ds::Array<NewReviewer, 2> new_reviewers{
        NewReviewer{.provider = "claude", .label = "New reviewer · Claude Code (read-only) · read-only · no shell but telar review · no network"},
        NewReviewer{.provider = "pi", .label = "New reviewer · Pi (read-only) · read-only · no shell · no network"},
    };

#include "pi_reviewer.inc"

    // A Pi reviewer has no shell to run the `telar review` lines of its prompt: its extension's tools
    // run them.
    constexpr std::string_view pi_reviewer_prompt = "You have no shell: read the review with the telar_review tool and file each finding with the telar_review_comment tool, whose target and text are those of the telar review comment lines the prompt shows.";
    constexpr std::string_view pi_state_marker = "// telar-integration: pi";

    // Writes the extension a Pi reviewer reads and comments with, owner-only, into telar's data
    // directory, and leaves its path in `out`.
    void writePiReviewer(std::string_view data_home, Text& out) {
      if (!data_home.starts_with('/')) {
        throw Refusal{"telar has no data directory to keep the Pi reviewer's extension in."};
      }

      bool written = false;

      out.assign(data_home);
      out.append("/telar/pi");
      try {
        createPrivateDirectory(out.view());
        out.append("/reviewer.ts");

        const auto directory = openPrivateParent(out.view());

        written = writePrivateFile(directory.get(), "reviewer.ts", byteView(pi_reviewer_extension), PrivateFileMode::replace) == 0;
      } catch (const std::exception&) {
        written = false;
      }

      if (!written) {
        throw Refusal{"Could not write the Pi reviewer's extension into telar's data directory."};
      }
    }

    // The user's own file of `agent` that `telar integration install` writes, in the agent's
    // directory override when set, else under HOME.
    void agentFile(ConcurrentMemory& memory, AgentProvider agent, Text& out) {
      const auto provider = config::IntegrationProvider::describe(agent);
      const auto* variable = std::getenv(provider.environment); // NOLINT(concurrency-mt-unsafe): POSIX has no thread-safe read of the environment
      // Copied out of the environment, as installed() does: another thread may change it.
      const Text directory{memory, variable != nullptr ? std::string_view{variable} : std::string_view{}};

      if (!directory.empty()) {
        out.assign(directory.view());
      } else {
        out.assign(processHome());
        out.push('/');
        out.append(provider.home_directory);
      }

      out.push('/');
      out.append(provider.file);
    }

    // The settings that sign Claude Code in, which --restricted would not load from the user's own
    // settings file: the helpers and the variables of `env` that reach the model, as one JSON object
    // for --settings. Never a permission, hook, MCP server or plugin. Empty when there are none, or
    // the file is missing, invalid, too large, or someone else's or writable by others.
    void claudeSignIn(ConcurrentMemory& memory, Text& out) {
      constexpr std::size_t settings_limit = 1024 * 1024;
      constexpr mode_t writable_by_others = 0022;
      constexpr ds::Array<std::string_view, 6> helpers{"apiKeyHelper", "proxyAuthHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh", "otelHeadersHelper"};
      constexpr ds::Array<std::string_view, 3> prefixes{"ANTHROPIC_", "AWS_", "VERTEX_REGION_"};
      constexpr ds::Array<std::string_view, 23> variables{
          "CLAUDE_CODE_USE_BEDROCK",
          "CLAUDE_CODE_USE_VERTEX",
          "CLAUDE_CODE_USE_FOUNDRY",
          "CLAUDE_CODE_USE_GATEWAY",
          "CLAUDE_CODE_USE_MANTLE",
          "CLAUDE_CODE_USE_ANTHROPIC_AWS",
          "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
          "CLAUDE_CODE_SKIP_BEDROCK_AUTH",
          "CLAUDE_CODE_SKIP_VERTEX_AUTH",
          "CLAUDE_CODE_SKIP_FOUNDRY_AUTH",
          "CLAUDE_CODE_SKIP_MANTLE_AUTH",
          "CLAUDE_CODE_SKIP_ANTHROPIC_AWS_AUTH",
          "CLAUDE_CODE_SKIP_ANTHROPIC_GOOGLE_CLOUD_AUTH",
          "CLAUDE_CODE_API_KEY_HELPER_TTL_MS",
          "CLAUDE_CODE_CLIENT_CERT",
          "CLAUDE_CODE_CLIENT_KEY",
          "CLAUDE_CODE_CLIENT_KEY_PASSPHRASE",
          "CLOUD_ML_REGION",
          "GOOGLE_APPLICATION_CREDENTIALS",
          "HTTPS_PROXY",
          "HTTP_PROXY",
          "NO_PROXY",
          "NODE_EXTRA_CA_CERTS",
      };

      const auto signs_in = [&](std::string_view name) {
        return std::ranges::contains(variables.view(), name) || std::ranges::any_of(prefixes.view(), [&](std::string_view prefix) {
          return name.starts_with(prefix);
        });
      };

      Text path{memory};
      JsonWriter json{memory};
      Text text{memory};
      bool kept = false;

      out.clear();
      agentFile(memory, AgentProvider::claude, path);
      try {
        // Followed when it is a link, as Claude Code follows it; what it opens must be the user's alone to write.
        const FileDescriptor file{::open(path.data(), combineFlags(O_RDONLY, O_NONBLOCK, O_CLOEXEC, O_NOCTTY))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
        struct stat metadata{};

        if (!file || ::fstat(file.get(), &metadata) != 0 || metadata.st_uid != ::geteuid() || (metadata.st_mode & writable_by_others) != 0) {
          return;
        }

        const auto contents = readFileContents(memory, file.get(), settings_limit);
        const auto settings = JsonValue::parse(contents.view());

        json.open();
        for (const auto name : helpers.view()) {
          if (const auto value = settings.field(name); value && value->encoded().starts_with('"')) {
            value->string(text);
            json.field(name, text.view());
            kept = true;
          }
        }

        if (const auto env = settings.field("env"); env && env->encoded().starts_with('{')) {
          bool opened = false;

          env->eachMember([&](const JsonValue& key, const JsonValue& value) {
            key.string(text);
            if (!signs_in(text.view()) || !value.encoded().starts_with('"')) {
              return;
            }

            if (!opened) {
              json.key("env").open();
              opened = true;
            }

            json.key(text.view());
            value.string(text);
            json.string(text.view());
          });

          if (opened) {
            json.close();
            kept = true;
          }
        }

        json.close();
      } catch (const std::exception&) {
        return;
      }

      if (kept) {
        out.assign(json.view());
      }
    }

    // Telar's state extension for Pi, as `telar integration install pi` writes it, when it is there:
    // loaded beside the reviewer's so the sidebar still sees the reviewer work. Empty when it is
    // not, or the file there is not telar's.
    void piStateExtension(ConcurrentMemory& memory, Text& out) {
      agentFile(memory, AgentProvider::pi, out);

      const FileDescriptor file{::open(out.data(), combineFlags(O_RDONLY, O_NONBLOCK, O_NOFOLLOW, O_CLOEXEC))}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      ds::Array<char, pi_state_marker.size()> head{};
      struct stat metadata{};

      if (!file || ::fstat(file.get(), &metadata) != 0 || !S_ISREG(metadata.st_mode) || ::read(file.get(), head.dataMut(), head.size()) != static_cast<ssize_t>(head.size()) || std::string_view{head.data(), head.size()} != pi_state_marker) {
        out.clear();
      }
    }

    // Whether `program` is on the runtime's PATH, where a pane it starts looks for it.
    bool installed(ConcurrentMemory& memory, std::string_view program) {
      const auto* variable = std::getenv("PATH"); // NOLINT(concurrency-mt-unsafe): POSIX has no thread-safe read of the environment
      // Copied out of the environment, as std::env::var does: another thread may change it.
      const Text path{memory, variable != nullptr ? std::string_view{variable} : std::string_view{}};
      ds::Array<char, PATH_MAX> found{};

      return findExecutable({.path = path.view(), .program = program}, found.viewMut());
    }

    // A pull request is untrusted: an agent that reviews it has no shell of its own.
    bool untrusted(std::string_view source) {
      return source.starts_with("pr:");
    }

    // Whether `path` is in the checkout at `root`, and not in a worktree telar made nested under it.
    bool inCheckout(ConcurrentMemory& memory, const ReviewRequest& request, std::string_view root, std::string_view path) {
      Text directory{memory};
      Text nested{memory};

      realDirectory(path, directory);

      bool here = inside(directory.view(), root);

      for (std::size_t index = 0; here && index < request.worktrees.size(); ++index) {
        realDirectory(request.worktrees[index].path.view(), nested);
        here = nested.view() == root || !inside(nested.view(), root) || !inside(directory.view(), nested.view());
      }

      return here;
    }

    // When a file was last modified, in milliseconds since the epoch.
    std::uint64_t modifiedMs(const struct stat& status) noexcept {
#ifdef __APPLE__
      const auto& modified = status.st_mtimespec;
#else
      const auto& modified = status.st_mtim;
#endif
      constexpr std::int64_t thousand = 1000;
      constexpr std::int64_t million = 1'000'000;

      return static_cast<std::uint64_t>(std::max<std::int64_t>(0, (modified.tv_sec * thousand) + (modified.tv_nsec / million)));
    }

    // A command line as the evidence shows it, for it is the user's text: control bytes as
    // spaces, no byte of a broken character, and cut to what the lens shows, `…` where it was.
    void cleanCommand(std::string_view command, Text& out) {
      constexpr std::string_view ellipsis = "…";
      constexpr unsigned char space = 0x20;
      constexpr unsigned char delete_byte = 0x7f;
      const bool valid = inspectUtf8(command) == Utf8Validation::valid;

      out.clear();
      for (const char byte : command) {
        const auto code = static_cast<unsigned char>(byte);

        if (code > delete_byte && !valid) {
          continue;
        }

        out.push(code < space || code == delete_byte ? ' ' : byte);
      }

      if (out.size() > ReviewWireLimits::evidence_bytes) {
        out.truncate(utf8Prefix(out.view(), ReviewWireLimits::evidence_bytes - ellipsis.size()).size());
        out.append(ellipsis);
      }
    }

    // --- git.

    // git in one checkout, through HardenedGit: no hook, fsmonitor or filter driver of the
    // repository runs, and whatever runs past its deadline is stopped.
    class Git {
    public:
      Git(ConcurrentMemory& memory, std::string_view root, std::chrono::seconds time = git_time)
          : output_(memory, ReviewLimits::diff_bytes),
            git_(memory, root),
            deadline_(Clock::now() + time) {
        git_.inspect([&](Command<ConcurrentMemory>& command) {
          return std::pair{output_.run(command, deadline_), output_.text()};
        },
            [] {
              throw Refusal{"Git refused this repository's settings; nothing was read."};
            });
      }

      // What the command printed, or none when it failed.
      ds::Option<std::string_view> run(std::span<const std::string_view> arguments) {
        const auto status = git_.with(arguments, [&](Command<ConcurrentMemory>& command) {
          return output_.run(command, deadline_);
        });

        if (status != 0 || output_.truncated()) {
          return ds::none;
        }

        return output_.text();
      }

      ds::Option<std::string_view> run(std::initializer_list<std::string_view> arguments) {
        return run(std::span{arguments.begin(), arguments.size()});
      }

      // The first line of what the command printed, or none.
      ds::Option<std::string_view> line(std::initializer_list<std::string_view> arguments) {
        auto text = run(arguments);
        if (!text) {
          return ds::none;
        }

        return text->substr(0, text->find('\n'));
      }

      bool apply(std::initializer_list<std::string_view> arguments, std::string_view input) {
        const ds::Array<std::string_view, 1> pieces{input};
        const auto status = git_.with(arguments, [&](Command<ConcurrentMemory>& command) {
          return output_.runWithInput(command, deadline_, pieces.view());
        });

        return status == 0;
      }

    private:
      CommandOutput<ConcurrentMemory> output_;
      HardenedGit<ConcurrentMemory> git_;
      Clock::time_point deadline_;
    };

    // Writes the file at `path` to the repository's object database; false when git could not.
    bool storeBlob(Git& git, std::string_view path, Text& blob) {
      const auto id = git.line({"hash-object", "-w", "--no-filters", "--", path});
      const bool hex = id && (id->size() == 40 || id->size() == 64) && std::ranges::all_of(*id, [](char byte) {
        return (byte >= '0' && byte <= '9') || (byte >= 'a' && byte <= 'f');
      });

      if (!hex) {
        return false;
      }

      blob.assign(*id);
      return true;
    }

    // A hunk's new lines in the file, with the line on each side of them; `start` and `end` say
    // they reach the file's start or end.
    struct Block {
      std::string_view text;
      bool start = false;
      bool end = false;
    };

    // The block of the hunk at `new_start`, `new_count`; none when the file has fewer lines.
    ds::Option<Block> blockOf(std::string_view content, std::uint32_t new_start, std::uint32_t new_count) noexcept {
      const std::uint32_t before = new_count == 0 ? new_start : new_start - 1;
      const std::uint32_t after = before + new_count + 1;
      std::size_t from = 0;
      std::size_t to = content.size();
      bool started = before <= 1;
      bool ended = false;
      std::uint32_t line = 1;

      for (std::size_t at = 0; at < content.size() && !ended; ++at) {
        if (content[at] != '\n') {
          continue;
        }

        ++line;
        if (line == before) {
          from = at + 1;
          started = true;
        }

        if (line == after + 1) {
          to = at + 1;
          ended = true;
        }
      }

      if (!started) {
        return ds::none;
      }

      return Block{.text = content.substr(from, to - from), .start = before == 0, .end = !ended};
    }

    // Whether `snapshot` holds the block as whole lines.
    bool holds(std::string_view snapshot, const Block& block) noexcept {
      if (block.start) {
        return block.end ? snapshot == block.text : snapshot.starts_with(block.text);
      }

      if (block.end) {
        const auto at = snapshot.size() - block.text.size();

        return snapshot.ends_with(block.text) && (at == 0 || snapshot[at - 1] == '\n');
      }

      for (auto at = snapshot.find(block.text); at != std::string_view::npos; at = snapshot.find(block.text, at + 1)) {
        if (at == 0 || snapshot[at - 1] == '\n') {
          return true;
        }
      }

      return false;
    }

  }

  // --- Sources.

  ds::Option<ReviewSource> parseReviewSource(std::string_view text) noexcept {
    const auto acceptable = [](std::string_view rev) {
      return !rev.empty() && !rev.starts_with('-') && std::ranges::none_of(rev, [](char byte) {
        return static_cast<unsigned char>(byte) <= ' ' || byte == '\x7f' || byte == ':';
      });
    };

    if (text.empty() || text == "uncommitted") {
      return ReviewSource{};
    }

    if (text.starts_with("pr:")) {
      const auto number = text.substr(3);
      const bool valid = !number.empty() && number.size() <= 9 && !number.starts_with('0') && std::ranges::all_of(number, [](char byte) {
        return byte >= '0' && byte <= '9';
      });

      return valid ? ds::Option<ReviewSource>{ReviewSource{.kind = ReviewSourceKind::pull, .name = number}} : ds::none;
    }

    if (text.starts_with("worktree:")) {
      const auto name = text.substr(std::string_view{"worktree:"}.size());

      return acceptable(name) || (!name.empty() && !name.starts_with('-') && !name.contains('\n')) ? ds::Option<ReviewSource>{ReviewSource{.kind = ReviewSourceKind::worktree, .name = name}} : ds::none;
    }

    const auto dots = text.find("..");
    if (dots == std::string_view::npos || text.substr(dots + 2).starts_with('.')) {
      return ds::none;
    }

    const auto from = text.substr(0, dots);
    const auto to = text.substr(dots + 2);

    if (!acceptable(from) || !acceptable(to)) {
      return ds::none;
    }

    return ReviewSource{.kind = ReviewSourceKind::range, .from = from, .to = to};
  }

  std::string_view writtenPath(std::string_view event) noexcept {
    constexpr std::string_view mark = "» ";
    // Every agent names its tools that write files with one of these: Edit, Write, MultiEdit,
    // write_to_file, replace_file_content, apply_patch.
    constexpr ds::Array<std::string_view, 4> writes{"edit", "write", "patch", "replace"};

    if (!event.starts_with(mark)) {
      return {};
    }

    event.remove_prefix(mark.size());

    const auto space = event.find(' ');
    if (space == std::string_view::npos) {
      return {};
    }

    const auto tool = event.substr(0, space);
    const bool writer = std::ranges::any_of(writes.view(), [&](std::string_view word) {
      return !std::ranges::search(tool, word, [](char left, char right) {
        return asciiLower(left) == right;
      }).empty();
    });

    if (!writer) {
      return {};
    }

    auto path = event.substr(space + 1);

    path.remove_prefix(std::min(path.size(), path.find_first_not_of(' ')));
    return path;
  }

  bool buildsOrTests(std::string_view command) noexcept {
    // A program and the words that must follow it; `run test` also takes `run test:unit`.
    static constexpr ds::Array<std::string_view, 52> known{
        "make",
        "gmake",
        "ninja",
        "ctest",
        "pytest",
        "rspec",
        "rake",
        "just",
        "gradle",
        "gradlew",
        "mvn",
        "mvnw",
        "bazel",
        "bazelisk",
        "tox",
        "jest",
        "vitest",
        "phpunit",
        "xcodebuild",
        "cmake --build",
        "cargo build",
        "cargo test",
        "cargo nextest",
        "go build",
        "go test",
        "npm test",
        "npm run build",
        "npm run test",
        "pnpm test",
        "pnpm build",
        "pnpm run build",
        "pnpm run test",
        "yarn test",
        "yarn build",
        "yarn run build",
        "yarn run test",
        "bun test",
        "bun run build",
        "bun run test",
        "dotnet build",
        "dotnet test",
        "swift build",
        "swift test",
        "zig build",
        "mix test",
        "deno test",
        "python -m pytest",
        "python3 -m pytest",
        "bundle exec rspec",
        "bundle exec rake",
        "meson test",
        "meson compile",
    };

    const auto matches = [](std::string_view word, std::string_view wanted) {
      return word == wanted || (word.starts_with(wanted) && word.size() > wanted.size() && word[wanted.size()] == ':');
    };

    // `NAME=value`, which sets the environment of the program after it.
    const auto assignment = [](std::string_view word) {
      const auto equals = word.find('=');

      return equals != 0 && equals != std::string_view::npos && std::ranges::all_of(word.substr(0, equals), [](char byte) {
        return byte == '_' || (byte >= '0' && byte <= '9') || (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z');
      });
    };

    for (std::size_t start = 0; start < command.size();) {
      const auto end = std::min(command.find_first_of(";&|()\n", start), command.size());
      const auto simple = command.substr(start, end - start);
      ds::Array<std::string_view, 3> words{};
      std::size_t count = 0;

      for (std::size_t from = 0; from < simple.size() && count < words.size();) {
        const auto until = std::min(simple.find_first_of(" \t", from), simple.size());
        const auto word = simple.substr(from, until - from);

        from = until + 1;
        if (word.empty() || (count == 0 && (assignment(word) || word == "time" || word == "env"))) {
          continue;
        }

        words.atMut(count) = count == 0 ? word.substr(word.find_last_of('/') + 1) : word;
        ++count;
      }

      const bool found = count != 0 && std::ranges::any_of(known.view(), [&](std::string_view pattern) {
        std::size_t index = 0;

        for (std::size_t from = 0; from <= pattern.size(); ++index) {
          const auto until = std::min(pattern.find(' ', from), pattern.size());

          if (index == count || (index == 0 ? words[0] != pattern.substr(from, until - from) : !matches(words[index], pattern.substr(from, until - from)))) {
            return false;
          }

          from = until + 1;
        }

        return true;
      });

      if (found) {
        return true;
      }

      start = end + 1;
    }

    return false;
  }

  ReviewCommand::ReviewCommand(ConcurrentMemory& memory)
      : command(memory),
        directory(memory) {}

  ReviewWorktree::ReviewWorktree(ConcurrentMemory& memory)
      : path(memory),
        branch(memory),
        title(memory),
        base(memory) {}

  ReviewAgent::ReviewAgent(ConcurrentMemory& memory)
      : provider(memory),
        status(memory),
        directory(memory),
        last_event(memory) {}

  ReviewRequest::ReviewRequest(ConcurrentMemory& memory)
      : text(memory),
        path(memory),
        source(memory),
        file(memory),
        author(memory),
        worktrees(memory),
        agents(memory),
        commands(memory) {}

  ReviewDelivery::ReviewDelivery(ConcurrentMemory& memory)
      : text(memory),
        program(memory),
        directory(memory),
        arguments(memory),
        receipt(memory),
        provider(memory) {}

  ReviewResult::ReviewResult(ConcurrentMemory& memory)
      : editor(memory),
        editor_ends(memory),
        editor_panes(memory),
        cards(memory),
        card_ends(memory),
        card_panes(memory),
        reply(memory),
        changed(memory),
        notification(memory) {}

  // A review resolved: where it is, what it compares, and what changed.
  struct ReviewService::Session {
    explicit Session(ConcurrentMemory& memory)
        : key(memory),
          source(memory),
          label(memory),
          root(memory),
          base(memory),
          head(memory),
          head_label(memory),
          repository(memory),
          set(memory),
          staged(memory),
          viewed(memory),
          order(memory),
          evidence(memory) {}

    Text key;
    Text source;
    Text label;
    Text root;
    Text base;
    // The commit compared, or empty for the worktree's files.
    Text head;
    Text head_label;
    Text repository;
    bool readonly = false;
    ChangeSet set;
    ds::Vec<std::uint64_t, ConcurrentMemory> staged;
    ds::Vec<std::uint64_t, ConcurrentMemory> viewed;
    // Each shown hunk, in the review's order: its file's index in the set, and the hunk's index
    // in the file.
    struct Place {
      std::uint32_t file = 0;
      std::uint32_t hunk = 0;
    };

    ds::Vec<Place, ConcurrentMemory> order;
    Evidence evidence;

    [[nodiscard]] bool isViewed(std::uint64_t id) const noexcept {
      return std::ranges::find(viewed.view(), id) != viewed.view().end();
    }

    [[nodiscard]] bool isStaged(std::uint64_t id) const noexcept {
      return std::ranges::find(staged.view(), id) != staged.view().end();
    }

    // The hunk's index in the review, from one; zero for none.
    [[nodiscard]] std::uint32_t indexOf(std::uint64_t id) const noexcept {
      for (std::uint32_t index = 0; index < order.size(); ++index) {
        const auto place = order[index];

        if (set.hunks(set.files()[place.file])[place.hunk].id == id) {
          return index + 1;
        }
      }

      return 0;
    }

    [[nodiscard]] std::uint32_t viewedCount() const noexcept {
      std::uint32_t count = 0;

      for (const auto place : order.view()) {
        count += isViewed(set.hunks(set.files()[place.file])[place.hunk].id) ? 1U : 0U;
      }

      return count;
    }
  };

  namespace {

    // --- Building a session.

    // Where the worktree a directory is in has its root, by git.
    bool topLevel(ConcurrentMemory& memory, std::string_view directory, Text& root) {
      Git git{memory, directory};
      const auto top = git.line({"rev-parse", "--show-toplevel"});
      if (!top || top->empty()) {
        return false;
      }

      root.assign(*top);
      return true;
    }

    // The commit a rev names, checked as git's `rev-parse --verify --end-of-options REV^{commit}`.
    bool commitOf(Git& git, std::string_view rev, Text& commit, ConcurrentMemory& memory) {
      Text spec{memory};

      spec.append(rev);
      spec.append("^{commit}");

      const auto found = git.line({"rev-parse", "--verify", "--quiet", "--end-of-options", spec.view()});
      if (!found || found->empty()) {
        return false;
      }

      commit.assign(*found);
      return true;
    }

    // The repository's default branch: origin's HEAD, then main, then master.
    bool defaultBase(Git& git, Text& base, ConcurrentMemory& memory) {
      if (const auto remote = git.line({"symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"}); remote && !remote->empty()) {
        base.assign(*remote);
        return true;
      }

      Text commit{memory};

      for (const std::string_view name : {"main", "master"}) {
        if (commitOf(git, name, commit, memory)) {
          base.assign(name);
          return true;
        }
      }

      return false;
    }

    // What an agent or an editor started in a worktree loads as the project's own configuration:
    // settings, hooks, MCP servers and instructions of the agents telar knows, and Neovim's exrc.
    bool projectConfiguration(std::string_view path) noexcept {
      constexpr ds::Array<std::string_view, 6> directories{".claude", ".codex", ".cursor", ".gemini", ".opencode", ".pi"};
      constexpr ds::Array<std::string_view, 10> files{".mcp.json", "AGENTS.md", "CLAUDE.md", "CLAUDE.local.md", "GEMINI.md", "opencode.json", "opencode.jsonc", ".nvim.lua", ".nvimrc", ".exrc"};

      for (std::size_t start = 0; start <= path.size();) {
        const auto end = std::min(path.find('/', start), path.size());
        const auto component = path.substr(start, end - start);

        if (std::ranges::find(directories.view(), component) != directories.view().end()) {
          return true;
        }

        start = end + 1;
      }

      return std::ranges::find(files.view(), baseName(path)) != files.view().end();
    }

    // Keeps an untrusted worktree's project configuration off its disk, so nothing started there
    // loads it: git marks each file skip-worktree, so the review still diffs it from the index,
    // and `marker` lists them, NUL-separated, for `:Telar trust` to check out.
    void keepConfigurationOff(ConcurrentMemory& memory, Git& git, std::string_view root, int marker) {
      const auto listed = git.run({"ls-files", "-z"});

      if (!listed) {
        throw Refusal{"Could not list the pull request's files; nothing was opened."};
      }

      Text paths{memory};

      for (std::size_t start = 0; start < listed->size();) {
        const auto end = std::min(listed->find('\0', start), listed->size());
        const auto path = listed->substr(start, end - start);

        if (!path.empty() && projectConfiguration(path)) {
          paths.append(path);
          paths.append(std::string_view{"\0", 1});
        }

        start = end + 1;
      }

      if (!paths.empty() && !git.apply({"update-index", "--skip-worktree", "-z", "--stdin"}, paths.view())) {
        throw Refusal{"Could not keep the pull request's project configuration off disk; nothing was opened."};
      }

      // Paths come from git's index, which holds no `..` and no file under a symbolic link.
      for (std::size_t start = 0; start < paths.size();) {
        const auto end = paths.view().find('\0', start);
        Text file{memory, root};

        file.append("/");
        file.append(paths.view().substr(start, end - start));
        if (::unlink(file.data()) != 0 && sys::lastError() != ENOENT) {
          throw Refusal{"Could not keep the pull request's project configuration off disk; nothing was opened."};
        }

        start = end + 1;
      }

      const std::span bytes{reinterpret_cast<const std::uint8_t*>(paths.data()), paths.size()}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the paths' bytes, as write takes them

      if (::ftruncate(marker, 0) != 0 || writeDescriptor(marker, bytes) != 0) {
        throw Refusal{"Could not mark the pull request's worktree untrusted; nothing was opened."};
      }
    }

    // `pr:N`: origin's refs/pull/N/head, fetched to refs/telar/pr/N and checked out detached in
    // `<repository>-worktrees/pr-N`, which is untrusted when it is made. `root` is the worktree the
    // review was asked in, and becomes the pull request's; in that worktree nothing is fetched again.
    void pullWorktree(ConcurrentMemory& memory, std::string_view number, Text& root) {
      Git git{memory, root.view(), fetch_time};
      const auto common = git.line({"rev-parse", "--path-format=absolute", "--git-common-dir"});

      if (!common || common->empty()) {
        throw Refusal{"Not in a git repository."};
      }

      Text path{memory, *common};

      if (baseName(path.view()) == ".git") {
        path.assign(path.view().substr(0, path.size() - 5));
      }

      path.append("-worktrees/pr-");
      path.append(number);
      if (path.view() == root.view()) {
        return;
      }

      Text ref{memory, "refs/telar/pr/"};
      Text spec{memory, "+refs/pull/"};

      ref.append(number);
      spec.append(number);
      spec.append("/head:");
      spec.append(ref.view());
      if (!git.run({"fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "--end-of-options", "origin", spec.view()})) {
        throw Refusal{"Could not fetch that pull request from origin."};
      }

      if (::access(path.data(), F_OK) == 0) {
        Git checkout{memory, path.view()};

        if (!checkout.run({"checkout", "--quiet", "--detach", ref.view()})) {
          throw Refusal{"The pull request's worktree has changes of its own; nothing was checked out."};
        }
      } else if (!git.run({"worktree", "add", "--quiet", "--detach", "--", path.view(), ref.view()})) {
        throw Refusal{"Could not make a worktree for that pull request."};
      }

      // Untrusted unless trusted: a worktree with neither marker, made now or before, gets one.
      Git made{memory, path.view()};
      const auto directory = made.line({"rev-parse", "--absolute-git-dir"});

      if (!directory || directory->empty()) {
        throw Refusal{"Could not read the pull request's worktree."};
      }

      Text trusted{memory, *directory};
      Text untrusted{memory, *directory};

      trusted.append(trusted_marker);
      untrusted.append(untrusted_marker);
      if (::access(trusted.data(), F_OK) != 0) {
        const FileDescriptor descriptor{::open(untrusted.data(), O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
        if (!descriptor) {
          throw Refusal{"Could not mark the pull request's worktree untrusted; nothing was opened."};
        }

        keepConfigurationOff(memory, made, path.view(), descriptor.get());
      }

      root.assign(path.view());
    }

    // The worktree of the repository at `directory` whose branch or title is `name`: from what
    // telar made first, then from git's list.
    bool findWorktree(ConcurrentMemory& memory, const ReviewRequest& request, std::string_view name, Text& path, Text& base) {
      for (const auto& worktree : request.worktrees.view()) {
        if (worktree.branch.view() == name || worktree.title.view() == name) {
          path.assign(worktree.path.view());
          base.assign(worktree.base.view());
          return true;
        }
      }

      Git git{memory, request.path.view()};
      const auto listed = git.run({"worktree", "list", "--porcelain", "-z"});
      if (!listed) {
        return false;
      }

      // Records of NUL-ended lines, each worktree's ended by an empty one.
      std::string_view rest = *listed;
      std::string_view current;

      while (!rest.empty()) {
        const auto end = rest.find('\0');
        const auto line = rest.substr(0, end);

        rest = end == std::string_view::npos ? std::string_view{} : rest.substr(end + 1);
        if (line.starts_with("worktree ")) {
          current = line.substr(std::string_view{"worktree "}.size());
        } else if (line.starts_with("branch ")) {
          auto branch = line.substr(std::string_view{"branch "}.size());

          if (branch.starts_with("refs/heads/")) {
            branch.remove_prefix(std::string_view{"refs/heads/"}.size());
          }

          if (branch == name) {
            path.assign(current);
            base.clear();
            return true;
          }
        }
      }

      return false;
    }

  }

  ReviewService::ReviewService(ConcurrentMemory& memory, const char* database, std::string_view program, std::string_view configuration, std::string_view profile, std::string_view data_home)
      : memory_(memory),
        program_(memory),
        configuration_(memory, configuration),
        profile_(memory, profile),
        data_home_(memory, data_home),
        flags_(memory),
        store_(memory, database),
        sessions_(memory),
        panes_(memory),
        sent_(memory),
        snapshots_(memory),
        turns_(memory) {
    program_.assign(program);
  }

  ReviewService::KnownReview::KnownReview(ConcurrentMemory& memory)
      : key(memory),
        root(memory),
        source(memory) {}

  ReviewService::Symbol::Symbol(ConcurrentMemory& memory)
      : name(memory) {}

  ReviewService::ShownReview::ShownReview(ConcurrentMemory& memory)
      : key(memory),
        path(memory),
        toggled(memory),
        symbols(memory) {}

  ReviewService::SentReview::SentReview(ConcurrentMemory& memory)
      : key(memory),
        to(memory),
        hunks(memory) {}

  ReviewService::Flags::Flags(ConcurrentMemory& memory)
      : names(memory) {}

  ReviewService::Snapshot::Snapshot(ConcurrentMemory& memory)
      : root(memory),
        path(memory),
        blob(memory) {}

  std::uint64_t ReviewService::rendered() const noexcept {
    return rendered_;
  }

  void ReviewService::stop() noexcept {
    stopping_.store(true, std::memory_order_relaxed);
  }

  ReviewResult ReviewService::observe(const ReviewRequest& request) noexcept {
    ReviewResult result{memory_};

    result.pane = request.pane;
    result.client = request.client;
    try {
      answer(request, result);
    } catch (const Refusal& refusal) {
      fail(request, result, FailureCode::invalid_request, refusal.message);
    } catch (const RequestError& error) {
      fail(request, result, error.code(), error.what());
    } catch (const std::exception& error) {
      fail(request, result, FailureCode::internal, "The review failed; see the runtime's log.");
    }

    return result;
  }

  void ReviewService::fail(const ReviewRequest& request, ReviewResult& result, FailureCode code, const char* message) {
    if (request.kind == ReviewRequestKind::query || request.kind == ReviewRequestKind::comment) {
      encode(result.reply, RequestFailed{.request_id = request.request_id, .code = code, .message = message});
      return;
    }

    if (request.pane != 0) {
      notify(result, request.pane, message, "warn");
    }
  }

  void ReviewService::answer(const ReviewRequest& request, ReviewResult& result) {
    switch (request.kind) {
    case ReviewRequestKind::editor:
    case ReviewRequestKind::delivered:
      editor(request, result);
      return;
    case ReviewRequestKind::query:
      query(request, result);
      return;
    case ReviewRequestKind::comment:
      comment(request, result);
      return;
    case ReviewRequestKind::finished:
      finished(request, result);
      return;
    case ReviewRequestKind::wrote:
      wrote(request);
      return;
    }
  }

  // --- Sessions.

  void ReviewService::resolve(const ReviewRequest& request, std::string_view directory, std::string_view written, Session& session) {
    auto source_text = written;
    Text root{memory_};

    if (!topLevel(memory_, directory, root)) {
      throw Refusal{"Not in a git repository."};
    }

    // No source: the one last opened in this worktree, or its uncommitted changes.
    Text active{memory_};

    if (source_text.empty()) {
      active.assign(store_.active(root.view()));
      source_text = active.view();
    }

    const auto source = parseReviewSource(source_text);
    if (!source) {
      throw Refusal{"Not a review source: uncommitted, worktree:NAME, A..B or pr:N."};
    }

    session.readonly = source->kind == ReviewSourceKind::range || source->kind == ReviewSourceKind::pull;
    if (source->kind == ReviewSourceKind::pull) {
      pullWorktree(memory_, source->name, root);

      Git git{memory_, root.view()};
      Text base_branch{memory_};
      Text base_commit{memory_};

      if (!defaultBase(git, base_branch, memory_) || !commitOf(git, base_branch.view(), base_commit, memory_)) {
        throw Refusal{"No base branch: neither origin's HEAD, main nor master."};
      }

      const auto merge_base = git.line({"merge-base", "--end-of-options", base_commit.view(), "HEAD"});
      if (!merge_base || merge_base->empty()) {
        throw Refusal{"The pull request shares no commit with the base branch."};
      }

      session.base.assign(*merge_base);
      session.label.assign(source_text);
      session.head_label.assign("pr-");
      session.head_label.append(source->name);
    } else if (source->kind == ReviewSourceKind::worktree) {
      Text base_branch{memory_};

      if (!findWorktree(memory_, request, source->name, root, base_branch)) {
        throw Refusal{"No worktree of this repository has that branch or title."};
      }

      Git git{memory_, root.view()};

      if (base_branch.empty() && !defaultBase(git, base_branch, memory_)) {
        throw Refusal{"No base branch: neither origin's HEAD, main nor master."};
      }

      Text base_commit{memory_};

      if (!commitOf(git, base_branch.view(), base_commit, memory_)) {
        throw Refusal{"The worktree's base branch does not name a commit."};
      }

      const auto merge_base = git.line({"merge-base", "--end-of-options", base_commit.view(), "HEAD"});
      if (!merge_base || merge_base->empty()) {
        throw Refusal{"The worktree shares no commit with its base branch."};
      }

      session.base.assign(*merge_base);
      session.label.assign("worktree:");
      session.label.append(source->name);
      session.head_label.assign(source->name);
    } else {
      Git git{memory_, root.view()};

      if (source->kind == ReviewSourceKind::range) {
        if (!commitOf(git, source->from, session.base, memory_) || !commitOf(git, source->to, session.head, memory_)) {
          throw Refusal{"That range does not name two commits."};
        }

        session.label.assign(source_text);
        session.head_label.assign(std::string_view{session.head.view()}.substr(0, 7));
      } else {
        if (!commitOf(git, "HEAD", session.base, memory_)) {
          session.base.assign(empty_tree);
        }

        session.label.assign("uncommitted");
        session.head_label.assign("working tree");
      }
    }

    session.root.assign(root.view());
    session.source.assign(source->kind == ReviewSourceKind::uncommitted ? std::string_view{"uncommitted"} : source_text);
    session.key.assign(session.source.view());
    session.key.push('@');
    session.key.append(session.root.view());

    Git git{memory_, session.root.view()};

    if (const auto common = git.line({"rev-parse", "--path-format=absolute", "--git-common-dir"})) {
      auto name = std::string_view{*common};

      if (baseName(name) == ".git") {
        name = name.substr(0, name.size() - 5);
      }

      session.repository.assign(baseName(name));
    }

    load(session);
    remember(session);
    evidence(request, session);
  }

  // The last build or test command a pane in the session's worktree ran, and the files of the
  // change set modified after it finished: one stat for each file.
  void ReviewService::evidence(const ReviewRequest& request, Session& session) {
    const ReviewCommand* last = nullptr;

    for (const auto& command : request.commands.view()) {
      if ((last == nullptr || command.finished > last->finished) && inCheckout(memory_, request, session.root.view(), command.directory.view())) {
        last = &command;
      }
    }

    if (last == nullptr) {
      return;
    }

    auto& evidence = session.evidence;
    Text path{memory_};

    evidence.ran = true;
    evidence.exit_code = last->exit_code;
    evidence.finished = last->finished;
    cleanCommand(last->command.view(), evidence.command);
    for (const auto& file : session.set.files()) {
      struct stat status{};

      path.assign(session.root.view());
      path.push('/');
      path.append(session.set.text(file.path));
      if (::stat(path.data(), &status) == 0 && modifiedMs(status) > evidence.finished) {
        ++evidence.changed;
      }
    }
  }

  // Reads what changed: one git diff for every file and hunk, the files git does not track, the
  // files git's attributes fold, and the hunks the index holds.
  void ReviewService::load(Session& session) {
    Git git{memory_, session.root.view()};
    const std::string_view base = session.base.view();
    ds::Option<std::string_view> diff;

    if (session.head.empty()) {
      diff = git.run({"diff", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--end-of-options", base, "--"});
    } else {
      diff = git.run({"diff", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--end-of-options", base, session.head.view(), "--"});
    }

    if (!diff || !session.set.parse(*diff)) {
      throw Refusal{"git could not list what changed."};
    }

    Text paths{memory_};
    Text content{memory_};

    if (session.head.empty()) {
      if (const auto untracked = git.run({"ls-files", "-z", "--others", "--exclude-standard"})) {
        paths.assign(*untracked);
      }

      for (std::string_view rest = paths.view(); !rest.empty();) {
        const auto end = rest.find('\0');
        const auto path = rest.substr(0, end);

        rest = end == std::string_view::npos ? std::string_view{} : rest.substr(end + 1);
        if (path.empty()) {
          continue;
        }

        Text full{memory_};

        full.assign(session.root.view());
        full.push('/');
        full.append(path);
        if (readFile(memory_, full.view(), content)) {
          session.set.addUntracked(path, content.view());
        }
      }
    }

    // What git's attributes mark generated or -diff is listed and folded.
    Text attributes{memory_};
    ds::Vec<std::string_view, ConcurrentMemory> folded{memory_};

    if (!session.set.files().empty()) {
      ds::Vec<std::string_view, ConcurrentMemory> arguments{memory_};

      for (const std::string_view word : {"check-attr", "-z", "linguist-generated", "diff", "--"}) {
        arguments.push(word);
      }

      for (const auto& file : session.set.files()) {
        arguments.push(session.set.text(file.path));
      }

      if (const auto checked = git.run(arguments.view())) {
        attributes.assign(*checked);
      }
    }

    // Records of path, attribute and value.
    for (std::string_view rest = attributes.view(); !rest.empty();) {
      ds::Array<std::string_view, 3> fields{};

      for (auto& field : fields.viewMut()) {
        const auto end = rest.find('\0');

        field = rest.substr(0, end);
        rest = end == std::string_view::npos ? std::string_view{} : rest.substr(end + 1);
      }

      const bool generated = fields[1] == "linguist-generated" && (fields[2] == "set" || fields[2] == "true");
      const bool no_diff = fields[1] == "diff" && fields[2] == "unset";

      if (generated || no_diff) {
        folded.push(fields[0]);
      }
    }

    session.set.classify(folded.view());

    // The hunks the index holds against HEAD, by their ids.
    session.staged.clear();
    if (!session.readonly) {
      ChangeSet cached{memory_};

      if (const auto staged = git.run({"diff", "--cached", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--"}); staged && cached.parse(*staged)) {
        for (const auto& hunk : cached.allHunks()) {
          session.staged.push(hunk.id);
        }
      }
    }

    flag(session);
    session.set.order();
    session.set.findMoves();
    session.viewed.clear();
    store_.viewed(session.key.view(), session.viewed);
    session.order.clear();

    const auto files = session.set.files();

    for (std::uint32_t file = 0; file < files.size(); ++file) {
      for (std::uint32_t hunk = 0; hunk < files[file].hunk_count; ++hunk) {
        session.order.push({.file = file, .hunk = hunk});
      }
    }
  }

  void ReviewService::flag(Session& session) {
    Text source{memory_};

    if (!configuration_.empty() && !readFile(memory_, configuration_.view(), source)) {
      source.clear();
    }

    // shortcut: the key holds config.lua but not the local modules it requires, so a change to
    // one alone shows on the next change of the diff; hash them when flags live in modules.
    auto hash = fnv1a64(source.view());

    hash = fnv1a64(profile_.view(), hash);
    for (const auto& file : session.set.files()) {
      const ds::Array<std::uint32_t, 4> facts{std::to_underlying(file.status), std::to_underlying(file.group), file.old_mode, file.new_mode};

      hash = fnv1a64(session.set.text(file.path), hash);
      hash = fnv1a64(std::string_view{reinterpret_cast<const char*>(facts.data()), sizeof(facts)}, hash); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the facts' bytes, hashed
      for (const auto& hunk : session.set.hunks(file)) {
        hash = fnv1a64(std::string_view{reinterpret_cast<const char*>(&hunk.id), sizeof(hunk.id)}, hash); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the id's bytes, hashed
      }
    }

    auto found = std::ranges::find(flags_.view(), hash, &Flags::hash);

    if (found == flags_.view().end()) {
      Flags made{memory_};
      const auto path = configuration_.view();

      made.hash = hash;
      try {
        flagFiles(memory_, session.set, source.view(), path.substr(0, path.rfind('/') == std::string_view::npos ? 0 : path.rfind('/')), profile_.view(), made.names);
      } catch (const std::exception&) {
        // A flag never keeps a review from opening.
        made.names.clear();
      }

      if (flags_.size() == kept_flags) {
        static_cast<void>(flags_.remove(0));
      }

      flags_.push(std::move(made));
      found = flags_.view().end() - 1;
    }

    std::string_view rest = found->names.view();

    for (std::size_t index = 0; index < session.set.files().size() && !rest.empty(); ++index) {
      const auto end = rest.find('\n');
      const auto names = rest.substr(0, end);

      rest = end == std::string_view::npos ? std::string_view{} : rest.substr(end + 1);
      if (!names.empty()) {
        session.set.flag(index, names, static_cast<std::uint32_t>(std::ranges::count(names, ' ') + 1));
      }
    }
  }

  void ReviewService::remember(const Session& session) {
    for (const auto& known : sessions_.view()) {
      if (known.key.view() == session.key.view()) {
        return;
      }
    }

    KnownReview known{memory_};

    known.key.assign(session.key.view());
    known.root.assign(session.root.view());
    known.source.assign(session.source.view());
    sessions_.push(std::move(known));
  }

  // The session of a key the editor was handed; anything else is refused.
  void ReviewService::reopen(const ReviewRequest& request, std::string_view key, Session& session) {
    for (const auto& known : sessions_.view()) {
      if (known.key.view() == key) {
        Text root{memory_};
        Text source{memory_};

        root.assign(known.root.view());
        source.assign(known.source.view());
        resolve(request, root.view(), source.view(), session);
        return;
      }
    }

    throw Refusal{"That review is closed; open it again with :Telar review."};
  }

  // --- What the editor is sent.

  void ReviewService::notify(ReviewResult& result, std::uint64_t pane, std::string_view message, std::string_view level) {
    JsonWriter json{memory_};

    json.open().field("kind", "notify").field("message", message).field("level", level).close();
    pushEditor(result, pane, json.view());
  }

  std::uint32_t ReviewService::pendingOf(std::string_view key) {
    std::uint32_t pending = 0;

    for (const auto& comment : store_.comments(key)) {
      pending += comment.state == ReviewCommentState::pending && comment.author_kind == ReviewAuthor::you ? 1U : 0U;
    }

    return pending;
  }

  void ReviewService::sendOpen(const Session& session, std::uint64_t pane, std::string_view wanted, ReviewResult& result) {
    JsonWriter json{memory_};
    const auto files = session.set.files();
    // Where to open: the file asked for, else the first unseen hunk, else the first file.
    std::string_view path = files.empty() ? std::string_view{} : session.set.text(files[0].path);
    std::uint32_t line = 0;

    for (const auto place : session.order.view()) {
      const auto& hunk = session.set.hunks(files[place.file])[place.hunk];

      if (!session.isViewed(hunk.id)) {
        path = session.set.text(files[place.file].path);
        line = hunk.new_count == 0 ? std::max<std::uint32_t>(hunk.new_start, 1) : hunk.new_start;
        break;
      }
    }

    if (!wanted.empty() && session.set.find(wanted) != nullptr) {
      path = wanted;
      line = 0;
    }

    json.open().field("kind", "open").field("key", session.key.view()).field("source", session.source.view()).field("label", session.label.view());
    json.field("root", session.root.view()).flag("readonly", session.readonly).field("base", session.base.view());
    json.key("files").openArray();
    for (const auto& file : files) {
      std::uint32_t viewed = 0;

      for (const auto& hunk : session.set.hunks(file)) {
        viewed += session.isViewed(hunk.id) ? 1U : 0U;
      }

      json.open().field("path", session.set.text(file.path)).field("group", groupName(file.group)).field("status", statusName(file.status));
      json.field("added", file.added).field("removed", file.removed).flag("binary", file.binary).flag("folded", file.folded).flag("too_large", file.too_large);
      json.field("hunks", file.hunk_count).field("viewed", viewed).close();
    }

    json.closeArray();
    json.field("hunks", session.order.size()).field("viewed", session.viewedCount());
    if (!path.empty()) {
      json.field("path", path);
    }

    if (line != 0) {
      json.field("line", line);
    }

    json.key("summary").open().field("hunks", session.order.size()).field("viewed", session.viewedCount()).field("pending", pendingOf(session.key.view()));
    appendEvidence(json, session.evidence);
    json.close();
    json.close();
    pushEditor(result, pane, json.view());
    store_.setActive(session.root.view(), session.source.view());
    // A review lens on the worktree lists the source opened now.
    result.changed.assign(session.root.view());
    showing(pane, session.key.view(), path);
  }

  // Everything the editor places for one file, and the cards of its hunks and threads.
  void ReviewService::sendFile(const Session& session, std::uint64_t pane, std::string_view path, std::uint64_t now, ReviewResult& result) {
    const auto* file = session.set.find(path);
    if (file == nullptr) {
      return;
    }

    Text content{memory_};
    Text full{memory_};

    full.assign(session.root.view());
    full.push('/');
    full.append(path);
    if (!readFile(memory_, full.view(), content)) {
      content.clear();
    }

    JsonWriter json{memory_};
    ds::Vec<ReviewRun, ConcurrentMemory> runs{memory_};
    ds::Vec<ReviewWord, ConcurrentMemory> words{memory_};

    ds::Vec<std::uint32_t, ConcurrentMemory> turns{memory_};
    const bool tracked = turnsOf(session, *file, content.view(), turns);
    Text author{memory_};

    json.open().field("kind", "file").field("key", session.key.view()).field("path", path);
    json.key("hunks").openArray();
    const auto hunks = session.set.hunks(*file);

    for (std::size_t place = 0; place < hunks.size(); ++place) {
      const auto& hunk = hunks[place];
      const auto lines = session.set.lines(hunk);
      const auto index = session.indexOf(hunk.id);
      const auto turn = tracked ? turns[place] : 0;
      Text id{memory_};

      appendId(id, hunk.id);
      json.open().field("id", id.view()).field("index", index).field("old_start", hunk.old_start).field("old_count", hunk.old_count);
      json.field("new_start", hunk.new_start).field("new_count", hunk.new_count).flag("viewed", session.isViewed(hunk.id)).flag("staged", session.isStaged(hunk.id));
      if (turn != 0) {
        json.field("turn", turn);
      }

      json.key("lines").openArray();
      for (const auto& line : lines) {
        constexpr ds::Array<std::string_view, 3> marks{" ", "-", "+"};

        json.openArray().string(marks[std::to_underlying(line.kind)]).string(session.set.text(line.text)).closeArray();
      }

      json.closeArray();
      if (hunk.whitespace) {
        json.flag("whitespace", true);
      }

      if (const auto moves = session.set.moves(hunk); !moves.empty()) {
        json.key("moves").openArray();
        for (const auto& move : moves) {
          json.open().field("first", move.first_line).field("count", move.line_count).flag("removed", move.removed).field("path", session.set.text(move.path)).field("line", move.line).close();
        }

        json.closeArray();
      }

      words.clear();
      runsOf(lines, hunk.new_start, runs);
      for (const auto& run : runs.view()) {
        wordsOf(session.set, lines, run, words);
      }

      json.key("words").openArray();
      for (const auto& word : words.view()) {
        json.openArray().number(word.line).number(word.from).number(word.to).closeArray();
      }

      json.closeArray().close();
      authorOf(tracked, turn, author);
      hunkCard(session, pane, hunk, index, author.view(), result);
    }

    json.closeArray();
    json.key("comments").openArray();

    const auto pending = pendingOf(session.key.view());
    const auto comments = store_.comments(session.key.view());
    Text suggestion{memory_};
    Text anchored{memory_};

    // A thread shows as its root does.
    const auto flagsOf = [&](const StoredComment& comment) {
      for (const auto& root : comments) {
        if (root.id == (comment.parent == 0 ? comment.id : comment.parent)) {
          return threadFlags(pane, root, shownState(root, content.view()));
        }
      }

      return Byte{};
    };

    for (const auto& comment : comments) {
      if (comment.path != path) {
        continue;
      }

      const auto state = shownState(comment, content.view());
      const auto thread = flagsOf(comment);
      Text id{memory_};

      appendNumber(id, comment.id);
      json.open().field("id", id.view());
      if (comment.parent != 0) {
        Text parent{memory_};

        appendNumber(parent, comment.parent);
        json.field("parent", parent.view());
      }

      json.field("from", comment.from).field("to", comment.to).field("author", comment.author).field("state", stateName(state));
      if (!comment.sent_to.empty()) {
        json.field("to_label", comment.sent_to);
      }

      const auto rows = (thread & NvimCard::collapsed) != 0 ? 1 : threadRows(comments, comment);

      json.field("source", comment.source).field("rows", comment.parent == 0 ? rows : 0);
      // `<leader>rp` puts `suggestion` in place of `anchored`, while the buffer still holds those.
      if (factsOf(memory_, comment.document, suggestion).suggests && comment.from != 0) {
        appendLines(json, "suggestion", suggestion.view(), true);
        if (anchoredLines(content.view(), comment, anchored)) {
          appendLines(json, "anchored", anchored.view(), false);
        }
      }

      json.close();
    }

    json.closeArray();
    json.key("summary").open().field("hunks", session.order.size()).field("viewed", session.viewedCount()).field("pending", pending);
    appendEvidence(json, session.evidence);
    json.close();
    json.close();
    pushEditor(result, pane, json.view());
    for (const auto& comment : comments) {
      if (comment.path == path) {
        commentCard(session, comments, comment, shownState(comment, content.view()), flagsOf(comment), content.view(), pane, now, result);
      }
    }

    showing(pane, session.key.view(), path);
  }

  // The rows a thread is first given: a header, its source's lines wrapped at the card's width
  // and an action row, for its first comment and each reply.
  std::uint32_t ReviewService::threadRows(std::span<const StoredComment> comments, const StoredComment& root) {
    const auto rowsOf = [](std::string_view source) {
      std::uint32_t rows = 1;

      for (std::string_view rest = source; !rest.empty();) {
        const auto end = rest.find('\n');
        const auto line = rest.substr(0, end);

        rows += static_cast<std::uint32_t>(std::max<std::size_t>(1, (line.size() + card_columns - 1) / card_columns));
        rest = end == std::string_view::npos ? std::string_view{} : rest.substr(end + 1);
      }

      return rows;
    };

    std::uint32_t rows = rowsOf(root.source) + 1;

    for (const auto& reply : comments) {
      if (reply.parent == root.id) {
        rows += rowsOf(reply.source);
      }
    }

    return std::min(rows, card_rows_cap);
  }

  ReviewCommentState ReviewService::shownState(const StoredComment& comment, std::string_view content) noexcept {
    const bool changed = !content.empty() && comment.anchor_hash != 0 && linesHash(content, comment.from, comment.to) != comment.anchor_hash;
    const bool open = comment.state == ReviewCommentState::pending || comment.state == ReviewCommentState::sent || comment.state == ReviewCommentState::draft;

    return changed && open ? ReviewCommentState::outdated : comment.state;
  }

  std::string_view ReviewService::stateName(ReviewCommentState state) noexcept {
    constexpr ds::Array<std::string_view, 7> names{"pending", "sent", "draft", "accepted", "dismissed", "outdated", "applied"};

    return names[std::to_underlying(state)];
  }

  void ReviewService::pushCard(std::uint64_t pane, const NvimCard& card, ReviewResult& result) const {
    const auto start = result.cards.size();

    result.cards.resize(start + Codec::encodedSize(card));
    static_cast<void>(Codec::encode(card, result.cards.viewMut().subspan(start)));
    result.card_ends.push(static_cast<std::uint32_t>(result.cards.size()));
    result.card_panes.push(pane);
  }

  void ReviewService::hunkCard(const Session& session, std::uint64_t pane, const ReviewHunk& hunk, std::uint32_t index, std::string_view author, ReviewResult& result) const {
    if (pane == 0 || index == 0) {
      return;
    }

    Text anchor{memory_};
    Text detail{memory_};
    const bool viewed = session.isViewed(hunk.id);
    const bool staged = session.isStaged(hunk.id);

    anchor.append("@@ -");
    appendNumber(anchor, hunk.old_start);
    anchor.push(',');
    appendNumber(anchor, hunk.old_count);
    anchor.append(" +");
    appendNumber(anchor, hunk.new_start);
    anchor.push(',');
    appendNumber(anchor, hunk.new_count);
    anchor.append(" @@");
    for (const auto& shown : panes_.view()) {
      for (const auto& symbol : shown.pane == pane ? shown.symbols.view() : std::span<const Symbol>{}) {
        if (symbol.hunk == hunk.id) {
          anchor.push(' ');
          anchor.append(symbol.name.view());
        }
      }
    }

    detail.append("hunk ");
    appendNumber(detail, index);
    detail.append(" of ");
    appendNumber(detail, session.order.size());
    if (hunk.whitespace) {
      detail.append(" · whitespace only");
    }

    // The first of its moves, by the file's name alone when its path does not fit.
    if (const auto moves = session.set.moves(hunk); !moves.empty()) {
      const auto path = session.set.text(moves[0].path);
      Text moved{memory_};

      for (const auto named : {path, baseName(path)}) {
        moved.assign(moves[0].removed ? std::string_view{" · moved to "} : std::string_view{" · moved from "});
        moved.append(named);
        moved.push(':');
        appendNumber(moved, moves[0].line);
        if (detail.size() + moved.size() <= ReviewWireLimits::chip_bytes) {
          detail.append(moved.view());
          break;
        }
      }
    }

    const Byte flags = static_cast<Byte>((viewed ? NvimCard::viewed : 0) | (staged ? NvimCard::staged : 0));

    pushCard(
        pane,
        NvimCard{
            .pane_id = pane,
            .kind = ReviewSlotKind::hunk,
            .id = index,
            .author_kind = ReviewAuthor::you,
            .author = author,
            .state = viewed ? std::string_view{"✓ viewed"} : std::string_view{"not viewed"},
            .anchor = anchor.view(),
            .detail = detail.view(),
            .flags = flags,
            .actions = static_cast<std::uint16_t>(1U << std::to_underlying(ReviewAction::toggle_viewed)),
        },
        result
    );
  }

  void ReviewService::commentCard(const Session& session, std::span<const StoredComment> comments, const StoredComment& comment, ReviewCommentState state, Byte thread, std::string_view content, std::uint64_t pane, std::uint64_t now, ReviewResult& result) const {
    if (pane == 0) {
      return;
    }

    Text suggestion{memory_};
    Text anchored{memory_};
    Text removed{memory_};
    const auto facts = factsOf(memory_, comment.document, suggestion);
    const bool suggests = facts.suggests && comment.from != 0;

    // The removed side is only shown: as a comment's source, it is UTF-8 without control bytes.
    if (suggests && anchoredLines(content, comment, anchored)) {
      static_cast<void>(cleanSource(anchored.view(), removed));
    }

    Text label{memory_};
    Text anchor{memory_};
    Text age{memory_};
    ds::Vec<std::uint8_t, ConcurrentMemory> document{memory_};
    std::uint16_t replies = 0;

    for (const auto& reply : comments) {
      replies += reply.parent == comment.id ? 1 : 0;
    }

    label.assign(stateName(state));
    if (state == ReviewCommentState::sent && !comment.sent_to.empty()) {
      label.assign("sent to ");
      label.append(comment.sent_to);
    }

    if (comment.author_kind == ReviewAuthor::reviewer && state == ReviewCommentState::pending) {
      label.assign("local");
    }

    anchor.append(comment.from == comment.to ? "line " : "lines ");
    appendNumber(anchor, comment.from);
    if (comment.from != comment.to) {
      anchor.append("–");
      appendNumber(anchor, comment.to);
    }

    const auto elapsed = now > comment.created_at ? (now - comment.created_at) / 1000 : 0;
    constexpr std::uint64_t minute = 60;
    constexpr std::uint64_t hour = 60 * minute;
    constexpr std::uint64_t day = 24 * hour;

    if (elapsed < minute) {
      age.assign("now");
    } else {
      const auto [amount, unit] = elapsed < hour ? std::pair{elapsed / minute, 'm'} : elapsed < day ? std::pair{elapsed / hour, 'h'} : std::pair{elapsed / day, 'd'};

      appendNumber(age, amount);
      age.push(unit);
    }

    Byte flags = thread;

    document.resize(ReviewWireLimits::document_bytes);

    const auto decoded = comment.document.empty() ? ds::none : base64::decode(comment.document, document.viewMut());

    if (decoded) {
      document.truncate(*decoded);
    } else {
      document.clear();
      document.extend(std::span{reinterpret_cast<const std::uint8_t*>(comment.source.data()), comment.source.size()}); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the source's bytes go as they are
      flags |= NvimCard::plain;
    }

    const bool mine = comment.author_kind == ReviewAuthor::you && state == ReviewCommentState::pending;
    const bool draft = state == ReviewCommentState::draft;
    std::uint16_t actions = static_cast<std::uint16_t>(1U << std::to_underlying(ReviewAction::open));

    const auto offer = [&](ReviewAction action) {
      actions |= static_cast<std::uint16_t>(1U << std::to_underlying(action));
    };

    if (comment.parent == 0) {
      offer(ReviewAction::reply);
      offer(ReviewAction::expand);
    }

    if (mine) {
      offer(ReviewAction::edit);
      offer(ReviewAction::remove);
    }

    if (draft) {
      offer(ReviewAction::accept);
      offer(ReviewAction::dismiss);
    }

    if (suggests && !session.readonly && state != ReviewCommentState::applied) {
      offer(ReviewAction::apply);
    }

    // The file's extension names the language its suggestion is coloured in, when it names one.
    const auto extension = comment.path.substr(comment.path.find_last_of("./") + 1);

    pushCard(
        pane,
        NvimCard{
            .pane_id = pane,
            .kind = ReviewSlotKind::card,
            .id = comment.parent == 0 ? comment.id : comment.parent,
            .comment = comment.id,
            .parent = comment.parent,
            .author_kind = comment.author_kind,
            .author = comment.author,
            .state = label.view(),
            .anchor = anchor.view(),
            .detail = age.view(),
            .flags = flags,
            .actions = actions,
            .replies = replies,
            .severity = facts.severity,
            .removed = removed.view(),
            .language = render::highlight::language(extension) == nullptr ? std::string_view{} : extension,
            .document = std::span<const Byte>{document.view()},
        },
        result
    );
  }

  void ReviewService::withdrawCard(std::uint64_t pane, std::uint64_t id, std::uint64_t comment, ReviewResult& result) const {
    if (pane == 0) {
      return;
    }

    pushCard(pane, NvimCard{.pane_id = pane, .kind = ReviewSlotKind::card, .id = id, .comment = comment, .flags = NvimCard::withdrawn}, result);
  }

  void ReviewService::showing(std::uint64_t pane, std::string_view key, std::string_view path) {
    if (pane == 0) {
      return;
    }

    for (auto& shown : panes_.viewMut()) {
      if (shown.pane == pane) {
        shown.key.assign(key);
        shown.path.assign(path);
        return;
      }
    }

    ShownReview shown{memory_};

    shown.pane = pane;
    shown.key.assign(key);
    shown.path.assign(path);
    panes_.push(std::move(shown));
  }

  ReviewService::ShownReview* ReviewService::shownIn(std::uint64_t pane) noexcept {
    for (auto& shown : panes_.viewMut()) {
      if (shown.pane == pane) {
        return &shown;
      }
    }

    return nullptr;
  }

  Byte ReviewService::threadFlags(std::uint64_t pane, const StoredComment& root, ReviewCommentState state) const noexcept {
    bool collapsed = state == ReviewCommentState::dismissed || state == ReviewCommentState::outdated;
    Byte flags = 0;

    for (const auto& shown : panes_.view()) {
      if (shown.pane == pane) {
        collapsed = collapsed != std::ranges::contains(shown.toggled.view(), root.id);
        flags = shown.open == root.id ? NvimCard::open : Byte{};
      }
    }

    return static_cast<Byte>(flags | (collapsed ? NvimCard::collapsed : 0));
  }

  // The cards of one thread of the file pane `pane` shows, with `extra` flags.
  void ReviewService::threadCards(const Session& session, std::uint64_t pane, std::uint64_t root, Byte extra, std::uint64_t now, ReviewResult& result) {
    Text full{memory_};
    Text content{memory_};

    if (root == 0) {
      return;
    }

    const auto comments = store_.comments(session.key.view());
    const auto found = std::ranges::find_if(comments, [&](const StoredComment& comment) {
      return comment.id == root;
    });

    if (found == comments.end()) {
      return;
    }

    const auto* first = &*found;

    full.assign(session.root.view());
    full.push('/');
    full.append(first->path);
    static_cast<void>(readFile(memory_, full.view(), content));

    const auto flags = static_cast<Byte>(threadFlags(pane, *first, shownState(*first, content.view())) | extra);

    for (const auto& comment : comments) {
      if (comment.id == root || comment.parent == root) {
        commentCard(session, comments, comment, shownState(comment, content.view()), flags, content.view(), pane, now, result);
      }
    }
  }

  // The file every pane that shows review `key` is on, placed again.
  void ReviewService::refreshPanes(const Session& session, std::uint64_t now, ReviewResult& result) {
    Text path{memory_};

    for (std::size_t index = 0; index < panes_.size(); ++index) {
      if (panes_[index].key.view() != session.key.view()) {
        continue;
      }

      const auto pane = panes_[index].pane;

      path.assign(panes_[index].path.view());
      sendFile(session, pane, path.view(), now, result);
    }

    result.changed.assign(session.root.view());
  }

  // --- Rendering a comment.

  // The comment's Markdown rendered by `telar render`, in base64 as it prints it, into
  // `document`; empty when the child failed, took too long, or wrote what does not decode.
  void ReviewService::render(std::string_view source, Text& document) {
    document.clear();
    if (program_.empty()) {
      return;
    }

    try {
      const ds::Array<std::string_view, 7> words{program_.view(), "render", "markdown", "--format", "native", "--width", "80"};
      ds::Array<std::string_view, 8> arguments{};

      std::ranges::copy(words.view(), arguments.viewMut().begin());
      arguments.atMut(7) = "-";

      Command<ConcurrentMemory> command{memory_, Launch{.cwd = "/", .arguments = arguments.view()}, CommandPurpose::administration};
      CommandOutput<ConcurrentMemory> output{memory_, render::max_sequence_body + 64};
      const ds::Array<std::string_view, 1> input{source};

      if (output.runWithInput(command, Clock::now() + render_time, input.view()) != 0) {
        return;
      }

      constexpr std::string_view begin = "\x1b]";
      const auto text = output.text();
      const auto start = text.find(begin);

      if (start == std::string_view::npos) {
        return;
      }

      auto body = text.substr(start + begin.size());
      if (!body.starts_with(render::sequence_begin)) {
        return;
      }

      body.remove_prefix(render::sequence_begin.size());

      const auto end = body.find("\x1b\\");
      if (end == std::string_view::npos) {
        return;
      }

      body = body.substr(0, end);

      ds::Vec<std::uint8_t, ConcurrentMemory> bytes{memory_};

      bytes.resize(ReviewWireLimits::document_bytes);

      const auto decoded = base64::decode(body, bytes.viewMut());
      if (!decoded) {
        return;
      }

      render::Document<Memory> checked{memory_};

      if (render::decode(bytes.view().first(*decoded), checked) != render::DecodeError::none) {
        return;
      }

      document.assign(body);
      ++rendered_;
    } catch (const std::exception&) {
      document.clear();
    }
  }

  // --- The editor's requests.

  void ReviewService::editor(const ReviewRequest& request, ReviewResult& result) {
    const auto parsed = JsonValue::parse(request.text.view());
    Text op{memory_};
    Text key{memory_};
    Text path{memory_};

    if (!readText(parsed, "op", op)) {
      throw Refusal{"The review was asked something it does not know."};
    }

    readText(parsed, "key", key);
    readText(parsed, "path", path);

    Session session{memory_};
    const auto now = request.now;

    if (op.view() == "open") {
      Text source{memory_};
      Text cwd{memory_};

      readText(parsed, "source", source);
      readText(parsed, "cwd", cwd);
      resolve(request, cwd.empty() ? request.path.view() : cwd.view(), source.view(), session);
      if (session.set.files().empty()) {
        notify(result, request.pane, "Nothing changed: there is nothing to review.", "info");
        return;
      }

      sendOpen(session, request.pane, path.view(), result);
      result.changed.assign(session.root.view());
      return;
    }

    reopen(request, key.view(), session);

    if (op.view() == "file") {
      sendFile(session, request.pane, path.view(), now, result);
      return;
    }

    if (op.view() == "viewed") {
      const auto id = readNumber(parsed, "id", true);

      if (id && session.indexOf(*id) != 0) {
        store_.markViewed(session.key.view(), *id, readFlag(parsed, "viewed"));
        session.viewed.clear();
        store_.viewed(session.key.view(), session.viewed);
      }

      refreshPanes(session, now, result);
      return;
    }

    if (op.view() == "stage") {
      stage(session, parsed, request, result);
      return;
    }

    if (op.view() == "comment") {
      addComment(session, parsed, request, result);
      return;
    }

    if (op.view() == "delete" || op.view() == "accept" || op.view() == "dismiss") {
      const auto id = readNumber(parsed, "id");
      if (!id || !owns(session, *id)) {
        throw Refusal{"No such comment in this review."};
      }

      if (op.view() == "delete") {
        Text shown_path{memory_};
        std::uint64_t parent = 0;

        for (const auto& comment : store_.comments(session.key.view())) {
          if (comment.id == *id) {
            shown_path.assign(comment.path);
            parent = comment.parent;
          }
        }

        store_.remove(*id);
        for (std::size_t index = 0; index < panes_.size(); ++index) {
          const auto pane = panes_[index].pane;

          if (panes_[index].key.view() == session.key.view()) {
            withdrawCard(pane, parent == 0 ? *id : parent, *id, result);
          }
        }
      } else {
        store_.setState(*id, op.view() == "accept" ? ReviewCommentState::pending : ReviewCommentState::dismissed, {});
      }

      refreshPanes(session, now, result);
      return;
    }

    // The editor put a suggestion in the buffer.
    if (op.view() == "applied") {
      const auto id = readNumber(parsed, "id");
      Text suggestion{memory_};
      Text sent_to{memory_};
      bool suggests = false;

      for (const auto& comment : store_.comments(session.key.view())) {
        if (id && comment.id == *id) {
          suggests = factsOf(memory_, comment.document, suggestion).suggests && comment.from != 0;
          sent_to.assign(comment.sent_to);
        }
      }

      if (session.readonly || !suggests) {
        throw Refusal{"No suggestion of this review has that id."};
      }

      store_.setState(*id, ReviewCommentState::applied, sent_to.view());
      refreshPanes(session, now, result);
      return;
    }

    if (op.view() == "fix" || op.view() == "review_agent") {
      pickAgent(session, parsed, op.view(), request, result);
      return;
    }

    if (op.view() == "send" || op.view() == "new_agent" || op.view() == "new_reviewer") {
      deliver(session, parsed, op.view(), request, result);
      return;
    }

    if (op.view() == "delivered") {
      delivered(session, parsed, request, result);
      return;
    }

    // The editor's tree-sitter named the symbol each hunk of the file is in: the headers say it.
    if (op.view() == "symbols") {
      auto* shown = shownIn(request.pane);
      const auto* file = session.set.find(path.view());
      const auto symbols = parsed.field("symbols");

      if (shown == nullptr || file == nullptr || !symbols) {
        return;
      }

      const auto hunks = session.set.hunks(*file);
      auto& kept = shown->symbols;

      // The file's symbols replace the ones it had; the oldest of other files go past the cap.
      for (std::size_t index = kept.size(); index-- > 0;) {
        if (std::ranges::find(hunks, kept[index].hunk, &ReviewHunk::id) != hunks.end()) {
          static_cast<void>(kept.remove(index));
        }
      }

      symbols->eachMember([&](const JsonValue& key, const JsonValue& value) {
        const auto quoted = key.encoded();
        const auto hunk = quoted.size() > 2 ? parseExact<std::uint64_t>(quoted.substr(1, quoted.size() - 2), 16) : ds::none;
        Symbol symbol{memory_};

        if (hunk && value.encoded().starts_with('"')) {
          value.string(symbol.name);
          if (!symbol.name.empty() && symbol.name.size() <= symbol_bytes && inspectUtf8(symbol.name.view()) == Utf8Validation::valid && !std::ranges::any_of(symbol.name.view(), [](char byte) { return static_cast<unsigned char>(byte) < 0x20 || byte == 0x7f; })) {
            symbol.hunk = *hunk;
            kept.push(std::move(symbol));
          }
        }
      });

      while (kept.size() > most_symbols) {
        static_cast<void>(kept.remove(0));
      }

      Text content{memory_};
      Text full{memory_};
      ds::Vec<std::uint32_t, ConcurrentMemory> turns{memory_};
      Text author{memory_};

      full.assign(session.root.view());
      full.push('/');
      full.append(path.view());

      const bool tracked = readFile(memory_, full.view(), content) && turnsOf(session, *file, content.view(), turns);

      for (std::size_t place = 0; place < hunks.size(); ++place) {
        authorOf(tracked, tracked ? turns[place] : 0, author);
        hunkCard(session, request.pane, hunks[place], session.indexOf(hunks[place].id), author.view(), result);
      }

      return;
    }

    if (op.view() == "open_thread" || op.view() == "expand" || op.view() == "show_all") {
      const auto id = readNumber(parsed, "id");
      auto* shown = shownIn(request.pane);

      if (!id || shown == nullptr || !owns(session, *id)) {
        throw Refusal{"No such comment in this review."};
      }

      if (op.view() == "open_thread") {
        const auto closed = shown->open;

        shown->open = *id;
        if (closed != *id) {
          threadCards(session, request.pane, closed, 0, now, result);
        }

        threadCards(session, request.pane, *id, 0, now, result);
      } else if (op.view() == "expand") {
        auto& toggled = shown->toggled;
        const auto found = static_cast<std::size_t>(std::ranges::find(toggled.view(), *id) - toggled.view().begin());

        if (found < toggled.size()) {
          toggled.atMut(found) = toggled.back();
          static_cast<void>(toggled.pop());
        } else {
          toggled.push(*id);
        }

        path.assign(shown->path.view());
        sendFile(session, request.pane, path.view(), now, result);
      } else {
        threadCards(session, request.pane, *id, NvimCard::show, now, result);
      }

      return;
    }

    throw Refusal{"The review was asked something it does not know."};
  }

  bool ReviewService::owns(const Session& session, std::uint64_t id) {
    for (const auto& comment : store_.comments(session.key.view())) {
      if (comment.id == id) {
        return true;
      }
    }

    return false;
  }

  // Stages or unstages one hunk: the patch is the runtime's own, from git's diff of the index,
  // never the editor's text, and is applied only while the hunk is still what was reviewed.
  void ReviewService::stage(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    if (session.readonly) {
      throw Refusal{"This review is of a range: it is read-only."};
    }

    const auto id = readNumber(parsed, "id", true);
    const bool unstage = readFlag(parsed, "unstage");
    Text path{memory_};

    readText(parsed, "path", path);
    if (!id || session.set.find(path.view()) == nullptr) {
      throw Refusal{"Not on a hunk. ]c goes to the next one."};
    }

    Git git{memory_, session.root.view()};
    ChangeSet current{memory_};
    ds::Option<std::string_view> diff;

    if (unstage) {
      diff = git.run({"diff", "--cached", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "--", path.view()});
    } else {
      diff = git.run({"diff", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "--", path.view()});
    }

    // A file git does not track yet is staged whole, from its own lines.
    const auto* untracked = unstage ? nullptr : session.set.find(path.view());
    const ReviewHunk* found = nullptr;
    const ReviewFile* file = nullptr;

    if (diff && current.parse(*diff)) {
      for (const auto& candidate : current.files()) {
        for (const auto& hunk : current.hunks(candidate)) {
          if (hunk.id == *id) {
            found = &hunk;
            file = &candidate;
          }
        }
      }
    }

    ds::String<ConcurrentMemory> patch{memory_};

    if (found != nullptr && file != nullptr) {
      patchOf(current, *file, *found, patch);
    } else if (untracked != nullptr && untracked->status == ReviewStatus::added && session.set.hunks(*untracked).size() == 1 && session.set.hunks(*untracked)[0].id == *id && !session.isStaged(*id)) {
      patchOf(session.set, *untracked, session.set.hunks(*untracked)[0], patch);
    } else {
      throw Refusal{unstage ? "That hunk is not staged as it is now; it was not unstaged." : "Hunk changed since; it was not staged."};
    }

    const bool applied = unstage ? git.apply({"apply", "--cached", "--unidiff-zero", "-R", "-"}, patch.view()) : git.apply({"apply", "--cached", "--unidiff-zero", "-"}, patch.view());
    if (!applied) {
      throw Refusal{"git could not apply that hunk to the index."};
    }

    load(session);
    refreshPanes(session, request.now, result);
    notify(result, request.pane, unstage ? "Unstaged." : "Staged.", "info");
  }

  void ReviewService::addComment(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    Text path{memory_};
    Text raw{memory_};
    Text source{memory_};
    Text document{memory_};
    Text content{memory_};
    Text full{memory_};

    readText(parsed, "path", path);
    readText(parsed, "source", raw);
    if (raw.size() > ReviewWireLimits::comment_bytes) {
      throw Refusal{"A comment holds at most 16 KiB; it was not saved."};
    }

    if (!cleanSource(raw.view(), source)) {
      throw Refusal{"An empty comment, or one that is not UTF-8, is not saved."};
    }

    if (session.set.find(path.view()) == nullptr) {
      throw Refusal{"That file is not in this review."};
    }

    const auto edit = readNumber(parsed, "edit");

    render(source.view(), document);
    if (edit) {
      if (!owns(session, *edit)) {
        throw Refusal{"No such comment in this review."};
      }

      store_.edit(*edit, source.view(), document.view());
      refreshPanes(session, request.now, result);
      return;
    }

    auto from = static_cast<std::uint32_t>(readNumber(parsed, "from").valueOr(0));
    auto to = static_cast<std::uint32_t>(readNumber(parsed, "to").valueOr(from));
    const auto parent = readNumber(parsed, "parent").valueOr(0);

    full.assign(session.root.view());
    full.push('/');
    full.append(path.view());
    static_cast<void>(readFile(memory_, full.view(), content));
    if (parent != 0) {
      bool known = false;

      for (const auto& comment : store_.comments(session.key.view())) {
        if (comment.id == parent && comment.parent == 0) {
          from = comment.from;
          to = comment.to;
          known = true;
        }
      }

      if (!known) {
        throw Refusal{"No such thread in this review."};
      }
    }

    if (from == 0 || to < from) {
      throw Refusal{"A comment is on a line of the file."};
    }

    store_.add(
        session.key.view(),
        StoredComment{
            .parent = parent,
            .path = path.view(),
            .from = from,
            .to = to,
            .author_kind = ReviewAuthor::you,
            .author = "you",
            .state = ReviewCommentState::pending,
            .created_at = request.now,
            .source = source.view(),
            .document = document.view(),
            .anchor_hash = linesHash(content.view(), from, to),
        }
    );
    refreshPanes(session, request.now, result);
  }

  // The agents a review can send to: those working in its worktree. For a review of a main
  // checkout, those inside it and not inside one of its linked worktrees.
  void ReviewService::pickAgent(Session& session, const JsonValue& parsed, std::string_view op, const ReviewRequest& request, ReviewResult& result) {
    std::uint32_t pending = 0;

    for (const auto& comment : store_.comments(session.key.view())) {
      pending += comment.state == ReviewCommentState::pending && comment.author_kind == ReviewAuthor::you ? 1U : 0U;
    }

    const auto ask = parsed.field("ask");
    const bool asking = ask && ask->encoded().starts_with('{');

    if (op == "fix" && !asking && pending == 0) {
      notify(result, request.pane, "No pending comments. <leader>rc writes one.", "info");
      return;
    }

    // A fresh session judges a change more fairly than its author, and one of another provider more
    // fairly still. A pull request's reviewer is only one of these: a running agent has a shell.
    const bool reviewing = op == "review_agent";
    const bool restricted = reviewing && untrusted(session.source.view());
    ds::Vec<NewReviewer, ConcurrentMemory> fresh{memory_};
    Text root{memory_};

    realDirectory(session.root.view(), root);

    // Who wrote the change, as far as telar saw: an agent a turn of which kept a snapshot in the
    // worktree, or one working in it.
    const auto wrote = [&](std::string_view provider) {
      return std::ranges::any_of(request.agents.view(), [&](const ReviewAgent& agent) {
        const auto turn = [&](const Snapshot& snapshot) {
          return snapshot.pane == agent.pane && snapshot.generation == agent.generation && snapshot.root.view() == root.view();
        };

        return agent.provider.view() == provider && (std::ranges::any_of(snapshots_.view(), turn) || inCheckout(memory_, request, session.root.view(), agent.directory.view()));
      });
    };

    for (const bool by_author : {false, true}) {
      for (const auto& reviewer : new_reviewers.view()) {
        if (reviewing && wrote(reviewer.provider) == by_author && installed(memory_, reviewer.provider)) {
          fresh.push(reviewer);
        }
      }
    }

    if (restricted && fresh.empty()) {
      notify(result, request.pane, "A pull request is reviewed only by a new reviewer with no shell, which telar starts with Claude Code or Pi: neither is on PATH.", "warn");
      return;
    }

    JsonWriter json{memory_};
    Text title{memory_};
    std::uint32_t left_out = 0;

    if (asking) {
      title.assign("Ask about lines with…");
    } else if (op == "fix") {
      title.assign("Fix ");
      appendNumber(title, pending);
      title.append(pending == 1 ? " comment with…" : " comments with…");
    } else {
      title.assign("Review with…");
    }

    json.open().field("kind", "agents").field("key", session.key.view()).field("title", title.view()).field("purpose", asking ? std::string_view{"ask"} : op == "fix" ? std::string_view{"fix"} : std::string_view{"review"});
    if (asking) {
      Text ask_text{memory_};

      ask_text.assign(ask->encoded());
      json.key("ask").raw(ask_text.view());
    }

    json.field("worktree", baseName(session.root.view()));
    json.key("reviewers").openArray();
    for (const auto& reviewer : fresh.view()) {
      json.open().field("provider", reviewer.provider).field("label", reviewer.label).close();
    }

    json.closeArray();
    json.key("rows").openArray();
    for (const auto& agent : restricted ? decltype(request.agents.view()){} : request.agents.view()) {
      if (!inCheckout(memory_, request, session.root.view(), agent.directory.view())) {
        ++left_out;
        continue;
      }

      json.open().field("pane", agent.pane).field("generation", agent.generation).field("provider", agent.provider.view()).field("status", agent.status.view());
      json.field("worktree", baseName(session.root.view())).field("last_event", agent.last_event.view()).flag("busy", agent.status.view() == "working").close();
    }

    json.closeArray().field("left_out", left_out);
    json.key("providers").openArray();
    for (const std::string_view provider : {"claude", "codex", "pi", "cursor", "opencode", "antigravity"}) {
      if (!restricted) {
        json.string(provider);
      }
    }

    json.closeArray().close();
    pushEditor(result, request.pane, json.view());
  }

  // The prompt of what is sent, and to whom: the runtime's thread types it into the agent's pane.
  void ReviewService::deliver(Session& session, const JsonValue& parsed, std::string_view op, const ReviewRequest& request, ReviewResult& result) {
    Text purpose{memory_};

    readText(parsed, "purpose", purpose);
    if (purpose.empty()) {
      purpose.assign("fix");
    }

    const bool reviewer = op == "new_reviewer";
    const bool restricted = untrusted(session.source.view());

    if (reviewer) {
      purpose.assign("review");
    } else if (restricted && purpose.view() == "review") {
      throw Refusal{"A pull request is reviewed by a new reviewer, which has no shell: <leader>rr offers one."};
    }

    ReviewDelivery delivery{memory_};
    JsonWriter receipt_json{memory_};
    ds::Vec<std::uint64_t, ConcurrentMemory> sent{memory_};

    if (purpose.view() == "ask") {
      const auto ask = parsed.field("ask");
      if (!ask) {
        throw Refusal{"Nothing was asked."};
      }

      askPrompt(session, *ask, request, delivery.text, sent);
    } else if (purpose.view() == "review") {
      reviewPrompt(session, delivery.text);
    } else {
      fixPrompt(session, delivery.text, sent);
      if (sent.empty()) {
        notify(result, request.pane, "No pending comments. <leader>rc writes one.", "info");
        return;
      }
    }

    if (op == "new_agent" || reviewer) {
      Text provider{memory_};

      readText(parsed, "provider", provider);
      if (provider.empty() || provider.view().contains('/') || provider.view().starts_with('-')) {
        throw Refusal{"Pick a provider telar knows."};
      }

      if (reviewer && std::ranges::find(new_reviewers.view(), provider.view(), &NewReviewer::provider) == new_reviewers.view().end()) {
        throw Refusal{"telar cannot keep that agent to reading and commenting."};
      }

      // Read, search and `telar review` only: any other command, the web and MCP servers are
      // denied, never asked. It loads no settings file, whose allow rules could give it more, and
      // reads no file outside its worktree. Only the user's sign-in reaches it, as --settings.
      if (reviewer && provider.view() == "claude") {
        Text listing{memory_};
        Text sign_in{memory_};

        listing.assign("Bash(telar review --json ");
        listing.append(session.source.view());
        listing.push(')');
        claudeSignIn(memory_, sign_in);

        const ds::Array<std::string_view, 9> arguments{"--restricted", "--tools", "Read,Grep,Glob,Bash", "--allowedTools", "Bash(telar review comment *)", listing.view(), "--permission-mode", "dontAsk", "--strict-mcp-config"};

        for (const auto argument : arguments.view()) {
          delivery.arguments.emplace(memory_, argument);
        }

        if (!sign_in.empty()) {
          delivery.arguments.emplace(memory_, "--settings");
          delivery.arguments.emplace(memory_, sign_in.view());
        }

        delivery.arguments.emplace(memory_, "--");
      }

      // Pi has no allow rule for one command, so no shell at all: read, search, and the two tools
      // of telar's extension, which run `telar review` and keep its file tools in the worktree. No
      // extension, MCP server, skill, template or project file of its own loads; nor do AGENTS.md
      // and CLAUDE.md, written for the author, which a pull request may carry under a name telar
      // does not keep off disk.
      if (reviewer && provider.view() == "pi") {
        Text extension{memory_};
        Text state{memory_};

        writePiReviewer(data_home_.view(), extension);
        piStateExtension(memory_, state);
        delivery.arguments.emplace(memory_, "--no-extensions");
        delivery.arguments.emplace(memory_, "-e");
        delivery.arguments.emplace(memory_, extension.view());
        if (!state.empty()) {
          delivery.arguments.emplace(memory_, "-e");
          delivery.arguments.emplace(memory_, state.view());
        }

        const ds::Array<std::string_view, 12> arguments{"--no-mcp", "--no-skills", "--no-prompt-templates", "--no-approve", "--no-context-files", "--tools", "read,grep,find,ls,telar_review,telar_review_comment", "--telar-review", session.source.view(), "--append-system-prompt", pi_reviewer_prompt, "--"};

        for (const auto argument : arguments.view()) {
          delivery.arguments.emplace(memory_, argument);
        }
      }

      delivery.provider.assign(provider.view());
      delivery.program.assign(provider.view());
      delivery.directory.assign(session.root.view());
    } else {
      delivery.pane = readNumber(parsed, "pane").valueOr(0);
      delivery.generation = readNumber(parsed, "generation").valueOr(0);
      for (const auto& agent : request.agents.view()) {
        if (agent.pane == delivery.pane) {
          delivery.provider.assign(agent.provider.view());
        }
      }

      if (delivery.pane == 0) {
        throw Refusal{"Pick an agent."};
      }
    }

    receipt_json.open().field("op", "delivered").field("key", session.key.view()).field("purpose", purpose.view());
    receipt_json.key("ids").openArray();
    for (const auto id : sent.view()) {
      receipt_json.number(id);
    }

    receipt_json.closeArray().close();
    delivery.receipt.assign(receipt_json.view());
    result.delivery.emplace(std::move(delivery));
  }

  void ReviewService::delivered(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    Text to{memory_};
    Text purpose{memory_};
    std::uint32_t count = 0;

    readText(parsed, "to", to);
    readText(parsed, "purpose", purpose);

    const auto ids = parsed.field("ids");

    if (ids) {
      ids->eachElement([&](const JsonValue& value) {
        if (const auto id = parseExact<std::uint64_t>(value.encoded()); id && owns(session, *id)) {
          store_.setState(*id, ReviewCommentState::sent, to.view());
          ++count;
        }
      });
    }

    Text message{memory_};

    if (purpose.view() == "fix") {
      message.assign("Sent ");
      appendNumber(message, count);
      message.append(count == 1 ? " comment to " : " comments to ");
    } else {
      message.assign(purpose.view() == "ask" ? "Asked " : "Asked for a review: ");
    }

    message.append(to.view());
    message.push('.');
    refreshPanes(session, request.now, result);
    notify(result, request.pane, message.view(), "info");

    // The hunks the agent is handed, to count once its turn ends the ones it changed.
    const auto agent = readNumber(parsed, "agent").valueOr(0);

    if (agent == 0) {
      return;
    }

    for (std::size_t index = 0; index < sent_.size(); ++index) {
      if (sent_[index].pane == agent) {
        static_cast<void>(sent_.remove(index));
        break;
      }
    }

    SentReview sent{memory_};

    sent.pane = agent;
    sent.generation = readNumber(parsed, "generation").valueOr(0);
    sent.key.assign(session.key.view());
    sent.to.assign(to.view());
    for (const auto& hunk : session.set.allHunks()) {
      sent.hunks.push(hunk.id);
    }

    sent_.push(std::move(sent));
  }

  // An agent's turn ended: the hunks of the review sent to it that it changed since, on its card.
  // Each changed hunk has a new id, so the review shows it unseen.
  void ReviewService::finished(const ReviewRequest& request, ReviewResult& result) {
    const auto parsed = JsonValue::parse(request.text.view());
    const auto pane = readNumber(parsed, "pane").valueOr(0);
    const auto generation = readNumber(parsed, "generation").valueOr(0);
    const auto ended = turnOf(pane, generation).number++;

    // The files the turn wrote, as it left them: a tool reported before it wrote is caught here.
    for (auto& snapshot : snapshots_.viewMut()) {
      if (snapshot.pane != pane || snapshot.generation != generation || snapshot.turn != ended) {
        continue;
      }

      Git git{memory_, snapshot.root.view()};
      Text blob{memory_};

      if (storeBlob(git, snapshot.path.view(), blob)) {
        snapshot.blob.assign(blob.view());
      }
    }

    std::size_t index = 0;

    while (index < sent_.size() && (sent_[index].pane != pane || sent_[index].generation != generation)) {
      ++index;
    }

    if (index == sent_.size()) {
      return;
    }

    const auto sent = sent_.remove(index);
    Session session{memory_};

    reopen(request, sent.key.view(), session);

    std::uint32_t changed = 0;

    for (const auto& hunk : session.set.allHunks()) {
      changed += std::ranges::find(sent.hunks.view(), hunk.id) == sent.hunks.view().end() ? 1U : 0U;
    }

    if (changed == 0) {
      return;
    }

    Text message{memory_};

    message.assign("Review again: ");
    appendNumber(message, changed);
    message.append(changed == 1 ? " hunk changed since" : " hunks changed since");
    encode(result.notification, Notification{NotificationBody{.level = NotificationLevel::success, .target = {.kind = NotificationTarget::Kind::review, .id = pane}, .title = sent.to.view(), .message = message.view()}});
  }

  // --- Turns.

  // An agent's tool wrote a file: its blob as the agent's turn leaves it, if the file is a
  // regular one inside a git worktree.
  void ReviewService::wrote(const ReviewRequest& request) {
    const auto parsed = JsonValue::parse(request.text.view());
    const auto named = request.file.view();
    Text full{memory_};

    if (named.empty() || named.size() > PATH_MAX) {
      return;
    }

    if (!named.starts_with('/')) {
      full.assign(request.path.view());
      full.push('/');
    }

    full.append(named);

    // The file its links lead to, and only a regular one: never a pipe git would wait on.
    Text real{memory_};
    struct stat status{};

    realDirectory(full.view(), real);
    if (::lstat(real.data(), &status) != 0 || !S_ISREG(status.st_mode)) {
      return;
    }

    Git git{memory_, real.view().substr(0, real.view().find_last_of('/'))};
    const auto top = git.line({"rev-parse", "--show-toplevel"});
    if (!top || top->empty()) {
      return;
    }

    Text root{memory_};

    realDirectory(*top, root);
    if (!inside(real.view(), root.view()) || real.view() == root.view()) {
      return;
    }

    const auto path = real.view().substr(root.size() + (root.view().ends_with('/') ? 0 : 1));
    Text blob{memory_};

    if (storeBlob(git, real.view(), blob)) {
      keep(turnOf(readNumber(parsed, "pane").valueOr(0), readNumber(parsed, "generation").valueOr(0)), root.view(), path, blob.view());
    }
  }

  ReviewService::AgentTurn& ReviewService::turnOf(std::uint64_t pane, std::uint64_t generation) {
    for (auto& turn : turns_.viewMut()) {
      if (turn.pane == pane && turn.generation == generation) {
        return turn;
      }
    }

    if (turns_.size() == kept_turns) {
      static_cast<void>(turns_.remove(0));
    }

    return turns_.push({.pane = pane, .generation = generation});
  }

  // One snapshot of a file for each turn that wrote it: the last write of the turn replaces it.
  void ReviewService::keep(const AgentTurn& turn, std::string_view root, std::string_view path, std::string_view blob) {
    for (auto& snapshot : snapshots_.viewMut()) {
      if (snapshot.pane == turn.pane && snapshot.generation == turn.generation && snapshot.turn == turn.number && snapshot.root.view() == root && snapshot.path.view() == path) {
        snapshot.blob.assign(blob);
        return;
      }
    }

    if (snapshots_.size() == kept_snapshots) {
      static_cast<void>(snapshots_.remove(0));
    }

    auto& snapshot = snapshots_.push(Snapshot{memory_});

    snapshot.pane = turn.pane;
    snapshot.generation = turn.generation;
    snapshot.turn = turn.number;
    snapshot.root.assign(root);
    snapshot.path.assign(path);
    snapshot.blob.assign(blob);
  }

  // A hunk is the turn's whose snapshot, the oldest first, first holds its new lines with the
  // line on each side of them.
  bool ReviewService::turnsOf(const Session& session, const ReviewFile& file, std::string_view content, ds::Vec<std::uint32_t, ConcurrentMemory>& turns) {
    // A range compares commits: what the worktree's file holds now is not its side.
    if (snapshots_.empty() || !session.head.empty()) {
      return false;
    }

    Text root{memory_};
    const auto path = session.set.text(file.path);
    bool tracked = false;
    bool written = false;

    realDirectory(session.root.view(), root);
    for (const auto& snapshot : snapshots_.view()) {
      tracked = tracked || snapshot.root.view() == root.view();
      written = written || (snapshot.root.view() == root.view() && snapshot.path.view() == path);
    }

    if (!tracked) {
      return false;
    }

    const auto hunks = session.set.hunks(file);
    ds::Vec<ds::Option<Block>, ConcurrentMemory> blocks{memory_};

    for (const auto& hunk : hunks) {
      turns.push(0);
      blocks.push(blockOf(content, hunk.new_start, hunk.new_count));
    }

    if (!written) {
      return true;
    }

    Git git{memory_, root.view()};

    for (const auto& snapshot : snapshots_.view()) {
      if (snapshot.root.view() != root.view() || snapshot.path.view() != path) {
        continue;
      }

      const auto blob = git.run({"cat-file", "blob", snapshot.blob.view()});
      if (!blob) {
        continue;
      }

      for (std::size_t index = 0; index < hunks.size(); ++index) {
        if (turns[index] == 0 && blocks[index] && holds(*blob, *blocks[index])) {
          turns.atMut(index) = snapshot.turn;
        }
      }
    }

    return true;
  }

  // --- Prompts.

  void ReviewService::promptHeader(const Session& session, std::string_view what, Text& out) const {
    out.append(what);
    out.append(" on ");
    out.append(session.label.view());
    out.append(" in ");
    out.append(session.repository.empty() ? baseName(session.root.view()) : session.repository.view());
    out.append(" (");
    out.append(std::string_view{session.base.view()}.substr(0, 7));
    out.append("..");
    out.append(session.head_label.view());
    out.append(").\n");
  }

  // The hunk that holds lines `from` to `to`, with 3 lines of context from the file around it; the
  // lines alone with their context when no hunk holds them.
  void ReviewService::hunkExcerpt(const Session& session, std::string_view path, std::uint32_t from, std::uint32_t to, Text& out) const {
    const auto* file = session.set.find(path);
    Text content{memory_};
    Text full{memory_};

    full.assign(session.root.view());
    full.push('/');
    full.append(path);
    static_cast<void>(readFile(memory_, full.view(), content));

    const ReviewHunk* found = nullptr;

    if (file != nullptr) {
      for (const auto& hunk : session.set.hunks(*file)) {
        const auto first = hunk.new_count == 0 ? hunk.new_start : hunk.new_start;
        const auto last = hunk.new_count == 0 ? hunk.new_start + 1 : hunk.new_start + hunk.new_count - 1;

        if (to >= first && from <= last) {
          found = &hunk;
          break;
        }
      }
    }

    const auto context = [&](std::uint32_t first, std::uint32_t last) {
      for (auto line = first; line <= last && line != 0; ++line) {
        if (line > static_cast<std::uint32_t>(std::ranges::count(content.view(), '\n')) + 1) {
          break;
        }

        out.push(' ');
        out.append(lineOf(content.view(), line));
        out.push('\n');
      }
    };

    if (found == nullptr) {
      context(from > prompt_context ? from - prompt_context : 1, to + prompt_context);
      return;
    }

    const auto start = found->new_count == 0 ? found->new_start + 1 : found->new_start;
    const auto end = found->new_count == 0 ? found->new_start : found->new_start + found->new_count - 1;

    context(start > prompt_context ? start - prompt_context : 1, start - 1);
    for (const auto& line : session.set.lines(*found)) {
      constexpr ds::Array<char, 3> marks{' ', '-', '+'};

      out.push(marks[std::to_underlying(line.kind)]);
      out.append(session.set.text(line.text));
      out.push('\n');
    }

    context(end + 1, end + prompt_context);
  }

  void ReviewService::fixPrompt(const Session& session, Text& out, ds::Vec<std::uint64_t, ConcurrentMemory>& sent) {
    out.clear();
    promptHeader(session, "Review comments", out);
    out.append("Address each comment. Change only what the comments ask for.\n");

    // The pending comments, in the order of their files in the review and their lines.
    Text excerpt{memory_};
    std::uint32_t number = 0;
    const auto comments = store_.comments(session.key.view());

    for (const auto& file : session.set.files()) {
      const auto path = session.set.text(file.path);
      ds::Vec<const StoredComment*, ConcurrentMemory> picked{memory_};

      for (const auto& comment : comments) {
        if (comment.path == path && comment.state == ReviewCommentState::pending && comment.author_kind == ReviewAuthor::you) {
          picked.push(&comment);
        }
      }

      std::ranges::stable_sort(picked.viewMut(), [](const StoredComment* one, const StoredComment* other) {
        return one->from < other->from;
      });

      for (const auto* comment : picked.view()) {
        excerpt.clear();
        hunkExcerpt(session, path, comment->from, comment->to, excerpt);

        const auto ticks = std::max<std::size_t>(3, longestTicks(excerpt.view()) + 1);

        out.push('\n');
        appendNumber(out, ++number);
        out.append(". ");
        out.append(path);
        out.push(':');
        appendNumber(out, comment->from);
        if (comment->to != comment->from) {
          out.push('-');
          appendNumber(out, comment->to);
        }

        out.push('\n');
        appendFence(out, ticks, "diff");
        out.append(excerpt.view());
        appendFence(out, ticks, "");
        out.append(comment->source);
        out.push('\n');
        sent.push(comment->id);
      }
    }

    out.append("\nWhen you finish, reply with what you changed for each numbered comment.\n");
  }

  void ReviewService::reviewPrompt(const Session& session, Text& out) {
    out.clear();
    promptHeader(session, "Review the changes", out);
    out.append("Read every hunk and leave findings as review comments; do not change any file.\n\n");
    out.append("  telar review --json ");
    out.append(session.source.view());
    out.append("                       lists the files and hunks\n");
    out.append("  telar review comment FILE:LINE[-END] \"text\"      comments on lines\n");
    out.append("  telar review comment --hunk FILE:LINE \"text\"     comments on the hunk holding that line\n");
    out.append("  telar review comment --global \"text\"             comments on the whole change\n\n");
    out.append("Start a comment with > [!CAUTION] for a blocker, > [!WARNING] for what should be fixed, or > [!NOTE] for a note.\n");
    out.append("To propose new text for the lines a comment is on, put it in a ```suggestion block.\n");
    out.append("When you finish, reply with a one-line summary.\n");
  }

  void ReviewService::askPrompt(const Session& session, const JsonValue& ask, const ReviewRequest& request, Text& out, ds::Vec<std::uint64_t, ConcurrentMemory>& sent) {
    Text path{memory_};
    Text question{memory_};
    Text clean{memory_};
    Text content{memory_};
    Text full{memory_};
    Text excerpt{memory_};

    readText(ask, "path", path);
    readText(ask, "question", question);

    const auto from = static_cast<std::uint32_t>(readNumber(ask, "from").valueOr(0));
    const auto to = static_cast<std::uint32_t>(readNumber(ask, "to").valueOr(from));

    if (session.set.find(path.view()) == nullptr || from == 0 || to < from || !cleanSource(question.view(), clean)) {
      throw Refusal{"Ask about lines of a file in this review, with a question."};
    }

    full.assign(session.root.view());
    full.push('/');
    full.append(path.view());
    static_cast<void>(readFile(memory_, full.view(), content));

    // The question is kept as a comment of its own, so the answer has a thread to land in.
    const auto id = store_.add(
        session.key.view(),
        StoredComment{
            .path = path.view(),
            .from = from,
            .to = to,
            .author_kind = ReviewAuthor::you,
            .author = "you",
            .state = ReviewCommentState::sent,
            .created_at = request.now,
            .source = clean.view(),
            .anchor_hash = linesHash(content.view(), from, to),
        }
    );

    sent.push(id);
    out.clear();
    promptHeader(session, "A question", out);
    out.append("\n");
    out.append(path.view());
    out.push(':');
    appendNumber(out, from);
    if (to != from) {
      out.push('-');
      appendNumber(out, to);
    }

    excerpt.clear();
    for (auto line = from; line <= to; ++line) {
      excerpt.append(lineOf(content.view(), line));
      excerpt.push('\n');
    }

    auto ticks = std::max<std::size_t>(3, longestTicks(excerpt.view()) + 1);

    out.append("\n");
    appendFence(out, ticks, "");
    out.append(excerpt.view());
    appendFence(out, ticks, "");
    out.append("The hunk around it:\n");
    excerpt.clear();
    hunkExcerpt(session, path.view(), from, to, excerpt);
    ticks = std::max<std::size_t>(3, longestTicks(excerpt.view()) + 1);
    appendFence(out, ticks, "diff");
    out.append(excerpt.view());
    appendFence(out, ticks, "");
    out.append("Question:\n");
    out.append(clean.view());
    out.append("\n\nAnswer with this command, and change no file:\n  telar review comment --reply ");
    appendNumber(out, id);
    out.append(" \"your answer\"\n");
  }

  // --- The clients' requests.

  void ReviewService::query(const ReviewRequest& request, ReviewResult& result) {
    Session session{memory_};

    resolve(request, request.path.view(), request.source.view(), session);

    const auto files = session.set.files();
    ds::Vec<ReviewFileRow, ConcurrentMemory> file_rows{memory_};
    ds::Vec<ReviewHunkRow, ConcurrentMemory> hunk_rows{memory_};
    ds::Vec<ReviewCommentRow, ConcurrentMemory> comment_rows{memory_};
    const auto comments = store_.comments(session.key.view());
    ds::Vec<std::string_view, ConcurrentMemory> blockers{memory_};
    Text suggestion{memory_};

    // The paths of the open comments that are blockers, one for each.
    for (const auto& comment : comments) {
      const bool open = comment.state == ReviewCommentState::pending || comment.state == ReviewCommentState::sent || comment.state == ReviewCommentState::draft;

      if (open && factsOf(memory_, comment.document, suggestion).severity == ReviewSeverity::blocker) {
        blockers.push(comment.path);
      }
    }

    for (std::uint32_t index = 0; index < files.size() && index < ReviewWireLimits::files; ++index) {
      const auto& file = files[index];
      std::uint32_t viewed = 0;

      for (const auto& hunk : session.set.hunks(file)) {
        viewed += session.isViewed(hunk.id) ? 1U : 0U;
        if (hunk_rows.size() < ReviewWireLimits::hunks) {
          hunk_rows.push({
              .file = index,
              .id = hunk.id,
              .old_start = hunk.old_start,
              .old_count = hunk.old_count,
              .new_start = hunk.new_start,
              .new_count = hunk.new_count,
              .viewed = session.isViewed(hunk.id),
              .staged = session.isStaged(hunk.id),
          });
        }
      }

      file_rows.push({
          .path = session.set.text(file.path),
          .old_path = session.set.text(file.old_path),
          .status = file.status,
          .group = file.group,
          .added = file.added,
          .removed = file.removed,
          .binary = file.binary,
          .folded = file.folded,
          .too_large = file.too_large,
          .hunks = file.hunk_count,
          .viewed = viewed,
          .blockers = static_cast<std::uint32_t>(std::ranges::count(blockers.view(), session.set.text(file.path))),
          .flags = session.set.text(file.flags),
      });
    }

    for (const auto& comment : comments) {
      if (comment_rows.size() == ReviewWireLimits::comments) {
        break;
      }

      comment_rows.push({
          .id = comment.id,
          .parent = comment.parent,
          .path = comment.path,
          .from = comment.from,
          .to = comment.to,
          .author = comment.author,
          .state = comment.state,
          .sent_to = comment.sent_to,
          .created_at = comment.created_at,
          .source = comment.source,
      });
    }

    encode(
        result.reply,
        ReviewChangeSet{
            .request_id = request.request_id,
            .source = session.source.view(),
            .label = session.label.view(),
            .root = session.root.view(),
            .base = session.base.view(),
            .readonly = session.readonly,
            .truncated = session.set.truncated() || files.size() > ReviewWireLimits::files,
            .files = file_rows.view(),
            .hunks = hunk_rows.view(),
            .comments = comment_rows.view(),
            .evidence = !session.evidence.ran ? ds::none : ds::Option<ReviewEvidence>{ReviewEvidence{.command = session.evidence.command.view(), .exit_code = session.evidence.exit_code, .finished = session.evidence.finished, .changed = session.evidence.changed}},
        }
    );
  }

  // A comment an agent or a script files: a draft, on lines a hunk of the change set holds or
  // the context around it, on a hunk, on the whole review, or a reply. It can only add text.
  void ReviewService::comment(const ReviewRequest& request, ReviewResult& result) {
    Session session{memory_};
    Text source{memory_};
    Text content{memory_};
    Text full{memory_};

    resolve(request, request.path.view(), request.source.view(), session);
    if (request.text.size() > ReviewWireLimits::comment_bytes) {
      throw Refusal{"A comment holds at most 16 KiB."};
    }

    if (!cleanSource(request.text.view(), source)) {
      throw Refusal{"An empty comment, or one that is not UTF-8, is not filed."};
    }

    StoredComment stored{
        .author_kind = request.target == ReviewCommentTarget::reply ? ReviewAuthor::agent : ReviewAuthor::reviewer,
        .author = request.author.empty() ? std::string_view{"agent"} : request.author.view(),
        .author_pane = request.author_pane,
        .state = ReviewCommentState::draft,
        .created_at = request.now,
        .source = source.view(),
    };

    Text path{memory_};

    if (request.target == ReviewCommentTarget::reply) {
      bool known = false;

      for (const auto& comment : store_.comments(session.key.view())) {
        if (comment.id == request.reply_to) {
          path.assign(comment.path);
          stored.from = comment.from;
          stored.to = comment.to;
          stored.parent = comment.parent == 0 ? comment.id : comment.parent;
          known = true;
        }
      }

      if (!known) {
        throw Refusal{"No comment of this review has that id."};
      }

      // An answer to a question is the asker's to read, not a draft to accept.
      stored.state = ReviewCommentState::pending;
    } else if (request.target != ReviewCommentTarget::global) {
      const auto* file = session.set.find(request.file.view());
      if (file == nullptr) {
        throw Refusal{"That file is not in this review."};
      }

      path.assign(request.file.view());

      const ReviewHunk* held = nullptr;

      for (const auto& hunk : session.set.hunks(*file)) {
        const auto first = hunk.new_start > prompt_context ? hunk.new_start - prompt_context : 1;
        const auto last = hunk.new_start + hunk.new_count + prompt_context;

        if (request.from >= first && std::max(request.to, request.from) <= last) {
          held = &hunk;
          break;
        }
      }

      if (held == nullptr) {
        throw Refusal{"That line is outside the change set."};
      }

      if (request.target == ReviewCommentTarget::hunk) {
        stored.from = std::max<std::uint32_t>(held->new_start, 1);
        stored.to = held->new_count == 0 ? stored.from : held->new_start + held->new_count - 1;
      } else {
        stored.from = request.from;
        stored.to = std::max(request.to, request.from);
      }
    }

    stored.path = path.view();
    full.assign(session.root.view());
    full.push('/');
    full.append(path.view());
    if (!path.empty() && readFile(memory_, full.view(), content)) {
      stored.anchor_hash = linesHash(content.view(), stored.from, stored.to);
    }

    Text document{memory_};

    render(source.view(), document);
    stored.document = document.view();

    const auto id = store_.add(session.key.view(), stored);

    encode(result.reply, ReviewCommented{.request_id = request.request_id, .id = id});
    remember(session);
    refreshPanes(session, request.now, result);
  }

}
