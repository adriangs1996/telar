module telar.runtime.resources.review.sessions;

import std;
import telar.runtime.dispatch;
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
import telar.tbc;
import telar.platform.process;
import telar.render.document;
import telar.render.highlight;
import telar.runtime.resources.review.sessions.change_set;
import telar.runtime.resources.review.sessions.flags;
import telar.runtime.resources.review.sessions.database;
import telar.vocabulary;
import telar.wire.clients;
import telar.wire.vocabulary;
import telar.wire.runtime;
import telar.wire.review;

namespace telar::runtime::resources::review {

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
    // git's empty tree: the base of a repository with no commit yet.
    constexpr std::string_view empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904";
    // A file read for its lines, or as an untracked file's content, is cut here.
    constexpr std::size_t file_bytes = std::size_t{4} * 1024 * 1024;
    // What one read of a file asks for.
    constexpr std::size_t read_chunk = std::size_t{16} * 1024;
    // A commit as a prompt's header shows it: its first hex digits, as git abbreviates it.
    constexpr std::size_t short_commit = 7;
    // Where git keeps a main checkout's repository, under its root.
    constexpr std::string_view git_directory = "/.git";
    // Ids travel as hex; other numbers as decimal.
    constexpr int hex_base = 16;
    // The bytes below space, and delete, are control bytes.
    constexpr unsigned char space_byte = 0x20;
    constexpr unsigned char delete_byte = 0x7f;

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
    struct Refusal final : std::exception {
      explicit Refusal(const char* message) noexcept
          : message_(message) {}

      [[nodiscard]] const char* what() const noexcept override {
        return message_;
      }

    private:
      const char* message_;
    };

    // Writes `value` in decimal at the end of `out`.
    template <std::integral Integer>
    void appendNumber(Text& out, Integer value) {
      // Room for any 64-bit integer, sign included.
      ds::Array<char, std::numeric_limits<std::uint64_t>::digits10 + 2> digits{};
      const char* const end = std::to_chars(digits.dataMut(), std::to_address(digits.viewMut().end()), value).ptr;

      out.append(std::string_view{digits.data(), end});
    }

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

      template <std::integral Integer>
      JsonWriter& number(Integer value) {
        separate();
        appendNumber(out_, value);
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

    // `text` as a JSON array of its lines: empty text is one empty line, or none when
    // `empty_is_none`.
    void appendLines(JsonWriter& json, std::string_view text, bool empty_is_none) {
      json.openArray();
      for (std::size_t start = 0; start <= text.size() && !(text.empty() && empty_is_none);) {
        const auto end = std::min(text.find('\n', start), text.size());

        json.string(text.substr(start, end - start));
        start = end + 1;
      }

      json.closeArray();
    }

    // A hunk id as the editor and `telar review --json` spell it: 16 lowercase hex digits.
    void appendId(Text& out, std::uint64_t id) {
      constexpr unsigned nibble_bits = 4;
      constexpr std::uint64_t nibble = (1U << nibble_bits) - 1;
      ds::Array<char, sizeof(id) * 2> digits{};

      for (std::size_t index = 0; index < digits.size(); ++index) {
        constexpr std::string_view hex = "0123456789abcdef";

        digits.atMut(digits.size() - 1 - index) = hex[(id >> (index * nibble_bits)) & nibble];
      }

      out.append(std::string_view{digits.data(), digits.size()});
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

      json.key("evidence").open().field("command", evidence.command.view()).key("exit_code").number(evidence.exit_code);
      json.field("finished", evidence.finished).field("changed", evidence.changed).close();
    }

    // Each file of `set` as the editor lists it, with the hunks of it in `viewed`.
    void appendFiles(JsonWriter& json, const sessions::ChangeSet& set, std::span<const std::uint64_t> viewed) {
      json.key("files").openArray();
      for (const auto& file : set.files()) {
        std::uint32_t seen = 0;

        for (const auto& hunk : set.hunks(file)) {
          seen += std::ranges::contains(viewed, hunk.id) ? 1U : 0U;
        }

        json.open().field("path", set.text(file.path)).field("group", sessions::groupName(file.group)).field("status", sessions::statusName(file.status));
        if (file.old_path.size > 0) {
          json.field("old_path", set.text(file.old_path));
        }

        json.field("added", file.added).field("removed", file.removed).flag("binary", file.binary).flag("folded", file.folded).flag("too_large", file.too_large);
        if (file.flags.size > 0) {
          json.field("flags", set.text(file.flags));
        }

        json.field("hunks", file.hunk_count).field("viewed", seen).close();
      }

      json.closeArray();
    }

    // Who a hunk header says wrote it: the agent's turn, `t1`, or `unknown`; nothing when no
    // agent's write in the worktree is kept.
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

      return parseExact<std::uint64_t>(text, hex ? hex_base : decimal_base);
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

        if ((code < space_byte && byte != '\n' && byte != '\t') || code == delete_byte) {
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
    bool readFile(std::string_view path, Text& out) {
      out.clear();

      const FileDescriptor descriptor{openPath(path, combineFlags(O_RDONLY, O_CLOEXEC, O_NOFOLLOW))};
      if (!descriptor) {
        return false;
      }

      ds::Array<char, read_chunk> buffer{};

      while (out.size() < file_bytes) {
        const auto count = sys::read(descriptor.get(), buffer.viewMut());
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

        text = end == std::string_view::npos ? std::string_view{} : textAfter(text, end + 1);
      }

      return textPrefix(text, text.find('\n'));
    }

    std::uint64_t linesHash(std::string_view text, std::uint32_t first, std::uint32_t last) noexcept { // NOLINT(bugprone-easily-swappable-parameters): a range's two ends, in order
      auto hash = fnv1a64_basis;

      for (auto line = first; line <= last && line != 0; ++line) {
        hash = fnv1a64(lineOf(text, line), hash);
        hash = fnv1a64("\n", hash);
      }

      return hash;
    }

    // The lines a comment is on as `content` holds them now, each without a carriage return,
    // joined by newlines; false when it is on none, or they changed since it was written.
    bool anchoredLines(std::string_view content, const sessions::StoredComment& comment, Text& out) {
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
      bytes.resize(std::min((encoded.size() + 3) / 4 * 3, ReviewWireLimits::document_bytes));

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

    // The lines a comment suggests, and the lines they replace while `content` still holds them:
    // `<leader>rp` puts the one in place of the other.
    // Its severity too, the editor's mark of the thread in the sign column.
    void appendSuggestion(ConcurrentMemory& memory, JsonWriter& json, const sessions::StoredComment& comment, std::string_view content) {
      // By ReviewSeverity: none, note, should fix, blocker.
      constexpr ds::Array<std::string_view, 4> severities{"", "note", "should fix", "blocker"};
      Text suggestion{memory};
      Text anchored{memory};
      const auto facts = factsOf(memory, comment.document, suggestion);

      if (facts.severity != ReviewSeverity::none) {
        json.field("severity", severities[std::to_underlying(facts.severity)]);
      }

      if (!facts.suggests || comment.from == 0) {
        return;
      }

      json.key("suggestion");
      appendLines(json, suggestion.view(), true);
      if (anchoredLines(content, comment, anchored)) {
        json.key("anchored");
        appendLines(json, anchored.view(), false);
      }
    }

    // The path of each open comment that is a blocker, once for each.
    void blockerPaths(ConcurrentMemory& memory, tbc::val_a<std::span<const sessions::StoredComment>> comments, tbc::mut_a<ds::Vec<std::string_view, ConcurrentMemory>> paths) {
      Text suggestion{memory};

      for (const auto& comment : comments) {
        const bool open = comment.state == ReviewCommentState::pending || comment.state == ReviewCommentState::sent || comment.state == ReviewCommentState::draft;

        if (open && factsOf(memory, comment.document, suggestion).severity == ReviewSeverity::blocker) {
          paths.push(comment.path);
        }
      }
    }

    // `blockers` as the editor's list of files reads it: each file with an open blocker, and how many.
    void appendBlockers(ConcurrentMemory& memory, JsonWriter& json, std::span<const sessions::StoredComment> comments) {
      ds::Vec<std::string_view, ConcurrentMemory> paths{memory};

      blockerPaths(memory, comments, paths);
      std::ranges::sort(paths.viewMut());
      json.key("blockers").open();
      for (std::size_t at = 0; at < paths.size();) {
        const auto path = paths[at];
        const auto count = static_cast<std::uint64_t>(std::ranges::count(paths.view().subspan(at), path));

        json.field(path, count);
        at += count;
      }

      json.close();
    }

    // A hunk's lines as the editor places them, with its moves and its changed words.
    void appendHunkLines(JsonWriter& json, const sessions::ChangeSet& set, const sessions::ReviewHunk& hunk, ds::Vec<sessions::ReviewRun, ConcurrentMemory>& runs, ds::Vec<sessions::ReviewWord, ConcurrentMemory>& words) {
      const auto lines = set.lines(hunk);

      json.key("lines").openArray();
      for (const auto& line : lines) {
        constexpr ds::Array<std::string_view, 3> marks{" ", "-", "+"};

        json.openArray().string(marks[std::to_underlying(line.kind)]).string(set.text(line.text)).closeArray();
      }

      json.closeArray();
      if (hunk.whitespace) {
        json.flag("whitespace", true);
      }

      if (const auto moves = set.moves(hunk); !moves.empty()) {
        json.key("moves").openArray();
        for (const auto& move : moves) {
          json.open().field("first", move.first_line).field("count", move.line_count).flag("removed", move.removed).field("path", set.text(move.path)).field("line", move.line).close();
        }

        json.closeArray();
      }

      words.clear();
      runsOf(lines, hunk.new_start, runs);
      for (const auto& run : runs.view()) {
        wordsOf(set, lines, run, words);
      }

      json.key("words").openArray();
      for (const auto& word : words.view()) {
        json.openArray().number(word.line).number(word.from).number(word.to).closeArray();
      }

      json.closeArray();
    }

    // How long ago a comment was written, as its card says it: now, or in minutes, hours or days.
    void appendAge(std::uint64_t seconds, Text& out) {
      constexpr std::uint64_t minute = 60;
      constexpr std::uint64_t hour = 60 * minute;
      constexpr std::uint64_t day = 24 * hour;

      out.clear();
      if (seconds < minute) {
        out.append("now");
        return;
      }

      std::uint64_t unit = day;
      char mark = 'd';

      if (seconds < hour) {
        unit = minute;
        mark = 'm';
      } else if (seconds < day) {
        unit = hour;
        mark = 'h';
      }

      appendNumber(out, seconds / unit);
      out.push(mark);
    }

    // Whether the person can close a thread with this first comment: one still asked, sent or
    // put in the buffer, never a draft, which is accepted or dismissed.
    bool resolvable(const sessions::StoredComment& comment) noexcept {
      const auto state = comment.state;

      return comment.parent == 0 && (state == ReviewCommentState::pending || state == ReviewCommentState::sent || state == ReviewCommentState::accepted || state == ReviewCommentState::applied);
    }

    // The actions a comment's card offers: open always; reply on a thread's first comment; edit
    // and remove on a pending one of yours; accept and dismiss on a draft; resolve on a thread
    // still asked, reopen on one resolved; apply when `applies`.
    std::uint16_t actionsOf(const sessions::StoredComment& comment, ReviewCommentState state, bool applies) {
      auto actions = static_cast<std::uint16_t>(1U << std::to_underlying(ReviewAction::open));

      const auto offer = [&](ReviewAction action) {
        actions |= static_cast<std::uint16_t>(1U << std::to_underlying(action));
      };

      if (comment.parent == 0) {
        offer(ReviewAction::reply);
      }

      if (comment.author_kind == ReviewAuthor::you && state == ReviewCommentState::pending) {
        offer(ReviewAction::edit);
        offer(ReviewAction::remove);
      }

      if (state == ReviewCommentState::draft) {
        offer(ReviewAction::accept);
        offer(ReviewAction::dismiss);
      }

      if (resolvable(comment)) {
        offer(ReviewAction::resolve);
      }

      if (comment.state == ReviewCommentState::resolved) {
        offer(ReviewAction::reopen);
      }

      if (applies) {
        offer(ReviewAction::apply);
      }

      return actions;
    }

    // The title of the agents a review can send to.
    void pickerTitle(bool asking, std::string_view operation, std::uint32_t pending, Text& out) {
      if (asking) {
        out.assign("Ask about lines with…");
      } else if (operation == "fix") {
        out.assign("Fix ");
        appendNumber(out, pending);
        out.append(pending == 1 ? " comment with…" : " comments with…");
      } else {
        out.assign("Review with…");
      }
    }

    // What the agent picked is asked for: a fix or a review.
    std::string_view purposeOf(std::string_view operation) noexcept {
      return operation == "fix" ? std::string_view{"fix"} : std::string_view{"review"};
    }

    std::string_view baseName(std::string_view path) noexcept {
      while (path.size() > 1 && path.ends_with('/')) {
        path.remove_suffix(1);
      }

      const auto slash = path.find_last_of('/');

      return slash == std::string_view::npos ? path : textAfter(path, slash + 1);
    }

    // The repository's directory, from git's common directory: without its `/.git`.
    std::string_view repositoryOf(std::string_view common) noexcept {
      if (common.ends_with(git_directory)) {
        common.remove_suffix(git_directory.size());
      }

      return common;
    }

    bool inside(std::string_view path, std::string_view root) noexcept {
      return path == root || (path.starts_with(root) && path.size() > root.size() && (root.ends_with('/') || path[root.size()] == '/'));
    }

    // `path` with its symlinks resolved, as git reports a checkout's root; `path` itself when it
    // cannot be resolved.
    void realDirectory(std::string_view path, Text& out) {
      ds::Array<char, PATH_MAX> resolved{};

      out.assign(realpathOf(path, resolved.viewMut()) ? std::string_view{resolved.data()} : path);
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
      // Copied out of the environment, as installed() does: another thread may change it.
      const Text directory{memory, ProcessEnvironment{}.lookup(provider.environment)};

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

    // The settings of Claude Code that sign it in: its helpers, and the variables of `env` that
    // reach the model, by name or by prefix.
    constexpr ds::Array<std::string_view, 6> claude_helpers{"apiKeyHelper", "proxyAuthHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh", "otelHeadersHelper"};
    constexpr ds::Array<std::string_view, 3> claude_prefixes{"ANTHROPIC_", "AWS_", "VERTEX_REGION_"};
    constexpr ds::Array<std::string_view, 23> claude_variables{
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

    bool signsIn(std::string_view name) {
      return std::ranges::contains(claude_variables.view(), name) || std::ranges::any_of(claude_prefixes.view(), [&](std::string_view prefix) {
        return name.starts_with(prefix);
      });
    }

    // The variables of `env` that reach the model, as the object `env` of `json`; false when none
    // does. `text` is where each name and value is unescaped.
    bool appendSignInEnv(const JsonValue& env, JsonWriter& json, Text& text) {
      bool opened = false;

      env.eachMember([&](const JsonValue& key, const JsonValue& value) {
        key.string(text);
        if (!signsIn(text.view()) || !value.encoded().starts_with('"')) {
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
      }

      return opened;
    }

    // The settings that sign Claude Code in, which --restricted would not load from the user's own
    // settings file: the helpers and the variables of `env` that reach the model, as one JSON object
    // for --settings. Never a permission, hook, MCP server or plugin. Empty when there are none, or
    // the file is missing, invalid, too large, or someone else's or writable by others.
    void claudeSignIn(ConcurrentMemory& memory, Text& out) {
      constexpr std::size_t settings_limit = std::size_t{1024} * 1024;
      constexpr mode_t writable_by_others = 0022;
      Text path{memory};
      JsonWriter json{memory};
      Text text{memory};
      bool kept = false;

      out.clear();
      agentFile(memory, AgentProvider::claude, path);
      try {
        // Followed when it is a link, as Claude Code follows it; what it opens must be the user's alone to write.
        const FileDescriptor file{openPath(path.view(), combineFlags(O_RDONLY, O_NONBLOCK, O_CLOEXEC, O_NOCTTY))};
        struct stat metadata{};

        if (!file || sys::fstat(file.get(), metadata) != 0 || metadata.st_uid != ::geteuid() || (metadata.st_mode & writable_by_others) != 0) {
          return;
        }

        const auto contents = readFileContents(memory, file.get(), settings_limit);
        const auto settings = JsonValue::parse(contents.view());

        json.open();
        for (const auto name : claude_helpers.view()) {
          if (const auto value = settings.field(name); value && value->encoded().starts_with('"')) {
            value->string(text);
            json.field(name, text.view());
            kept = true;
          }
        }

        if (const auto env = settings.field("env"); env && env->encoded().starts_with('{') && appendSignInEnv(*env, json, text)) {
          kept = true;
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

      const FileDescriptor file{openPath(out.view(), combineFlags(O_RDONLY, O_NONBLOCK, O_NOFOLLOW, O_CLOEXEC))};
      ds::Array<char, pi_state_marker.size()> head{};
      struct stat metadata{};

      if (!file || sys::fstat(file.get(), metadata) != 0 || !S_ISREG(metadata.st_mode) || sys::read(file.get(), head.viewMut()) != static_cast<ssize_t>(head.size()) || std::string_view{head.data(), head.size()} != pi_state_marker) {
        out.clear();
      }
    }

    // Whether `program` is on the runtime's PATH, where a pane it starts looks for it.
    bool installed(ConcurrentMemory& memory, std::string_view program) {
      // Copied out of the environment, as std::env::var does: another thread may change it.
      const Text path{memory, ProcessEnvironment{}.lookup("PATH")};
      ds::Array<char, PATH_MAX> found{};

      return findExecutable({.path = path.view(), .program = program}, found.viewMut());
    }

    // A pull request is untrusted: an agent that reviews it has no shell of its own.
    bool untrusted(std::string_view source) {
      return source.starts_with("pr:");
    }

    // Whether `path` is in the checkout at `root`, and not in a worktree telar made nested under it.
    bool inCheckout(ConcurrentMemory& memory, const ReviewRequest& request, std::string_view root, std::string_view path) { // NOLINT(bugprone-easily-swappable-parameters): the checkout's root, then the path asked about, as inside() takes them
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

    // The agents working in the checkout at `root`, as the picker's rows; how many others it left out.
    std::uint32_t appendAgentRows(ConcurrentMemory& memory, JsonWriter& json, const ReviewRequest& request, std::string_view root) {
      std::uint32_t left_out = 0;

      for (const auto& agent : request.agents.view()) {
        if (!inCheckout(memory, request, root, agent.directory.view())) {
          ++left_out;
          continue;
        }

        json.open().field("pane", agent.pane).field("generation", agent.generation).field("provider", agent.provider.view()).field("status", agent.status.view());
        json.field("worktree", baseName(root)).field("last_event", agent.last_event.view()).flag("busy", agent.status.view() == "working").close();
      }

      return left_out;
    }

    // The hunk of `file` whose lines, or the context around them, hold the lines a request comments on.
    ds::Option<sessions::ReviewHunk> heldHunk(const sessions::ChangeSet& set, const sessions::ReviewFile& file, const ReviewRequest& request) {
      for (const auto& hunk : set.hunks(file)) {
        const auto first = hunk.new_start > prompt_context ? hunk.new_start - prompt_context : 1;
        const auto last = hunk.new_start + hunk.new_count + prompt_context;

        if (request.from >= first && std::max(request.to, request.from) <= last) {
          return hunk;
        }
      }

      return ds::none;
    }

    // The running agent a delivery goes to, as the picker named it.
    void runningAgent(const JsonValue& parsed, const ReviewRequest& request, ReviewDelivery& delivery) {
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
      const bool valid = inspectUtf8(command) == Utf8Validation::valid;

      out.clear();
      for (const char byte : command) {
        const auto code = static_cast<unsigned char>(byte);

        if (code > delete_byte && !valid) {
          continue;
        }

        out.push(code < space_byte || code == delete_byte ? ' ' : byte);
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
          : output_(memory, sessions::ReviewLimits::diff_bytes),
            git_(memory, root),
            deadline_(Clock::now() + time) {
        git_.inspect([&](Command<ConcurrentMemory>& command) {
          return std::pair{output_.run(command, deadline_), output_.text()};
        },
            [] [[noreturn]] {
              throw Refusal{"Git refused this repository's settings; nothing was read."};
            });
      }

      // What the command printed, or none when it failed.
      ds::Option<std::string_view> run(std::span<const std::string_view> arguments, std::string_view attributes = {}) {
        return printed(git_.with(arguments, [&](Command<ConcurrentMemory>& command) {
          if (!attributes.empty()) {
            command.setEnvironment({.name = "GIT_ATTR_SOURCE", .value = attributes});
          }

          return output_.run(command, deadline_);
        }));
      }

      ds::Option<std::string_view> run(std::initializer_list<std::string_view> arguments, std::string_view attributes = {}) {
        return run(std::span<const std::string_view>{arguments}, attributes);
      }

      // The first line of what the command printed, or none.
      ds::Option<std::string_view> line(std::initializer_list<std::string_view> arguments) {
        const auto text = run(arguments);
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
      // What a command that exited with `status` printed, or none when it failed.
      [[nodiscard]] ds::Option<std::string_view> printed(int status) const {
        if (status != 0 || output_.truncated()) {
          return ds::none;
        }

        return output_.text();
      }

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
      std::size_t until = content.size();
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
          until = at + 1;
          ended = true;
        }
      }

      if (!started) {
        return ds::none;
      }

      return Block{.text = substring(content, from, until - from), .start = before == 0, .end = !ended};
    }

    // Whether `snapshot` holds the block as whole lines.
    bool holds(std::string_view snapshot, const Block& block) noexcept {
      if (block.start) {
        return block.end ? snapshot == block.text : snapshot.starts_with(block.text);
      }

      if (block.end) {
        const auto offset = snapshot.size() - block.text.size();

        return snapshot.ends_with(block.text) && (offset == 0 || snapshot[offset - 1] == '\n');
      }

      for (auto at = snapshot.find(block.text); at != std::string_view::npos; at = snapshot.find(block.text, at + 1)) {
        if (at == 0 || snapshot[at - 1] == '\n') {
          return true;
        }
      }

      return false;
    }

    // A program and the words that must follow it; `run test` also takes `run test:unit`.
    constexpr ds::Array<std::string_view, 52> builds_and_tests{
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

    // `word` is `wanted`, or `wanted:` and more.
    bool matchesWord(std::string_view word, std::string_view wanted) noexcept {
      return word == wanted || (word.starts_with(wanted) && word.size() > wanted.size() && word[wanted.size()] == ':');
    }

    // `NAME=value`, which sets the environment of the program after it.
    bool assignment(std::string_view word) noexcept {
      const auto equals = word.find('=');

      return equals != 0 && equals != std::string_view::npos && std::ranges::all_of(textPrefix(word, equals), [](char byte) {
        return byte == '_' || (byte >= '0' && byte <= '9') || (byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z');
      });
    }

    // The first words of a simple command: its program's name without its directory, past the
    // assignments, `time` and `env` before it, then the words after it.
    using CommandWords = ds::Array<std::string_view, 3>;

    // How many of `words` the simple command fills.
    std::size_t commandWords(tbc::val_a<std::string_view> simple, tbc::mut_a<CommandWords> words) noexcept {
      std::size_t count = 0;

      for (std::size_t from = 0; from < simple.size() && count < words.size();) {
        const auto until = std::min(simple.find_first_of(" \t", from), simple.size());
        const auto word = substring(simple, from, until - from);

        from = until + 1;
        if (word.empty() || (count == 0 && (assignment(word) || word == "time" || word == "env"))) {
          continue;
        }

        words.atMut(count) = count == 0 ? textAfter(word, word.find_last_of('/') + 1) : word;
        ++count;
      }

      return count;
    }

    // Whether `words` start as `pattern` does: its program, then each word it names.
    bool startsAs(std::span<const std::string_view> words, std::string_view pattern) noexcept {
      std::size_t index = 0;

      for (std::size_t from = 0; from <= pattern.size(); ++index) {
        const auto until = std::min(pattern.find(' ', from), pattern.size());
        const auto wanted = substring(pattern, from, until - from);

        if (index == words.size() || (index == 0 ? words[0] != wanted : !matchesWord(words[index], wanted))) {
          return false;
        }

        from = until + 1;
      }

      return true;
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
      const auto number = textAfter(text, std::string_view{"pr:"}.size());
      const bool valid = !number.empty() && number.size() <= 9 && !number.starts_with('0') && std::ranges::all_of(number, [](char byte) {
        return byte >= '0' && byte <= '9';
      });

      return valid ? ds::Option<ReviewSource>{ReviewSource{.kind = ReviewSourceKind::pull, .name = number}} : ds::none;
    }

    if (text.starts_with("worktree:")) {
      const auto name = textAfter(text, std::string_view{"worktree:"}.size());

      return acceptable(name) || (!name.empty() && !name.starts_with('-') && !name.contains('\n')) ? ds::Option<ReviewSource>{ReviewSource{.kind = ReviewSourceKind::worktree, .name = name}} : ds::none;
    }

    const auto dots = text.find("..");
    if (dots == std::string_view::npos || textAfter(text, dots + 2).starts_with('.')) {
      return ds::none;
    }

    const auto base = textPrefix(text, dots);
    const auto head = textAfter(text, dots + 2);

    if (!acceptable(base) || !acceptable(head)) {
      return ds::none;
    }

    return ReviewSource{.kind = ReviewSourceKind::range, .from = base, .to = head};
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

    const auto tool = textPrefix(event, space);
    const bool writer = std::ranges::any_of(writes.view(), [&](std::string_view word) {
      return !std::ranges::search(tool, word, [](char left, char right) {
        return asciiLower(left) == right;
      }).empty();
    });

    if (!writer) {
      return {};
    }

    auto path = textAfter(event, space + 1);

    path.remove_prefix(std::min(path.size(), path.find_first_not_of(' ')));
    return path;
  }

  bool buildsOrTests(std::string_view command) noexcept {
    for (std::size_t start = 0; start < command.size();) {
      const auto end = std::min(command.find_first_of(";&|()\n", start), command.size());
      CommandWords words{};
      const auto count = commandWords(substring(command, start, end - start), words);
      const auto first = words.view().first(count);
      const bool found = count != 0 && std::ranges::any_of(builds_and_tests.view(), [&](std::string_view pattern) {
        return startsAs(first, pattern);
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
        next(memory),
        notification(memory) {}

  // A review resolved: where it is, what it compares, and what changed.
  struct Sessions::Session {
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
    // Only some files' hunks were read, for an open to answer at once: totals, indices, moves and
    // flags wait for the rest.
    bool partial = false;
    sessions::ChangeSet set;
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

    bool readContent(ConcurrentMemory& memory, std::string_view path, Text& out) const {
      Text object{memory};

      if (head.empty()) {
        object.assign(root.view());
        object.push('/');
        object.append(path);

        return readFile(object.view(), out);
      }

      object.assign(head.view());
      object.push(':');
      object.append(path);

      Git git{memory, root.view()};
      const auto blob = git.run({"cat-file", "blob", object.view()});

      out.assign(blob ? blob->substr(0, file_bytes) : std::string_view{});
      return blob.hasValue();
    }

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

    // Whether the first unseen hunk is in a file the lens lists no later than `path` would be, by its
    // group and path.
    [[nodiscard]] bool unseenBefore(std::string_view path) const noexcept {
      for (const auto place : order.view()) {
        const auto& file = set.files()[place.file];

        if (!isViewed(set.hunks(file)[place.hunk].id)) {
          return std::pair{file.group, set.text(file.path)} <= std::pair{sessions::groupOf(path), path};
        }
      }

      return false;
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

    // The patch of the last hunk of `set` whose id is `id`, into `patch`; false when no hunk has it.
    bool hunkPatch(const sessions::ChangeSet& set, std::uint64_t id, Text& patch) {
      const sessions::ReviewFile* found_file = nullptr;
      const sessions::ReviewHunk* found = nullptr;

      for (const auto& file : set.files()) {
        for (const auto& hunk : set.hunks(file)) {
          if (hunk.id == id) {
            found_file = &file;
            found = &hunk;
          }
        }
      }

      if (found == nullptr || found_file == nullptr) {
        return false;
      }

      patchOf(set, *found_file, *found, patch);
      return true;
    }

    // Where the reviewed commit left its base; refused when they share no commit.
    void mergeBase(Git& git, std::string_view base, const char* none, Text& out, std::string_view head = "HEAD") {
      const auto found = git.line({"merge-base", "--end-of-options", base, head});
      if (!found || found->empty()) {
        throw Refusal{none};
      }

      out.assign(*found);
    }

    // What an agent or an editor started in a worktree loads as the project's own configuration:
    // settings, hooks, MCP servers and instructions of the agents telar knows, and Neovim's exrc.
    bool projectConfiguration(std::string_view path) noexcept {
      constexpr ds::Array<std::string_view, 6> directories{".claude", ".codex", ".cursor", ".gemini", ".opencode", ".pi"};
      constexpr ds::Array<std::string_view, 10> files{".mcp.json", "AGENTS.md", "CLAUDE.md", "CLAUDE.local.md", "GEMINI.md", "opencode.json", "opencode.jsonc", ".nvim.lua", ".nvimrc", ".exrc"};

      for (std::size_t start = 0; start <= path.size();) {
        const auto end = std::min(path.find('/', start), path.size());
        const auto component = substring(path, start, end - start);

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
        if (unlinkPath(file.view()) != 0 && sys::lastError() != ENOENT) {
          throw Refusal{"Could not keep the pull request's project configuration off disk; nothing was opened."};
        }

        start = end + 1;
      }

      [[tbc::unsafe("ftruncate acts on marker, the descriptor the caller opened and keeps open across this call")]] const auto truncated = ::ftruncate(marker, 0);
      if (truncated != 0 || writeDescriptor(marker, byteView(paths.view())) != 0) {
        throw Refusal{"Could not mark the pull request's worktree untrusted; nothing was opened."};
      }
    }

    // `pr:N`: origin's refs/pull/N/head, fetched to refs/telar/pr/N and checked out detached in
    // `<repository>-worktrees/pr-N`, which is untrusted when it is made. `root` is the worktree the
    // review was asked in, and becomes the pull request's; in that worktree nothing is fetched again.
    void pullWorktree(ConcurrentMemory& memory, std::string_view number, Text& root, std::string_view ref) {
      Git git{memory, root.view(), fetch_time};
      const auto common = git.line({"rev-parse", "--path-format=absolute", "--git-common-dir"});

      if (!common || common->empty()) {
        throw Refusal{"Not in a git repository."};
      }

      Text path{memory, repositoryOf(*common)};

      path.append("-worktrees/pr-");
      path.append(number);
      if (path.view() == root.view()) {
        return;
      }

      Text spec{memory, "+refs/pull/"};

      spec.append(number);
      spec.append("/head:");
      spec.append(ref);
      if (!git.run({"fetch", "--quiet", "--no-tags", "--no-recurse-submodules", "--end-of-options", "origin", spec.view()})) {
        throw Refusal{"Could not fetch that pull request from origin."};
      }

      if (accessPath(path.view(), F_OK) == 0) {
        Git checkout{memory, path.view()};

        if (!checkout.run({"checkout", "--quiet", "--detach", ref})) {
          throw Refusal{"The pull request's worktree has changes of its own; nothing was checked out."};
        }
      } else if (!git.run({"worktree", "add", "--quiet", "--detach", "--", path.view(), ref})) {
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
      if (accessPath(trusted.view(), F_OK) != 0) {
        const FileDescriptor descriptor{openPath(untrusted.view(), combineFlags(O_WRONLY, O_CREAT, O_CLOEXEC, O_NOFOLLOW), 0600)};
        if (!descriptor) {
          throw Refusal{"Could not mark the pull request's worktree untrusted; nothing was opened."};
        }

        keepConfigurationOff(memory, made, path.view(), descriptor.get());
      }

      root.assign(path.view());
    }

    // The worktree of the repository at `directory` whose branch or title is `name`, into `path`,
    // which holds the root of the checkout asking: from what telar made first, then from git's list.
    bool findWorktree(ConcurrentMemory& memory, const ReviewRequest& request, std::string_view name, Text& path, Text& base) {
      const ReviewWorktree* found = nullptr;

      // Two repositories may each have a worktree of that name: the one asking wins.
      for (const auto& worktree : request.worktrees.view()) {
        if ((worktree.branch.view() == name || worktree.title.view() == name) && (found == nullptr || inside(path.view(), worktree.path.view()))) {
          found = &worktree;
        }
      }

      if (found != nullptr) {
        path.assign(found->path.view());
        base.assign(found->base.view());
        return true;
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

    // The files git does not track under `root`, each read up to `file_bytes`, as added files.
    void addUntracked(ConcurrentMemory& memory, Git& git, std::string_view root, sessions::ChangeSet& set) {
      Text paths{memory};
      Text content{memory};
      Text full{memory};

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

        full.assign(root);
        full.push('/');
        full.append(path);
        if (readFile(full.view(), content)) {
          set.addUntracked(path, content.view());
        }
      }
    }

    // Folds what git's attributes mark generated or -diff: it is listed, never diffed.
    void foldAttributed(ConcurrentMemory& memory, Git& git, sessions::ChangeSet& set, std::string_view head) {
      Text attributes{memory};
      ds::Vec<std::string_view, ConcurrentMemory> folded{memory};

      if (!set.files().empty()) {
        ds::Vec<std::string_view, ConcurrentMemory> arguments{memory};

        for (const std::string_view word : {"check-attr", "-z", "linguist-generated", "diff", "--"}) {
          arguments.push(word);
        }

        for (const auto& file : set.files()) {
          arguments.push(set.text(file.path));
        }

        if (const auto checked = git.run(arguments.view(), head)) {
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

      set.classify(folded.view());
    }

    // The seconds within which a file written again may keep its size and times, as git's racy
    // check counts them: its hunks are read again rather than kept.
    constexpr std::int64_t racy_seconds = 2;

    // Into `key`, what names a file's content: its raw record and paths and, for a file of the
    // worktree at `root` (empty for a commit) git did not hash, its device, inode, size and times,
    // which a write moves. False when the file was written too recently for its hunks to be kept.
    bool hunkKey(ConcurrentMemory& memory, const sessions::ChangeSet& set, const sessions::ReviewFile& file, std::string_view root, Text& key) {
      const auto record = set.text(file.record);

      key.assign(record);
      key.push('\0');
      key.append(set.text(file.old_path));
      key.push('\0');
      key.append(set.text(file.path));

      // `:old-mode new-mode old-blob new-blob status`: git names no blob for what it did not hash.
      auto blob = record;

      for (int field = 0; field < 3; ++field) {
        blob.remove_prefix(std::min(blob.size(), blob.find(' ') + 1));
      }

      blob = blob.substr(0, blob.find(' '));
      if (root.empty() || blob.find_first_not_of('0') != std::string_view::npos) {
        return true;
      }

      Text full{memory};
      struct stat status{};

      full.assign(root);
      full.push('/');
      full.append(set.text(file.path));
      if (lstatPath(full.view(), status) != 0) {
        return true;
      }

#ifdef __APPLE__
      const auto& modified = status.st_mtimespec;
      const auto& changed = status.st_ctimespec;
#else
      const auto& modified = status.st_mtim;
      const auto& changed = status.st_ctim;
#endif
      const auto now = std::chrono::duration_cast<std::chrono::seconds>(std::chrono::system_clock::now().time_since_epoch()).count();

      key.push('\0');
      ds::formatTo(key, "{} {} {} {}.{} {}.{}", status.st_dev, status.st_ino, status.st_size, modified.tv_sec, modified.tv_nsec, changed.tv_sec, changed.tv_nsec);
      return now - std::max(modified.tv_sec, changed.tv_sec) > racy_seconds;
    }

    // Reads the records of what `git diff -z --raw -p` wrote into `set` and cuts its patch into
    // each file's section, in the records' order; false when they do not pair up.
    bool splitDiff(std::string_view output, sessions::ChangeSet& set, ds::Vec<sessions::ReviewText, ConcurrentMemory>& sections) {
      if (output.empty()) {
        return set.parse(output);
      }

      // The patch comes after an empty record, the first two NULs in a row: no path is empty.
      const auto end = output.find(std::string_view{"\0\0", 2});
      if (end == std::string_view::npos || !set.parse(output.substr(0, end + 1))) {
        return false;
      }

      constexpr std::string_view start = "diff --git ";

      for (auto at = end + 2; at < output.size();) {
        if (!output.substr(at).starts_with(start)) {
          return false;
        }

        // A line of a hunk starts with its mark, so only a section starts with `diff`.
        const auto next = output.find("\ndiff --git ", at);
        const auto cut = next == std::string_view::npos ? output.size() : next + 1;

        sections.push({.offset = static_cast<std::uint32_t>(at), .size = static_cast<std::uint32_t>(cut - at)});
        at = cut;
      }

      return sections.size() >= set.files().size();
    }

    // The file an open reads first: `wanted`, else the one the lens lists first by group and path,
    // binary files left out; flags, which need every file's hunks, are not known yet.
    ds::Option<std::uint32_t> firstFile(const sessions::ChangeSet& set, std::string_view wanted) {
      const auto files = set.files();
      ds::Option<std::uint32_t> first;

      for (std::uint32_t index = 0; index < files.size(); ++index) {
        const auto path = set.text(files[index].path);

        if (path == wanted) {
          first = index;
          break;
        }

        if (files[index].binary) {
          continue;
        }

        if (!first || std::pair{sessions::groupOf(path), path} < std::pair{sessions::groupOf(set.text(files[*first].path)), set.text(files[*first].path)}) {
          first = index;
        }
      }

      return first;
    }

    // The ids of the hunks the index holds against HEAD.
    void stagedHunks(ConcurrentMemory& memory, Git& git, ds::Vec<std::uint64_t, ConcurrentMemory>& staged) {
      sessions::ChangeSet cached{memory};

      if (const auto diff = git.run({"diff", "--cached", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--"}); diff && cached.parse(*diff)) {
        for (const auto& hunk : cached.allHunks()) {
          staged.push(hunk.id);
        }
      }
    }

  }

  Sessions::Sessions(ConcurrentMemory& memory, const ReviewOptions& options)
      : memory_(memory),
        program_(memory),
        configuration_(memory, options.configuration),
        profile_(memory, options.profile),
        data_home_(memory, options.data_home),
        flags_(memory),
        hunks_(memory),
        store_(memory, options.database),
        sessions_(memory),
        panes_(memory),
        sent_(memory),
        snapshots_(memory),
        turns_(memory) {
    program_.assign(options.program);
  }

  Sessions::KnownReview::KnownReview(ConcurrentMemory& memory)
      : key(memory),
        root(memory),
        source(memory) {}

  Sessions::ShownReview::ShownReview(ConcurrentMemory& memory)
      : key(memory),
        path(memory) {}

  Sessions::SentReview::SentReview(ConcurrentMemory& memory)
      : key(memory),
        to(memory),
        hunks(memory),
        threads(memory),
        purpose(memory) {}

  Sessions::CachedHunks::CachedHunks(ConcurrentMemory& memory)
      : key(memory),
        section(memory) {}

  Sessions::KnownFlags::KnownFlags(ConcurrentMemory& memory)
      : names(memory) {}

  Sessions::Snapshot::Snapshot(ConcurrentMemory& memory)
      : root(memory),
        path(memory),
        blob(memory) {}

  std::uint64_t Sessions::rendered() const noexcept {
    return rendered_;
  }

  std::uint64_t Sessions::diffed() const noexcept {
    return diffed_;
  }

  void Sessions::stop() noexcept {
    stopping_.store(true, std::memory_order_relaxed);
  }

  ReviewResult Sessions::observe(const ReviewRequest& request) noexcept {
    ReviewResult result{memory_};

    result.pane = request.pane;
    result.client = request.client;
    try {
      try {
        answer(request, result);
      } catch (const Refusal& refusal) {
        fail(request, result, FailureCode::invalid_request, refusal.what());
      } catch (const RequestError& error) {
        fail(request, result, error.code(), error.what());
      } catch (const std::bad_expected_access<dispatch::DiskError>& error) {
        fail(request, result, error.error().code(), "The review's database failed; see the runtime's log.");
      } catch (const std::exception&) {
        fail(request, result, FailureCode::internal, "The review failed; see the runtime's log.");
      }
    } catch (const std::exception&) {
      // Not even the failure could be written, for want of memory: no reply goes half-written.
      result.reply.clear();
    }

    return result;
  }

  void Sessions::fail(const ReviewRequest& request, ReviewResult& result, FailureCode code, const char* message) {
    if (request.kind == ReviewRequestKind::query || request.kind == ReviewRequestKind::comment) {
      encode(result.reply, RequestFailed{.request_id = request.request_id, .code = code, .message = message});
      return;
    }

    if (request.pane != 0) {
      notify(result, request.pane, message, "warn");
    }
  }

  void Sessions::answer(const ReviewRequest& request, ReviewResult& result) {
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

  void Sessions::resolve(const ReviewRequest& request, std::string_view directory, std::string_view written, Session& session, Reading reading) { // NOLINT(bugprone-easily-swappable-parameters): the directory, then the source written there, as every request carries them
    auto source_text = written;
    Text root{memory_};

    if (!topLevel(memory_, directory, root)) {
      throw Refusal{"Not in a git repository."};
    }

    // No source: the one last opened in this worktree, or its uncommitted changes.
    Text active{memory_};

    if (source_text.empty()) {
      active.assign(store_.active(root.view()).value());
      source_text = active.view();
    }

    const auto source = parseReviewSource(source_text);
    if (!source) {
      throw Refusal{"Not a review source: uncommitted, worktree:NAME, A..B or pr:N."};
    }

    const auto named = source->kind == ReviewSourceKind::uncommitted ? std::string_view{"uncommitted"} : source_text;

    session.readonly = source->kind == ReviewSourceKind::range || source->kind == ReviewSourceKind::pull;
    session.label.assign(named);
    if (source->kind == ReviewSourceKind::pull) {
      basePull(source->name, root, session);
    } else if (source->kind == ReviewSourceKind::worktree) {
      baseWorktree(request, source->name, root, session);
    } else {
      baseCommits(*source, root.view(), session);
    }

    session.root.assign(root.view());
    session.source.assign(named);
    session.key.assign(session.source.view());
    session.key.push('@');
    session.key.append(session.root.view());

    Git git{memory_, session.root.view()};

    if (const auto common = git.line({"rev-parse", "--path-format=absolute", "--git-common-dir"})) {
      session.repository.assign(baseName(repositoryOf(*common)));
    }

    // shortcut: a review whose first file is all viewed reads every file before it answers; read
    // the files one by one, from the cache, if reopening such a review must be quicker.
    if (!load(session, reading)) {
      static_cast<void>(load(session, {}));
    }

    remember(session);
    evidence(request, session);
  }

  // `pr:N` compares the fetched commit with where it left the base branch.
  void Sessions::basePull(std::string_view number, Text& root, Session& session) {
    Text ref{memory_, "refs/telar/pr/"};

    ref.append(number);
    pullWorktree(memory_, number, root, ref.view());

    Git git{memory_, root.view()};
    Text base_branch{memory_};
    Text base_commit{memory_};

    if (!defaultBase(git, base_branch, memory_) || !commitOf(git, base_branch.view(), base_commit, memory_)) {
      throw Refusal{"No base branch: neither origin's HEAD, main nor master."};
    }

    if (!commitOf(git, ref.view(), session.head, memory_)) {
      throw Refusal{"Could not read the fetched pull request commit."};
    }

    mergeBase(git, base_commit.view(), "The pull request shares no commit with the base branch.", session.base, session.head.view());
    session.head_label.assign("pr-");
    session.head_label.append(number);
  }

  // `worktree:NAME` compares the worktree with where it left its base branch.
  void Sessions::baseWorktree(const ReviewRequest& request, std::string_view name, Text& root, Session& session) {
    Text base_branch{memory_};

    if (!findWorktree(memory_, request, name, root, base_branch)) {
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

    mergeBase(git, base_commit.view(), "The worktree shares no commit with its base branch.", session.base);
    session.head_label.assign(name);
  }

  // `A..B` compares two commits; uncommitted changes, the worktree's files with HEAD.
  void Sessions::baseCommits(const ReviewSource& source, std::string_view root, Session& session) {
    Git git{memory_, root};

    if (source.kind == ReviewSourceKind::range) {
      if (!commitOf(git, source.from, session.base, memory_) || !commitOf(git, source.to, session.head, memory_)) {
        throw Refusal{"That range does not name two commits."};
      }

      session.head_label.assign(textPrefix(session.head.view(), short_commit));
      return;
    }

    if (!commitOf(git, "HEAD", session.base, memory_)) {
      session.base.assign(empty_tree);
    }

    session.head_label.assign("working tree");
  }

  // The last build or test command a pane in the session's worktree ran, and the files of the
  // change set modified after it finished: one stat for each file.
  void Sessions::evidence(const ReviewRequest& request, Session& session) {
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
      if (statPath(path.view(), status) == 0 && modifiedMs(status) > evidence.finished) {
        ++evidence.changed;
      }
    }
  }

  struct Sessions::Listing {
    static constexpr auto none = std::numeric_limits<std::uint32_t>::max();
    // A file this load leaves unread.
    static constexpr auto skipped = none - 1;

    explicit Listing(ConcurrentMemory& memory)
        : keys(memory),
          cached(memory),
          read(memory),
          keepable(memory),
          fresh(memory),
          fresh_sections(memory),
          fill(memory) {}

    ds::Vec<Text, ConcurrentMemory> keys;
    // Each file's section among the kept ones, or among the diff's, or none.
    ds::Vec<std::uint32_t, ConcurrentMemory> cached;
    ds::Vec<std::uint32_t, ConcurrentMemory> read;
    ds::Vec<bool, ConcurrentMemory> keepable;
    std::size_t missing = 0;
    std::size_t missing_bytes = 0;
    // What the diff of the missing files listed, where it wrote each one's section, and the files
    // whose section may be kept.
    sessions::ChangeSet fresh;
    ds::Vec<sessions::ReviewText, ConcurrentMemory> fresh_sections;
    ds::Vec<std::uint32_t, ConcurrentMemory> fill;
  };

  // Reads what changed: the files, their blobs and counts, then each file's hunks as the cache
  // keeps them for its content, else from one git diff of the files it does not keep; the files git
  // does not track, the files git's attributes fold, and the hunks the index holds. An open reads
  // one file's hunks: false when the first unseen hunk may be in a file it left unread.
  // shortcut: the key names a file's content, not the attributes or settings git diffs it with, so a
  // change to those alone shows once the file changes; key on .gitattributes' blob if that matters.
  bool Sessions::load(Session& session, Reading reading) {
    Git git{memory_, session.root.view()};
    const std::string_view base = session.base.view();
    const std::string_view head = session.head.view();
    // `--histogram`, as the hunks are read, so the counts are theirs.
    const auto listed = head.empty() ? git.run({"diff", "-z", "--raw", "--numstat", "--no-abbrev", "--histogram", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--end-of-options", base, "--"})
                                     : git.run({"diff", "-z", "--raw", "--numstat", "--no-abbrev", "--histogram", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--end-of-options", base, head, "--"}, head);
    Text raw{memory_};

    if (listed) {
      raw.assign(*listed);
    }

    if (!listed || !session.set.parse(raw.view())) {
      throw Refusal{"git could not list what changed."};
    }

    const bool asked = !reading.wanted.empty() && session.set.find(reading.wanted) != nullptr;
    const auto first = reading.open ? firstFile(session.set, reading.wanted) : ds::none;
    Listing listing{memory_};
    std::string_view written;

    session.partial = first && session.set.files().size() > 1;
    lookUp(session, session.partial ? first : ds::none, listing);
    if (listing.missing > 0) {
      ds::Vec<std::string_view, ConcurrentMemory> arguments{memory_};

      diffArguments(session, listing, arguments);

      const auto diff = git.run(arguments.view(), head);

      diffed_ += listing.missing;
      if (!diff || !splitDiff(*diff, listing.fresh, listing.fresh_sections)) {
        throw Refusal{"git could not list what changed."};
      }

      written = *diff;
      pairSections(session, listing);
    }

    // The records and their counts, an empty record, then each file's section in order.
    Text combined{memory_};

    combined.append(raw.view());
    combined.push('\0');
    appendSections(listing, written, combined);
    // Kept once copied: keeping evicts the oldest sections, which the listing names by place.
    cacheHunks(listing, written);
    if (!session.set.parse(combined.view())) {
      throw Refusal{"git could not list what changed."};
    }

    // Its path outlives the files' order, as the set's text only grows.
    const auto first_path = first ? session.set.files()[*first].path : resources::review::sessions::ReviewText{};

    if (session.head.empty()) {
      addUntracked(memory_, git, session.root.view(), session.set);
    }

    foldAttributed(memory_, git, session.set, head);

    // The hunks the index holds against HEAD, by their ids.
    session.staged.clear();
    if (!session.readonly) {
      stagedHunks(memory_, git, session.staged);
    }

    arrange(session);
    // The open lands on the first unseen hunk: read in part, it is known only when no file left
    // unread comes before it, which none does before the file read first.
    return !session.partial || asked || session.unseenBefore(session.set.text(first_path));
  }

  // Each file's section, in order: kept, read now from `written`, or none.
  void Sessions::appendSections(const Listing& listing, std::string_view written, Text& combined) const {
    for (std::size_t index = 0; index < listing.keys.size(); ++index) {
      const auto cached = listing.cached[index];

      if (cached != Listing::none && cached != Listing::skipped) {
        combined.append(hunks_[cached].section.view());
      } else if (listing.read[index] != Listing::none) {
        const auto section = listing.fresh_sections[listing.read[index]];

        combined.append(written.substr(section.offset, section.size));
      } else {
        combined.append("diff --git \n");
      }
    }
  }

  // Flags (once every file is read), the lens's order, moves, what was viewed, and each hunk's place.
  void Sessions::arrange(Session& session) {
    if (!session.partial) {
      flag(session);
    }

    session.set.order();
    if (!session.partial) {
      session.set.findMoves();
    }

    session.viewed.clear();
    store_.viewed(session.key.view(), session.viewed).value();
    session.order.clear();

    const auto files = session.set.files();

    for (std::uint32_t file = 0; file < files.size(); ++file) {
      for (std::uint32_t hunk = 0; hunk < files[file].hunk_count; ++hunk) {
        session.order.push({.file = file, .hunk = hunk});
      }
    }
  }

  void Sessions::lookUp(const Session& session, ds::Option<std::uint32_t> only, Listing& listing) const {
    const auto& set = session.set;
    const auto files = set.files();
    // Only a file of the worktree is named by its stat.
    const std::string_view root = session.head.empty() ? session.root.view() : std::string_view{};

    for (std::uint32_t index = 0; index < files.size(); ++index) {
      const auto& file = files[index];
      auto& key = listing.keys.emplace(memory_);

      listing.read.push(Listing::none);
      if (only && *only != index) {
        listing.keepable.push(false);
        listing.cached.push(Listing::skipped);
        continue;
      }

      const bool kept = hunkKey(memory_, set, file, root, key);
      const auto cached = kept ? cachedHunks(key.view()) : ds::none;

      listing.keepable.push(kept);
      listing.cached.push(cached.valueOr(Listing::none));
      if (!cached) {
        ++listing.missing;
        listing.missing_bytes += set.text(file.path).size() + set.text(file.old_path).size() + 2;
      }
    }
  }

  ds::Option<std::uint32_t> Sessions::cachedHunks(std::string_view key) const noexcept {
    const auto hash = fnv1a64(key);

    for (std::uint32_t index = 0; index < hunks_.size(); ++index) {
      if (hunks_[index].hash == hash && hunks_[index].key.view() == key) {
        return index;
      }
    }

    return ds::none;
  }

  void Sessions::diffArguments(tbc::ref_a<Session> session, const Listing& listing, tbc::mut_a<ds::Vec<std::string_view, ConcurrentMemory>> arguments) {
    const auto& set = session.set;
    const auto files = set.files();

    for (const std::string_view word : {"--literal-pathspecs", "diff", "-z", "--raw", "--no-abbrev", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--end-of-options"}) {
      arguments.push(word);
    }

    arguments.push(session.base.view());
    if (!session.head.empty()) {
      arguments.push(session.head.view());
    }

    arguments.push("--");
    // Every file missing, or too many paths for one command line: the whole diff.
    if (listing.missing == files.size() || listing.missing_bytes > sessions::ReviewLimits::pathspec_bytes) {
      return;
    }

    for (std::size_t index = 0; index < files.size(); ++index) {
      if (listing.cached[index] != Listing::none) {
        continue;
      }

      arguments.push(set.text(files[index].path));
      // A rename is named by both its paths, or git sees an added file.
      if (files[index].old_path.size > 0) {
        arguments.push(set.text(files[index].old_path));
      }
    }
  }

  // A file the diff does not name changed back since it was listed: it shows no hunks now.
  void Sessions::pairSections(const Session& session, Listing& listing) {
    const auto& set = session.set;
    const auto& fresh = listing.fresh;
    const auto files = set.files();

    for (std::uint32_t index = 0; index < files.size(); ++index) {
      const auto& file = files[index];

      for (std::uint32_t other = 0; other < fresh.files().size() && listing.cached[index] == Listing::none && listing.read[index] == Listing::none; ++other) {
        const auto& read = fresh.files()[other];
        const bool same = fresh.text(read.path) == set.text(file.path) && fresh.text(read.old_path) == set.text(file.old_path);

        if (!same) {
          continue;
        }

        listing.read.atMut(index) = other;
        if (listing.keepable[index] && fresh.text(read.record) == set.text(file.record)) {
          listing.fill.push(index);
        }
      }
    }
  }

  void Sessions::cacheHunks(const Listing& listing, std::string_view diff) {
    for (const auto index : listing.fill.view()) {
      const auto key = listing.keys[index].view();
      const auto place = listing.fresh_sections[listing.read[index]];
      const auto section = diff.substr(place.offset, place.size);
      const auto bytes = key.size() + section.size();

      if (bytes > sessions::ReviewLimits::cached_hunk_bytes) {
        continue;
      }

      while (!hunks_.empty() && hunk_bytes_ + bytes > sessions::ReviewLimits::cached_hunk_bytes) {
        hunk_bytes_ -= hunks_[0].key.size() + hunks_[0].section.size();
        static_cast<void>(hunks_.remove(0));
      }

      CachedHunks made{memory_};

      made.hash = fnv1a64(key);
      made.key.assign(key);
      made.section.assign(section);
      hunks_.push(std::move(made));
      hunk_bytes_ += bytes;
    }
  }

  void Sessions::flag(Session& session) {
    Text source{memory_};

    if (!configuration_.empty() && !readFile(configuration_.view(), source)) {
      source.clear();
    }

    // shortcut: the key holds config.lua but not the local modules it requires, so a change to
    // one alone shows on the next change of the diff; hash them when flags live in modules.
    auto hash = fnv1a64(source.view());

    hash = fnv1a64(profile_.view(), hash);
    for (const auto& file : session.set.files()) {
      const ds::Array<std::uint32_t, 4> facts{std::to_underlying(file.status), std::to_underlying(file.group), file.old_mode, file.new_mode};
      const auto facts_bytes = std::bit_cast<ds::Array<char, sizeof(facts)>>(facts);

      hash = fnv1a64(session.set.text(file.path), hash);
      hash = fnv1a64(std::string_view{facts_bytes.data(), facts_bytes.size()}, hash);
      for (const auto& hunk : session.set.hunks(file)) {
        const auto id_bytes = std::bit_cast<ds::Array<char, sizeof(hunk.id)>>(hunk.id);

        hash = fnv1a64(std::string_view{id_bytes.data(), id_bytes.size()}, hash);
      }
    }

    auto found = std::ranges::find(flags_.view(), hash, &KnownFlags::hash);

    if (found == flags_.view().end()) {
      KnownFlags made{memory_};
      const auto path = configuration_.view();

      made.hash = hash;
      try {
        flagFiles(memory_, session.set, {.source = source.view(), .directory = path.substr(0, path.rfind('/') == std::string_view::npos ? 0 : path.rfind('/')), .profile = profile_.view()}, made.names);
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

  void Sessions::remember(const Session& session) {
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
  void Sessions::reopen(const ReviewRequest& request, std::string_view key, Session& session) {
    for (const auto& known : sessions_.view()) {
      if (known.key.view() == key) {
        Text root{memory_};
        Text source{memory_};

        root.assign(known.root.view());
        source.assign(known.source.view());
        resolve(request, root.view(), source.view(), session, {});
        return;
      }
    }

    throw Refusal{"That review is closed; open it again with :Telar review."};
  }

  // --- What the editor is sent.

  void Sessions::notify(ReviewResult& result, std::uint64_t pane, std::string_view message, std::string_view level) {
    JsonWriter json{memory_};

    json.open().field("kind", "notify").field("message", message).field("level", level).close();
    pushEditor(result, pane, json.view());
  }

  std::uint32_t Sessions::pendingOf(std::string_view key) {
    std::uint32_t pending = 0;

    const auto kept = store_.comments(key).value();

    for (const auto& comment : kept) {
      pending += comment.state == ReviewCommentState::pending && comment.author_kind == ReviewAuthor::you ? 1U : 0U;
    }

    return pending;
  }

  void Sessions::sendOpen(const Session& session, std::uint64_t pane, std::string_view wanted, ReviewResult& result) {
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
    appendFiles(json, session.set, session.viewed.view());
    json.field("hunks", session.order.size()).field("viewed", session.viewedCount());
    if (!path.empty()) {
      json.field("path", path);
    }

    if (line != 0) {
      json.field("line", line);
    }

    json.key("summary").open().field("hunks", session.order.size()).field("viewed", session.viewedCount()).field("pending", pendingOf(session.key.view()));
    appendBlockers(memory_, json, store_.comments(session.key.view()).value());
    json.key("requests").raw(requestsOf(session.key.view(), store_.comments(session.key.view()).value()).view());
    if (session.partial) {
      json.flag("partial", true);
    }

    appendEvidence(json, session.evidence);
    json.close();
    json.close();
    pushEditor(result, pane, json.view());
    store_.setActive(session.root.view(), session.source.view()).value();
    // A review lens on the worktree lists the source opened now.
    result.changed.assign(session.root.view());
    showing(pane, session, path);
  }

  void Sessions::complete(const Session& session, std::uint64_t now, ReviewResult& result) {
    JsonWriter json{memory_};

    json.open().field("kind", "summary").field("key", session.key.view());
    appendFiles(json, session.set, session.viewed.view());
    json.field("hunks", session.order.size()).field("viewed", session.viewedCount()).field("pending", pendingOf(session.key.view()));
    appendBlockers(memory_, json, store_.comments(session.key.view()).value());
    json.key("requests").raw(requestsOf(session.key.view(), store_.comments(session.key.view()).value()).view());
    appendEvidence(json, session.evidence);
    json.close();
    for (const auto& shown : panes_.view()) {
      if (shown.key.view() == session.key.view()) {
        pushEditor(result, shown.pane, json.view());
      }
    }

    refreshPanes(session, now, result);
    // The lens asked again when the open changed it, and reads every file itself.
    result.changed.clear();
  }

  // Everything the editor places for one file, and the cards of its hunks and threads.
  void Sessions::sendFile(const Session& session, std::uint64_t pane, std::string_view path, std::uint64_t now, ReviewResult& result) {
    const auto* file = session.set.find(path);
    if (file == nullptr) {
      return;
    }

    Text content{memory_};

    if (!session.readContent(memory_, path, content)) {
      content.clear();
    }

    JsonWriter json{memory_};
    ds::Vec<resources::review::sessions::ReviewRun, ConcurrentMemory> runs{memory_};
    ds::Vec<resources::review::sessions::ReviewWord, ConcurrentMemory> words{memory_};

    ds::Vec<std::uint32_t, ConcurrentMemory> turns{memory_};
    const bool tracked = turnsOf(session, *file, content.view(), turns);
    Text id{memory_};

    json.open().field("kind", "file").field("key", session.key.view()).field("path", path);
    if (!session.head.empty()) {
      json.field("head", session.head.view()).field("base", session.base.view()).field("status", resources::review::sessions::statusName(file->status));
    }

    json.key("hunks").openArray();
    const auto hunks = session.set.hunks(*file);

    for (std::size_t place = 0; place < hunks.size(); ++place) {
      const auto& hunk = hunks[place];
      const auto turn = tracked ? turns[place] : 0;

      id.clear();
      appendId(id, hunk.id);
      json.open().field("id", id.view()).field("index", session.indexOf(hunk.id)).field("old_start", hunk.old_start).field("old_count", hunk.old_count);
      json.field("new_start", hunk.new_start).field("new_count", hunk.new_count).flag("viewed", session.isViewed(hunk.id)).flag("staged", session.isStaged(hunk.id));
      if (turn != 0) {
        json.field("turn", turn);
      }

      appendHunkLines(json, session.set, hunk, runs, words);
      json.close();
    }

    json.closeArray();
    json.key("comments").openArray();

    const auto pending = pendingOf(session.key.view());
    const ShownFile shown{.pane = pane, .comments = store_.comments(session.key.view()).value(), .content = content.view(), .now = now};

    for (const auto& comment : shown.comments) {
      if (comment.path != path) {
        continue;
      }

      id.clear();
      appendNumber(id, comment.id);
      json.open().field("id", id.view());
      if (comment.parent != 0) {
        id.clear();
        appendNumber(id, comment.parent);
        json.field("parent", id.view());
      }

      json.field("from", comment.from).field("to", comment.to).field("author", comment.author).field("state", stateName(shownState(comment, content.view())));
      if (!comment.sent_to.empty()) {
        json.field("to_label", comment.sent_to);
      }

      if (const auto sent = requestOf(comment)) {
        const auto& request = sent_[*sent];

        json.key("agent").open().field("pane", request.pane).field("generation", request.generation).flag("asked", request.purpose.view() == "ask").flag("ended", request.ended).field("changed", request.changed).close();
      }

      json.field("source", comment.source);
      appendSuggestion(memory_, json, comment, content.view());
      json.close();
    }

    json.closeArray();
    json.key("summary").open().field("hunks", session.order.size()).field("viewed", session.viewedCount()).field("pending", pending);
    appendBlockers(memory_, json, shown.comments);
    json.key("requests").raw(requestsOf(session.key.view(), shown.comments).view());
    if (session.partial) {
      json.flag("partial", true);
    }

    appendEvidence(json, session.evidence);
    json.close();
    json.close();
    pushEditor(result, pane, json.view());
    for (const auto& comment : shown.comments) {
      if (comment.path == path) {
        commentCard(session, shown, comment, threadFlagsOf(shown, comment), result);
      }
    }

    showing(pane, session, path);
  }

  // A thread shows as its root does.
  Byte Sessions::threadFlagsOf(const ShownFile& shown, const resources::review::sessions::StoredComment& comment) const {
    const auto root = comment.parent == 0 ? comment.id : comment.parent;

    for (const auto& first : shown.comments) {
      if (first.id == root) {
        return threadFlags(shown.pane, first, shownState(first, shown.content));
      }
    }

    return Byte{};
  }

  ReviewCommentState Sessions::shownState(const resources::review::sessions::StoredComment& comment, std::string_view content) noexcept {
    const bool changed = !content.empty() && comment.anchor_hash != 0 && linesHash(content, comment.from, comment.to) != comment.anchor_hash;
    const bool open = comment.state == ReviewCommentState::pending || comment.state == ReviewCommentState::sent || comment.state == ReviewCommentState::draft;

    return changed && open ? ReviewCommentState::outdated : comment.state;
  }

  std::string_view Sessions::stateName(ReviewCommentState state) noexcept {
    constexpr ds::Array<std::string_view, 8> names{"pending", "sent", "draft", "accepted", "dismissed", "outdated", "applied", "resolved"};

    return names[std::to_underlying(state)];
  }

  void Sessions::pushCard(std::uint64_t pane, NvimCard card, std::span<const Byte> document, ReviewResult& result) {
    card.size = static_cast<std::uint32_t>(document.size());

    // A card without a document is one part of size 0.
    for (bool more = true; more; more = card.offset < card.size) {
      const auto start = result.cards.size();

      card.bytes = document.subspan(card.offset, std::min<std::size_t>(document.size() - card.offset, NvimCard::chunk_bytes));
      result.cards.resize(start + Codec::encodedSize(card));
      static_cast<void>(Codec::encode(card, result.cards.viewMut().subspan(start)));
      result.card_ends.push(static_cast<std::uint32_t>(result.cards.size()));
      result.card_panes.push(pane);
      card.offset += static_cast<std::uint32_t>(card.bytes.size());
    }
  }

  void Sessions::commentCard(const Session& session, const ShownFile& shown, const resources::review::sessions::StoredComment& comment, Byte thread, ReviewResult& result) const {
    if (shown.pane == 0) {
      return;
    }

    const auto state = shownState(comment, shown.content);
    Text suggestion{memory_};
    Text anchored{memory_};
    Text removed{memory_};
    const auto facts = factsOf(memory_, comment.document, suggestion);
    const bool suggests = facts.suggests && comment.from != 0;

    // The removed side is only shown: as a comment's source, it is UTF-8 without control bytes.
    if (suggests && anchoredLines(shown.content, comment, anchored)) {
      static_cast<void>(cleanSource(anchored.view(), removed));
    }

    Text label{memory_};
    Text anchor{memory_};
    Text age{memory_};
    ds::Vec<std::uint8_t, ConcurrentMemory> document{memory_};
    const auto replies = static_cast<std::uint16_t>(std::ranges::count(shown.comments, comment.id, &resources::review::sessions::StoredComment::parent));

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

    const auto elapsed = shown.now > comment.created_at ? (shown.now - comment.created_at) / 1000 : 0;

    appendAge(elapsed, age);

    Byte flags = thread;

    document.resize(std::min((comment.document.size() + 3) / 4 * 3, ReviewWireLimits::document_bytes));

    const auto decoded = comment.document.empty() ? ds::none : base64::decode(comment.document, document.viewMut());

    if (decoded) {
      document.truncate(*decoded);
    } else {
      // The source's bytes go as they are.
      document.clear();
      document.extend(byteView(comment.source));
      flags |= NvimCard::plain;
    }

    // The file's extension names the language its suggestion is coloured in, when it names one.
    const auto extension = textAfter(comment.path, comment.path.find_last_of("./") + 1);

    pushCard(
        shown.pane,
        NvimCard{
            .pane_id = shown.pane,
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
            .actions = actionsOf(comment, state, suggests && !session.readonly && state != ReviewCommentState::applied),
            .replies = replies,
            .severity = facts.severity,
            .removed = removed.view(),
            .language = render::highlight::language(extension) == nullptr ? std::string_view{} : extension,
        },
        document.view(),
        result
    );

    if (comment.parent == 0) {
      threadAgentCard(shown.pane, comment, result);
    }
  }

  void Sessions::threadAgentCard(std::uint64_t pane, const resources::review::sessions::StoredComment& root, ReviewResult& result) const {
    NvimThreadAgent agent{.pane_id = pane, .id = root.id};

    if (const auto sent = requestOf(root)) {
      const auto& request = sent_[*sent];

      agent.agent = request.pane;
      agent.generation = request.generation;
      agent.flags = static_cast<Byte>((request.ended ? NvimThreadAgent::ended : 0U) | (request.purpose.view() == "ask" ? NvimThreadAgent::asked : 0U));
      agent.changed = static_cast<std::uint16_t>(std::min<std::uint32_t>(request.changed, std::numeric_limits<std::uint16_t>::max()));
    }

    const auto start = result.cards.size();

    result.cards.resize(start + Codec::encodedSize(agent));
    static_cast<void>(Codec::encode(agent, result.cards.viewMut().subspan(start)));
    result.card_ends.push(static_cast<std::uint32_t>(result.cards.size()));
    result.card_panes.push(pane);
  }

  ds::Option<std::size_t> Sessions::requestOf(const resources::review::sessions::StoredComment& root) const noexcept {
    if (root.parent != 0 || root.state == ReviewCommentState::resolved || root.state == ReviewCommentState::dismissed) {
      return ds::none;
    }

    for (std::size_t index = sent_.size(); index-- > 0;) {
      if (std::ranges::contains(sent_[index].threads.view(), root.id)) {
        return index;
      }
    }

    return ds::none;
  }

  Sessions::Text Sessions::requestsOf(std::string_view key, std::span<const resources::review::sessions::StoredComment> comments) const {
    JsonWriter json{memory_};

    json.openArray();
    for (std::size_t index = 0; index < sent_.size(); ++index) {
      const auto& request = sent_[index];
      const bool open = std::ranges::any_of(comments, [&](const resources::review::sessions::StoredComment& comment) {
        return requestOf(comment) == ds::Option<std::size_t>{index};
      });

      if (request.key.view() == key && (open || (request.threads.empty() && !request.ended))) {
        json.open().field("pane", request.pane).field("generation", request.generation).field("to", request.to.view()).field("purpose", request.purpose.view());
        json.flag("ended", request.ended).field("changed", request.changed).close();
      }
    }

    json.closeArray();
    return Text{memory_, json.view()};
  }

  void Sessions::withdrawCard(std::uint64_t pane, std::uint64_t id, std::uint64_t comment, ReviewResult& result) {
    if (pane == 0) {
      return;
    }

    pushCard(pane, NvimCard{.pane_id = pane, .kind = ReviewSlotKind::card, .id = id, .comment = comment}, {}, result);
  }

  void Sessions::showing(std::uint64_t pane, const Session& session, std::string_view path) {
    if (pane == 0) {
      return;
    }

    for (auto& shown : panes_.viewMut()) {
      if (shown.pane == pane) {
        shown.key.assign(session.key.view());
        shown.path.assign(path);
        return;
      }
    }

    ShownReview shown{memory_};

    shown.pane = pane;
    shown.key.assign(session.key.view());
    shown.path.assign(path);
    panes_.push(std::move(shown));
  }

  Sessions::ShownReview* Sessions::shownIn(std::uint64_t pane) noexcept {
    for (auto& shown : panes_.viewMut()) {
      if (shown.pane == pane) {
        return &shown;
      }
    }

    return nullptr;
  }

  Byte Sessions::threadFlags(std::uint64_t pane, const resources::review::sessions::StoredComment& root, ReviewCommentState state) const noexcept {
    const bool collapsed = state == ReviewCommentState::dismissed || state == ReviewCommentState::outdated || state == ReviewCommentState::resolved;
    Byte flags = 0;

    for (const auto& shown : panes_.view()) {
      if (shown.pane == pane) {
        flags = shown.open == root.id ? NvimCard::open : Byte{};
      }
    }

    return static_cast<Byte>(flags | (collapsed ? NvimCard::collapsed : 0U));
  }

  // The cards of thread `root` of the file the request's pane shows.
  void Sessions::threadCards(const Session& session, std::uint64_t root, const ReviewRequest& request, ReviewResult& result) {
    if (root == 0) {
      return;
    }

    const auto comments = store_.comments(session.key.view()).value();
    const auto found = std::ranges::find(comments, root, &resources::review::sessions::StoredComment::id);

    if (found == comments.end()) {
      return;
    }

    Text content{memory_};

    static_cast<void>(session.readContent(memory_, found->path, content));

    const ShownFile shown{.pane = request.pane, .comments = comments, .content = content.view(), .now = request.now};
    const auto flags = threadFlags(request.pane, *found, shownState(*found, content.view()));

    for (const auto& comment : comments) {
      if (comment.id == root || comment.parent == root) {
        commentCard(session, shown, comment, flags, result);
      }
    }
  }

  // The file every pane that shows review `key` is on, placed again.
  void Sessions::refreshPanes(const Session& session, std::uint64_t now, ReviewResult& result) {
    Text path{memory_};

    for (std::size_t index = 0; index < panes_.size(); ++index) { // NOLINT(modernize-loop-convert): tbc rejects a borrow of panes_ held across sendFile, which names the pane's file again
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
  void Sessions::render(std::string_view source, Text& document) {
    document.clear();
    if (program_.empty()) {
      return;
    }

    try {
      // What surrounds the sequence's body in what `telar render` prints: its introducer and end.
      constexpr std::size_t sequence_framing = 64;
      const ds::Array<std::string_view, 8> arguments{program_.view(), "render", "markdown", "--format", "native", "--width", "80", "-"};

      Command<ConcurrentMemory> command{memory_, Launch{.cwd = "/", .arguments = arguments.view()}, CommandPurpose::administration};
      CommandOutput<ConcurrentMemory> output{memory_, render::max_sequence_body + sequence_framing};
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

      bytes.resize(std::min((body.size() + 3) / 4 * 3, ReviewWireLimits::document_bytes));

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

  void Sessions::editor(const ReviewRequest& request, ReviewResult& result) {
    const auto parsed = JsonValue::parse(request.text.view());
    Text operation{memory_};
    Text key{memory_};
    Text path{memory_};

    if (!readText(parsed, "op", operation)) {
      throw Refusal{"The review was asked something it does not know."};
    }

    readText(parsed, "key", key);
    readText(parsed, "path", path);

    const auto asked = operation.view();

    if (asked == "open") {
      openReview(request, parsed, path.view(), result);
      return;
    }

    Session session{memory_};

    reopen(request, key.view(), session);
    if (asked == "file") {
      sendFile(session, request.pane, path.view(), request.now, result);
    } else if (asked == "complete") {
      complete(session, request.now, result);
    } else if (asked == "viewed") {
      markViewed(session, parsed, request, result);
    } else if (asked == "stage") {
      stage(session, parsed, request, result);
    } else if (asked == "comment") {
      addComment(session, parsed, request, result);
    } else if (asked == "delete" || asked == "accept" || asked == "dismiss" || asked == "resolve" || asked == "reopen") {
      judgeComment(session, parsed, asked, request, result);
    } else if (asked == "applied") {
      applied(session, parsed, request, result);
    } else if (asked == "fix" || asked == "review_agent") {
      pickAgent(session, parsed, asked, request, result);
    } else if (asked == "send" || asked == "new_agent" || asked == "new_reviewer") {
      deliver(session, parsed, asked, request, result);
    } else if (asked == "delivered") {
      delivered(session, parsed, request, result);
    } else if (asked == "open_thread") {
      openThread(session, parsed, request, result);
    } else {
      throw Refusal{"The review was asked something it does not know."};
    }
  }

  void Sessions::openReview(const ReviewRequest& request, const JsonValue& parsed, std::string_view path, ReviewResult& result) {
    Session session{memory_};
    Text source{memory_};
    Text cwd{memory_};

    readText(parsed, "source", source);
    readText(parsed, "cwd", cwd);
    resolve(request, cwd.empty() ? request.path.view() : cwd.view(), source.view(), session, {.open = true, .wanted = path});
    if (session.set.files().empty()) {
      notify(result, request.pane, "Nothing changed: there is nothing to review.", "info");
      return;
    }

    sendOpen(session, request.pane, path, result);
    // The file it opens follows, so the editor places it without asking; the rest is read next.
    if (const auto* shown = shownIn(request.pane)) {
      const Text opened{memory_, shown->path.view()};

      sendFile(session, request.pane, opened.view(), request.now, result);
    }

    if (session.partial) {
      JsonWriter next{memory_};

      next.open().field("op", "complete").field("key", session.key.view()).close();
      result.next.assign(next.view());
    }

    result.changed.assign(session.root.view());
  }

  void Sessions::markViewed(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    const auto id = readNumber(parsed, "id", true);

    if (id && session.indexOf(*id) != 0) {
      store_.markViewed(session.key.view(), *id, readFlag(parsed, "viewed")).value();
      session.viewed.clear();
      store_.viewed(session.key.view(), session.viewed).value();
    }

    refreshPanes(session, request.now, result);
  }

  // Deletes, accepts or dismisses a comment; resolves a thread, or opens it again as pending.
  void Sessions::judgeComment(Session& session, const JsonValue& parsed, std::string_view operation, const ReviewRequest& request, ReviewResult& result) {
    const auto id = readNumber(parsed, "id");
    if (!id || !owns(session, *id)) {
      throw Refusal{"No such comment in this review."};
    }

    if (operation == "delete") {
      deleteComment(session, *id, result);
    } else if (operation == "resolve" || operation == "reopen") {
      const auto comments = store_.comments(session.key.view()).value();
      const auto comment = std::ranges::find(comments, *id, &resources::review::sessions::StoredComment::id);
      const bool can = comment != comments.end() && (operation == "resolve" ? resolvable(*comment) : comment->state == ReviewCommentState::resolved);

      if (!can) {
        throw Refusal{operation == "resolve" ? "Only an open thread can be resolved." : "Only a resolved thread can be reopened."};
      }

      store_.setState(*id, operation == "resolve" ? ReviewCommentState::resolved : ReviewCommentState::pending, {}).value();
    } else {
      store_.setState(*id, operation == "accept" ? ReviewCommentState::pending : ReviewCommentState::dismissed, {}).value();
    }

    refreshPanes(session, request.now, result);
  }

  void Sessions::deleteComment(const Session& session, std::uint64_t id, ReviewResult& result) {
    std::uint64_t parent = 0;

    const auto kept = store_.comments(session.key.view()).value();

    for (const auto& comment : kept) {
      if (comment.id == id) {
        parent = comment.parent;
      }
    }

    store_.remove(id).value();
    for (const auto& shown : panes_.view()) {
      if (shown.key.view() == session.key.view()) {
        withdrawCard(shown.pane, parent == 0 ? id : parent, id, result);
      }
    }
  }

  // The editor put a suggestion in the buffer.
  void Sessions::applied(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    const auto id = readNumber(parsed, "id");
    Text suggestion{memory_};
    Text sent_to{memory_};
    bool suggests = false;

    const auto kept = store_.comments(session.key.view()).value();

    for (const auto& comment : kept) {
      if (id && comment.id == *id) {
        suggests = factsOf(memory_, comment.document, suggestion).suggests && comment.from != 0;
        sent_to.assign(comment.sent_to);
      }
    }

    if (session.readonly || !suggests) {
      throw Refusal{"No suggestion of this review has that id."};
    }

    store_.setState(*id, ReviewCommentState::applied, sent_to.view()).value();
    refreshPanes(session, request.now, result);
  }

  // Opens a thread: the window draws it whole in its panel, and the one open before in brief.
  void Sessions::openThread(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    const auto id = readNumber(parsed, "id");
    auto* shown = shownIn(request.pane);

    if (!id || shown == nullptr || !owns(session, *id)) {
      throw Refusal{"No such comment in this review."};
    }

    const auto closed = shown->open;

    shown->open = *id;
    if (closed != *id) {
      threadCards(session, closed, request, result);
    }

    threadCards(session, *id, request, result);
  }

  bool Sessions::owns(const Session& session, std::uint64_t id) {
    return std::ranges::contains(store_.comments(session.key.view()).value(), id, &resources::review::sessions::StoredComment::id);
  }

  // Stages or unstages one hunk: the patch is the runtime's own, from git's diff of the index,
  // never the editor's text, and is applied only while the hunk is still what was reviewed.
  void Sessions::stage(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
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
    resources::review::sessions::ChangeSet current{memory_};
    ds::Option<std::string_view> diff;

    if (unstage) {
      diff = git.run({"diff", "--cached", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "--", path.view()});
    } else {
      diff = git.run({"diff", "-z", "--raw", "--numstat", "-p", "-U0", "--histogram", "--inter-hunk-context=3", "--no-color", "--no-ext-diff", "--no-textconv", "--", path.view()});
    }

    // A file git does not track yet is staged whole, from its own lines.
    const auto* untracked = unstage ? nullptr : session.set.find(path.view());
    ds::String<ConcurrentMemory> patch{memory_};
    const bool changed = diff && current.parse(*diff) && hunkPatch(current, *id, patch);
    const bool whole = !changed && untracked != nullptr && untracked->status == ReviewStatus::added && session.set.hunks(*untracked).size() == 1 && session.set.hunks(*untracked)[0].id == *id && !session.isStaged(*id);

    if (whole && untracked != nullptr) {
      patchOf(session.set, *untracked, session.set.hunks(*untracked)[0], patch);
    } else if (!changed) {
      throw Refusal{unstage ? "That hunk is not staged as it is now; it was not unstaged." : "Hunk changed since; it was not staged."};
    }

    const bool applied = unstage ? git.apply({"apply", "--cached", "--unidiff-zero", "-R", "-"}, patch.view()) : git.apply({"apply", "--cached", "--unidiff-zero", "-"}, patch.view());
    if (!applied) {
      throw Refusal{"git could not apply that hunk to the index."};
    }

    static_cast<void>(load(session, {}));
    refreshPanes(session, request.now, result);
    notify(result, request.pane, unstage ? "Unstaged." : "Staged.", "info");
  }

  void Sessions::addComment(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    Text path{memory_};
    Text raw{memory_};
    Text source{memory_};
    Text document{memory_};
    Text content{memory_};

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

      store_.edit(*edit, source.view(), document.view()).value();
      refreshPanes(session, request.now, result);
      return;
    }

    auto first = static_cast<std::uint32_t>(readNumber(parsed, "from").valueOr(0));
    auto last = static_cast<std::uint32_t>(readNumber(parsed, "to").valueOr(first));
    const auto parent = readNumber(parsed, "parent").valueOr(0);

    static_cast<void>(session.readContent(memory_, path.view(), content));
    if (parent != 0) {
      bool known = false;

      const auto kept = store_.comments(session.key.view()).value();

      for (const auto& comment : kept) {
        if (comment.id == parent && comment.parent == 0) {
          first = comment.from;
          last = comment.to;
          known = true;
        }
      }

      if (!known) {
        throw Refusal{"No such thread in this review."};
      }
    }

    if (first == 0 || last < first) {
      throw Refusal{"A comment is on a line of the file."};
    }

    static_cast<void>(store_.add(
                                session.key.view(),
                                resources::review::sessions::StoredComment{
                                    .parent = parent,
                                    .path = path.view(),
                                    .from = first,
                                    .to = last,
                                    .author_kind = ReviewAuthor::you,
                                    .author = "you",
                                    .state = ReviewCommentState::pending,
                                    .created_at = request.now,
                                    .source = source.view(),
                                    .document = document.view(),
                                    .anchor_hash = linesHash(content.view(), first, last),
                                }
    )
            .value());
    refreshPanes(session, request.now, result);
  }

  // The agents a review can send to: those working in its worktree. For a review of a main
  // checkout, those inside it and not inside one of its linked worktrees.
  void Sessions::pickAgent(Session& session, const JsonValue& parsed, std::string_view operation, const ReviewRequest& request, ReviewResult& result) {
    const auto pending = pendingOf(session.key.view());
    const auto ask = parsed.field("ask");
    const bool asking = ask && ask->encoded().starts_with('{');

    if (operation == "fix" && !asking && pending == 0) {
      notify(result, request.pane, "No pending comments. <leader>rc writes one.", "info");
      return;
    }

    // A fresh session judges a change more fairly than its author, and one of another provider more
    // fairly still. A pull request's reviewer is only one of these: a running agent has a shell.
    const bool reviewing = operation == "review_agent";
    const bool restricted = reviewing && untrusted(session.source.view());
    ds::Vec<NewReviewer, ConcurrentMemory> fresh{memory_};
    Text root{memory_};

    realDirectory(session.root.view(), root);

    // Who wrote the change, as far as telar saw: an agent a turn of which kept a snapshot in the
    // worktree, or one working in it.
    const auto wrote = [&](std::string_view provider) {
      return std::ranges::any_of(request.agents.view(), [&](const ReviewAgent& agent) {
        return agent.provider.view() == provider && (keptIn(agent, root.view()) || inCheckout(memory_, request, session.root.view(), agent.directory.view()));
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

    pickerTitle(asking, operation, pending, title);
    json.open().field("kind", "agents").field("key", session.key.view()).field("title", title.view()).field("purpose", asking ? std::string_view{"ask"} : purposeOf(operation));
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

    const auto left_out = restricted ? 0 : appendAgentRows(memory_, json, request, session.root.view());

    json.closeArray().field("left_out", left_out);
    json.key("providers").openArray();
    if (!restricted) {
      for (const std::string_view provider : {"claude", "codex", "pi", "cursor", "opencode", "antigravity"}) {
        json.string(provider);
      }
    }

    json.closeArray().close();
    pushEditor(result, request.pane, json.view());
  }

  // Whether a turn of `agent` kept a snapshot of a file in the worktree at `root`.
  bool Sessions::keptIn(const ReviewAgent& agent, std::string_view root) const noexcept {
    return std::ranges::any_of(snapshots_.view(), [&](const Snapshot& snapshot) {
      return snapshot.pane == agent.pane && snapshot.generation == agent.generation && snapshot.root.view() == root;
    });
  }

  // The prompt of what is sent, and to whom: the runtime's thread types it into the agent's pane.
  void Sessions::deliver(Session& session, const JsonValue& parsed, std::string_view operation, const ReviewRequest& request, ReviewResult& result) {
    Text purpose{memory_};

    readText(parsed, "purpose", purpose);
    if (purpose.empty()) {
      purpose.assign("fix");
    }

    const bool reviewer = operation == "new_reviewer";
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

    if (operation == "new_agent" || reviewer) {
      newAgent(session, parsed, reviewer, delivery);
    } else {
      runningAgent(parsed, request, delivery);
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

  void Sessions::newAgent(const Session& session, const JsonValue& parsed, bool reviewer, ReviewDelivery& delivery) {
    Text provider{memory_};

    readText(parsed, "provider", provider);
    if (provider.empty() || provider.view().contains('/') || provider.view().starts_with('-')) {
      throw Refusal{"Pick a provider telar knows."};
    }

    if (reviewer && std::ranges::find(new_reviewers.view(), provider.view(), &NewReviewer::provider) == new_reviewers.view().end()) {
      throw Refusal{"telar cannot keep that agent to reading and commenting."};
    }

    if (reviewer && provider.view() == "claude") {
      restrictClaude(session, delivery);
    }

    if (reviewer && provider.view() == "pi") {
      restrictPi(session, delivery);
    }

    delivery.provider.assign(provider.view());
    delivery.program.assign(provider.view());
    delivery.directory.assign(session.root.view());
  }

  // Read, search and `telar review`. Under dontAsk a shell command runs only when an allow rule
  // names it or Claude Code judges it read-only inside the worktree (`git log`, `git diff`); one
  // that reads outside it, writes or reaches the network (`curl`), the web and MCP servers are
  // denied, never asked. It loads no settings file, whose allow rules could give it more, and its
  // file tools read nothing outside its worktree. Only the user's sign-in reaches it, as --settings.
  void Sessions::restrictClaude(const Session& session, ReviewDelivery& delivery) {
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

  // Pi has no allow rule for one command, so no shell at all: read, search, and the two tools of
  // telar's extension, which run `telar review` and keep its file tools in the worktree. No
  // extension, MCP server, skill, template or project file of its own loads; nor do AGENTS.md and
  // CLAUDE.md, written for the author, which a pull request may carry under a name telar does not
  // keep off disk.
  void Sessions::restrictPi(const Session& session, ReviewDelivery& delivery) {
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

  void Sessions::delivered(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result) {
    Text recipient{memory_};
    Text purpose{memory_};
    std::uint32_t count = 0;

    readText(parsed, "to", recipient);
    readText(parsed, "purpose", purpose);

    const auto ids = parsed.field("ids");

    if (ids) {
      ids->eachElement([&](const JsonValue& value) {
        if (const auto id = parseExact<std::uint64_t>(value.encoded()); id && owns(session, *id)) {
          store_.setState(*id, ReviewCommentState::sent, recipient.view()).value();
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

    message.append(recipient.view());
    message.push('.');

    if (const auto agent = readNumber(parsed, "agent").valueOr(0); agent != 0) {
      rememberSent(session, parsed, agent);
    }

    refreshPanes(session, request.now, result);
    notify(result, request.pane, message.view(), "info");
  }

  void Sessions::rememberSent(const Session& session, const JsonValue& parsed, std::uint64_t agent) {
    SentReview sent{memory_};

    sent.pane = agent;
    sent.generation = readNumber(parsed, "generation").valueOr(0);
    sent.key.assign(session.key.view());
    readText(parsed, "to", sent.to);
    readText(parsed, "purpose", sent.purpose);
    for (const auto& hunk : session.set.allHunks()) {
      sent.hunks.push(hunk.id);
    }

    if (const auto ids = parsed.field("ids")) {
      const auto comments = store_.comments(session.key.view()).value();

      ids->eachElement([&](const JsonValue& value) {
        const auto id = parseExact<std::uint64_t>(value.encoded()).valueOr(0);
        const auto found = std::ranges::find(comments, id, &resources::review::sessions::StoredComment::id);

        if (found == comments.end()) {
          return;
        }

        const auto root = found->parent == 0 ? found->id : found->parent;

        if (root != 0 && !std::ranges::contains(sent.threads.view(), root)) {
          sent.threads.push(root);
        }
      });
    }

    if (sent_.size() == kept_sent) {
      static_cast<void>(sent_.remove(0));
    }

    sent_.push(std::move(sent));
  }

  // An agent's turn ended: the hunks of the review sent to it that it changed since, on its card.
  // Each changed hunk has a new id, so the review shows it unseen.
  void Sessions::finished(const ReviewRequest& request, ReviewResult& result) {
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

    // Each request the turn answers ends with it: its threads' cards say what it changed.
    for (std::size_t index = 0; index < sent_.size(); ++index) { // NOLINT(modernize-loop-convert): reopen() and refreshPanes() read sent_ while it is held
      if (sent_[index].pane != pane || sent_[index].generation != generation || sent_[index].ended) {
        continue;
      }

      Session session{memory_};
      const Text key{memory_, sent_[index].key.view()};

      reopen(request, key.view(), session);

      std::uint32_t changed = 0;

      for (const auto& hunk : session.set.allHunks()) {
        changed += std::ranges::contains(sent_[index].hunks.view(), hunk.id) ? 0U : 1U;
      }

      sent_.atMut(index).ended = true;
      sent_.atMut(index).changed = changed;
      refreshPanes(session, request.now, result);
      if (changed == 0) {
        continue;
      }

      Text message{memory_};

      message.assign("Review again: ");
      appendNumber(message, changed);
      message.append(changed == 1 ? " hunk changed since" : " hunks changed since");
      result.notification.clear();
      encode(result.notification, Notification{NotificationBody{.level = NotificationLevel::success, .target = {.kind = NotificationTarget::Kind::review, .id = pane}, .title = sent_[index].to.view(), .message = message.view()}});
    }
  }

  // --- Turns.

  // An agent's tool wrote a file: its blob as the agent's turn leaves it, if the file is a
  // regular one inside a git worktree.
  void Sessions::wrote(const ReviewRequest& request) {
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
    if (lstatPath(real.view(), status) != 0 || !S_ISREG(status.st_mode)) {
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

  Sessions::AgentTurn& Sessions::turnOf(std::uint64_t pane, std::uint64_t generation) {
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
  void Sessions::keep(const AgentTurn& turn, std::string_view root, std::string_view path, std::string_view blob) { // NOLINT(bugprone-easily-swappable-parameters): the worktree, the file's path in it, then its blob, as a Snapshot holds them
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
  bool Sessions::turnsOf(const Session& session, const resources::review::sessions::ReviewFile& file, std::string_view content, ds::Vec<std::uint32_t, ConcurrentMemory>& turns) {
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

  void Sessions::promptHeader(const Session& session, std::string_view what, Text& out) {
    out.append(what);
    out.append(" on ");
    out.append(session.label.view());
    out.append(" in ");
    out.append(session.repository.empty() ? baseName(session.root.view()) : session.repository.view());
    out.append(" (");
    out.append(textPrefix(session.base.view(), short_commit));
    out.append("..");
    out.append(session.head_label.view());
    out.append(").\n");
  }

  // The hunk that holds lines `first_line` to `last_line`, with 3 lines of context from the file
  // around it; the lines alone with their context when no hunk holds them.
  void Sessions::hunkExcerpt(const Session& session, std::string_view path, std::uint32_t first_line, std::uint32_t last_line, Text& out) const {
    const auto* file = session.set.find(path);
    Text content{memory_};

    static_cast<void>(session.readContent(memory_, path, content));

    const resources::review::sessions::ReviewHunk* found = nullptr;

    if (file != nullptr) {
      for (const auto& hunk : session.set.hunks(*file)) {
        const auto last = hunk.new_count == 0 ? hunk.new_start + 1 : hunk.new_start + hunk.new_count - 1;

        if (last_line >= hunk.new_start && first_line <= last) {
          found = &hunk;
          break;
        }
      }
    }

    // Takes the excerpt per call: the hunk's lines go into it between calls.
    const auto context = [&content](Text& into, std::uint32_t first, std::uint32_t last) {
      for (auto line = first; line <= last && line != 0; ++line) {
        if (line > static_cast<std::uint32_t>(std::ranges::count(content.view(), '\n')) + 1) {
          break;
        }

        into.push(' ');
        into.append(lineOf(content.view(), line));
        into.push('\n');
      }
    };

    if (found == nullptr) {
      context(out, first_line > prompt_context ? first_line - prompt_context : 1, last_line + prompt_context);
      return;
    }

    const auto start = found->new_count == 0 ? found->new_start + 1 : found->new_start;
    const auto end = found->new_count == 0 ? found->new_start : found->new_start + found->new_count - 1;

    context(out, start > prompt_context ? start - prompt_context : 1, start - 1);
    for (const auto& line : session.set.lines(*found)) {
      constexpr ds::Array<char, 3> marks{' ', '-', '+'};

      out.push(marks[std::to_underlying(line.kind)]);
      out.append(session.set.text(line.text));
      out.push('\n');
    }

    context(out, end + 1, end + prompt_context);
  }

  void Sessions::fixPrompt(const Session& session, Text& out, ds::Vec<std::uint64_t, ConcurrentMemory>& sent) {
    out.clear();
    promptHeader(session, "Review comments", out);
    out.append("Address each comment. Change only what the comments ask for.\n");

    // The pending comments, in the order of their files in the review and their lines.
    Text excerpt{memory_};
    std::uint32_t number = 0;
    const auto comments = store_.comments(session.key.view()).value();

    for (const auto& file : session.set.files()) {
      const auto path = session.set.text(file.path);
      // By their place among the comments.
      ds::Vec<std::size_t, ConcurrentMemory> picked{memory_};

      for (std::size_t index = 0; index < comments.size(); ++index) {
        const auto& comment = comments[index];

        if (comment.path == path && comment.state == ReviewCommentState::pending && comment.author_kind == ReviewAuthor::you) {
          picked.push(index);
        }
      }

      std::ranges::stable_sort(picked.viewMut(), {}, [&](std::size_t index) {
        return comments[index].from;
      });

      for (const auto index : picked.view()) {
        const auto& comment = comments[index];

        excerpt.clear();
        hunkExcerpt(session, path, comment.from, comment.to, excerpt);

        const auto ticks = std::max<std::size_t>(3, longestTicks(excerpt.view()) + 1);

        out.push('\n');
        appendNumber(out, ++number);
        out.append(". ");
        out.append(path);
        out.push(':');
        appendNumber(out, comment.from);
        if (comment.to != comment.from) {
          out.push('-');
          appendNumber(out, comment.to);
        }

        out.push('\n');
        appendFence(out, ticks, "diff");
        out.append(excerpt.view());
        appendFence(out, ticks, "");
        out.append(comment.source);
        out.push('\n');
        sent.push(comment.id);
      }
    }

    out.append("\nWhen you finish, reply with what you changed for each numbered comment.\n");
  }

  void Sessions::reviewPrompt(const Session& session, Text& out) {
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

  void Sessions::askPrompt(const Session& session, const JsonValue& ask, const ReviewRequest& request, Text& out, ds::Vec<std::uint64_t, ConcurrentMemory>& sent) {
    Text path{memory_};
    Text question{memory_};
    Text clean{memory_};
    Text content{memory_};
    Text excerpt{memory_};

    readText(ask, "path", path);
    readText(ask, "question", question);

    const auto first = static_cast<std::uint32_t>(readNumber(ask, "from").valueOr(0));
    const auto last = static_cast<std::uint32_t>(readNumber(ask, "to").valueOr(first));

    if (session.set.find(path.view()) == nullptr || first == 0 || last < first || !cleanSource(question.view(), clean)) {
      throw Refusal{"Ask about lines of a file in this review, with a question."};
    }

    static_cast<void>(session.readContent(memory_, path.view(), content));
    Text document{memory_};

    render(clean.view(), document);

    // The question is kept as a comment of its own, so the answer has a thread to land in.
    const auto id = store_.add(
                              session.key.view(),
                              resources::review::sessions::StoredComment{
                                  .path = path.view(),
                                  .from = first,
                                  .to = last,
                                  .author_kind = ReviewAuthor::you,
                                  .author = "you",
                                  .state = ReviewCommentState::sent,
                                  .created_at = request.now,
                                  .source = clean.view(),
                                  .document = document.view(),
                                  .anchor_hash = linesHash(content.view(), first, last),
                              }
    )
                        .value();

    sent.push(id);
    out.clear();
    promptHeader(session, "A question", out);
    out.append("\n");
    out.append(path.view());
    out.push(':');
    appendNumber(out, first);
    if (last != first) {
      out.push('-');
      appendNumber(out, last);
    }

    excerpt.clear();
    for (auto line = first; line <= last; ++line) {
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
    hunkExcerpt(session, path.view(), first, last, excerpt);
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

  void Sessions::query(const ReviewRequest& request, ReviewResult& result) {
    Session session{memory_};

    resolve(request, request.path.view(), request.source.view(), session, {});

    const auto files = session.set.files();
    ds::Vec<ReviewFileRow, ConcurrentMemory> file_rows{memory_};
    ds::Vec<ReviewHunkRow, ConcurrentMemory> hunk_rows{memory_};
    ds::Vec<ReviewCommentRow, ConcurrentMemory> comment_rows{memory_};
    const auto comments = store_.comments(session.key.view()).value();
    ds::Vec<std::string_view, ConcurrentMemory> blockers{memory_};

    blockerPaths(memory_, comments, blockers);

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

  // A reply goes on its thread's lines, in the thread's first comment.
  void Sessions::replyTo(const Session& session, const ReviewRequest& request, Text& path, resources::review::sessions::StoredComment& stored) {
    bool known = false;

    const auto kept = store_.comments(session.key.view()).value();

    for (const auto& comment : kept) {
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
  }

  // A comment an agent or a script files: a draft, on lines a hunk of the change set holds or
  // the context around it, on a hunk, on the whole review, or a reply. It can only add text.
  void Sessions::comment(const ReviewRequest& request, ReviewResult& result) {
    Session session{memory_};
    Text source{memory_};
    Text content{memory_};

    resolve(request, request.path.view(), request.source.view(), session, {});
    if (request.text.size() > ReviewWireLimits::comment_bytes) {
      throw Refusal{"A comment holds at most 16 KiB."};
    }

    if (!cleanSource(request.text.view(), source)) {
      throw Refusal{"An empty comment, or one that is not UTF-8, is not filed."};
    }

    resources::review::sessions::StoredComment stored{
        .author_kind = request.target == ReviewCommentTarget::reply ? ReviewAuthor::agent : ReviewAuthor::reviewer,
        .author = request.author.empty() ? std::string_view{"agent"} : request.author.view(),
        .author_pane = request.author_pane,
        .state = ReviewCommentState::draft,
        .created_at = request.now,
        .source = source.view(),
    };

    Text path{memory_};

    if (request.target == ReviewCommentTarget::reply) {
      replyTo(session, request, path, stored);
    } else if (request.target != ReviewCommentTarget::global) {
      const auto* file = session.set.find(request.file.view());
      if (file == nullptr) {
        throw Refusal{"That file is not in this review."};
      }

      path.assign(request.file.view());

      const auto held = heldHunk(session.set, *file, request);
      if (!held) {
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
    if (!path.empty() && session.readContent(memory_, path.view(), content)) {
      stored.anchor_hash = linesHash(content.view(), stored.from, stored.to);
    }

    Text document{memory_};

    render(source.view(), document);
    stored.document = document.view();

    const auto id = store_.add(session.key.view(), stored).value();

    encode(result.reply, ReviewCommented{.request_id = request.request_id, .id = id});
    remember(session);
    refreshPanes(session, request.now, result);
  }

}
