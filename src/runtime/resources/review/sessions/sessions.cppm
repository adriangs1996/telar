// The review worker: one thread that owns the change sets, review.db and the child processes a
// review runs (git through HardenedGit, `telar render`), and answers what the editor and the
// clients ask of a review.
export module telar.runtime.resources.review.sessions;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.base.text.json;
import telar.tbc;
import telar.vocabulary;
import telar.runtime.resources.review.sessions.change_set;
import telar.runtime.resources.review.sessions.database;
import telar.wire.vocabulary;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  enum class ReviewSourceKind : std::uint8_t {
    uncommitted,
    worktree,
    range,
    pull,
  };

  // A source as written: `uncommitted` (or nothing), `worktree:NAME`, `A..B`, or `pr:N`.
  struct ReviewSource {
    ReviewSourceKind kind = ReviewSourceKind::uncommitted;
    std::string_view name;
    std::string_view from;
    std::string_view to;
  };

  // None for a source of no known form, or one that names a rev git would take for an option.
  [[nodiscard]] ds::Option<ReviewSource> parseReviewSource(std::string_view text) noexcept;

  // The path an agent's tool line (`» Edit src/main.cpp`) names when its tool writes files;
  // empty for any other tool, a shell's included.
  [[nodiscard]] std::string_view writtenPath(std::string_view event) noexcept;

  // What the runtime's thread knows that a request needs: the worktrees telar made, and the agents.
  struct ReviewWorktree {
    explicit ReviewWorktree(ConcurrentMemory& memory);

    ds::String<ConcurrentMemory> path;
    ds::String<ConcurrentMemory> branch;
    ds::String<ConcurrentMemory> title;
    // The branch it was made from; empty when telar does not know it.
    ds::String<ConcurrentMemory> base;
  };

  struct ReviewAgent {
    explicit ReviewAgent(ConcurrentMemory& memory);

    std::uint64_t pane = 0;
    std::uint64_t generation = 0;
    ds::String<ConcurrentMemory> provider;
    // As `telar agent` names it: ready, working, blocked, done…
    ds::String<ConcurrentMemory> status;
    ds::String<ConcurrentMemory> directory;
    ds::String<ConcurrentMemory> last_event;
  };

  // Whether a shell's command line builds or tests: one of its commands, between `&&`, `||`, `;`
  // and `|`, past `NAME=value` words, `time` and `env`, starts with a word of a fixed list, as
  // `make`, `ctest`, `cmake --build` or `cargo test`.
  [[nodiscard]] bool buildsOrTests(std::string_view command) noexcept;

  // The last build or test command a pane's shell ran, as the runtime's thread found it.
  struct ReviewCommand {
    explicit ReviewCommand(ConcurrentMemory& memory);

    ds::String<ConcurrentMemory> command;
    // Where it ran.
    ds::String<ConcurrentMemory> directory;
    std::int32_t exit_code = 0;
    // When it finished, in milliseconds since the epoch.
    std::uint64_t finished = 0;
  };

  enum class ReviewRequestKind : std::uint8_t {
    // What `telar.review` sent: `text` is its JSON.
    editor,
    // A client's QueryReview.
    query,
    // A client's ReviewComment.
    comment,
    // The runtime delivered a prompt: `text` is the JSON of what was sent.
    delivered,
    // An agent's turn ended: `text` is `{"pane":…,"generation":…}`.
    finished,
    // An agent's tool wrote a file: `text` is `{"pane":…,"generation":…}`, `path` the pane's
    // directory and `file` the path the tool named.
    wrote,
  };

  struct ReviewRequest {
    explicit ReviewRequest(ConcurrentMemory& memory);

    ReviewRequestKind kind = ReviewRequestKind::editor;
    // The editor pane that asked, or zero.
    std::uint64_t pane = 0;
    // The client that asked, and its request.
    std::uint64_t client = 0;
    std::uint64_t request_id = 0;
    ds::String<ConcurrentMemory> text;
    // The directory the review is asked from: the pane's, or the query's path.
    ds::String<ConcurrentMemory> path;
    ds::String<ConcurrentMemory> source;
    // A ReviewComment's target.
    ReviewCommentTarget target = ReviewCommentTarget::lines;
    ds::String<ConcurrentMemory> file;
    std::uint32_t from = 0;
    std::uint32_t to = 0;
    std::uint64_t reply_to = 0;
    std::uint64_t author_pane = 0;
    ds::String<ConcurrentMemory> author;
    ds::Vec<ReviewWorktree, ConcurrentMemory> worktrees;
    ds::Vec<ReviewAgent, ConcurrentMemory> agents;
    // One for each pane whose shell built or tested.
    ds::Vec<ReviewCommand, ConcurrentMemory> commands;
    // The current time, in milliseconds since the epoch.
    std::uint64_t now = 0;
  };

  // A prompt the runtime's thread types into an agent's pane, addressed by its generation.
  struct ReviewDelivery {
    explicit ReviewDelivery(ConcurrentMemory& memory);

    std::uint64_t pane = 0;
    std::uint64_t generation = 0;
    ds::String<ConcurrentMemory> text;
    // A new agent to start instead, in a tab of `directory`: the provider's program and the prompt.
    ds::String<ConcurrentMemory> program;
    ds::String<ConcurrentMemory> directory;
    // What goes between the program and the prompt: a new reviewer's restrictions.
    ds::Vec<ds::String<ConcurrentMemory>, ConcurrentMemory> arguments;
    // The JSON the runtime hands back as a `delivered` request once it is sent.
    ds::String<ConcurrentMemory> receipt;
    ds::String<ConcurrentMemory> provider;
  };

  struct ReviewResult {
    explicit ReviewResult(ConcurrentMemory& memory);

    // The editor pane that asked, or zero.
    std::uint64_t pane = 0;
    // What to hand `__telar_review`, each a JSON object, one after another: `editor_ends` says
    // where each ends, and `editor_panes` whose editor it goes to.
    ds::Vec<char, ConcurrentMemory> editor;
    ds::Vec<std::uint32_t, ConcurrentMemory> editor_ends;
    ds::Vec<std::uint64_t, ConcurrentMemory> editor_panes;
    // NvimCard messages, encoded one after another: `card_ends` says where each ends, and
    // `card_panes` whose client it goes to.
    ds::Vec<Byte, ConcurrentMemory> cards;
    ds::Vec<std::uint32_t, ConcurrentMemory> card_ends;
    ds::Vec<std::uint64_t, ConcurrentMemory> card_panes;
    // The client's reply, encoded; empty when none.
    std::uint64_t client = 0;
    ds::Vec<Byte, ConcurrentMemory> reply;
    // The worktree whose review changed, for ReviewChanged; empty when none did.
    ds::String<ConcurrentMemory> changed;
    ds::Option<ReviewDelivery> delivery;
    // What the editor pane `pane` asks next, as `telar.review` would: the rest of a review an `open`
    // answered in part; empty when none.
    ds::String<ConcurrentMemory> next;
    // A Notification for every window, encoded; empty when none.
    ds::Vec<Byte, ConcurrentMemory> notification;
  };

  // What a review service is made with.
  struct ReviewOptions {
    // review.db's path, or `:memory:`.
    const char* database = nullptr;
    // The `telar` that renders comments.
    std::string_view program;
    // The config.lua whose `runtime.review.flags` flag files, empty for none, and its profile selected.
    std::string_view configuration;
    std::string_view profile;
    // Where telar keeps its own files, where a new Pi reviewer's extension is written.
    std::string_view data_home;
  };

  class Sessions {
  public:
    using Request = ReviewRequest;
    using Result = ReviewResult;

    Sessions(ConcurrentMemory& memory, const ReviewOptions& options);

    [[nodiscard]] ReviewResult observe(const ReviewRequest& request) noexcept;
    void stop() noexcept;

    // The comments `telar render` rendered, and the files whose hunks git diffed, for the tests.
    [[nodiscard]] std::uint64_t rendered() const noexcept;
    [[nodiscard]] std::uint64_t diffed() const noexcept;

  private:
    struct Session;
    using Text = ds::String<ConcurrentMemory>;

    // A review the editor was handed the key of: only those are answered.
    struct KnownReview {
      explicit KnownReview(ConcurrentMemory& memory);

      Text key;
      Text root;
      Text source;
    };

    // The review and file an editor pane shows.
    struct ShownReview {
      explicit ShownReview(ConcurrentMemory& memory);

      std::uint64_t pane = 0;
      Text key;
      Text path;
      // The thread `]t`, the cursor or a click opened.
      std::uint64_t open = 0;
    };

    // A review sent to an agent: the hunks it had then, to count what the agent changed since,
    // and the threads it holds, whose cards show the agent until the person closes them.
    struct SentReview {
      explicit SentReview(ConcurrentMemory& memory);

      std::uint64_t pane = 0;
      std::uint64_t generation = 0;
      Text key;
      // Who it went to, as the person was told: `codex · pane 7`.
      Text to;
      ds::Vec<std::uint64_t, ConcurrentMemory> hunks;
      // The first comment of each thread sent.
      ds::Vec<std::uint64_t, ConcurrentMemory> threads;
      // fix, ask or review: a question is answered with a reply.
      Text purpose;
      // The agent's turn ended, and changed this many hunks.
      bool ended = false;
      std::uint32_t changed = 0;
    };

    // The blob of a file as an agent's turn last wrote it, kept in its repository's object
    // database, where `git gc` prunes it.
    struct Snapshot {
      explicit Snapshot(ConcurrentMemory& memory);

      std::uint64_t pane = 0;
      std::uint64_t generation = 0;
      std::uint32_t turn = 0;
      // The repository's root, resolved, and the file's path in it.
      Text root;
      Text path;
      Text blob;
    };

    // An agent's turn, counted from one as its turns end.
    struct AgentTurn {
      std::uint64_t pane = 0;
      std::uint64_t generation = 0;
      std::uint32_t number = 1;
    };

    // The flags of a change set, by the hash of what they were raised from: the configuration and
    // every file's path, status, modes and hunks.
    struct KnownFlags {
      explicit KnownFlags(ConcurrentMemory& memory);

      std::uint64_t hash = 0;
      Text names;
    };

    // The section `git diff -p` wrote for one file, by what names the file's content: its raw
    // record, its paths and, for a file of the worktree git did not hash, its stat.
    struct CachedHunks {
      explicit CachedHunks(ConcurrentMemory& memory);

      std::uint64_t hash = 0;
      Text key;
      Text section;
    };

    static constexpr std::size_t kept_flags = 8;
    static constexpr std::size_t kept_snapshots = 256;
    static constexpr std::size_t kept_turns = 64;
    static constexpr std::size_t kept_sent = 32;

    void answer(const ReviewRequest& request, ReviewResult& result);
    void fail(const ReviewRequest& request, ReviewResult& result, FailureCode code, const char* message);
    void editor(const ReviewRequest& request, ReviewResult& result);
    void query(const ReviewRequest& request, ReviewResult& result);
    void comment(const ReviewRequest& request, ReviewResult& result);
    void finished(const ReviewRequest& request, ReviewResult& result);
    void wrote(const ReviewRequest& request);

    [[nodiscard]] AgentTurn& turnOf(std::uint64_t pane, std::uint64_t generation);
    void keep(const AgentTurn& turn, std::string_view root, std::string_view path, std::string_view blob);
    // The turn whose snapshot first holds each of the file's hunks, by its place in the file, zero
    // for none; false when no agent's write in the session's worktree is kept.
    [[nodiscard]] bool turnsOf(const Session& session, const sessions::ReviewFile& file, std::string_view content, ds::Vec<std::uint32_t, ConcurrentMemory>& turns);

    // An open reads one file's hunks, `wanted` or the lens's first, and answers at once; every
    // other request reads them all.
    struct Reading {
      bool open = false;
      std::string_view wanted;
    };

    void resolve(const ReviewRequest& request, std::string_view directory, std::string_view written, Session& session, Reading reading);
    // Where a review of each kind of source starts and what its head is called; `root` becomes
    // the worktree reviewed.
    void basePull(std::string_view number, Text& root, Session& session);
    void baseWorktree(const ReviewRequest& request, std::string_view name, Text& root, Session& session);
    void baseCommits(const ReviewSource& source, std::string_view root, Session& session);
    // False when an open read one file and cannot tell where the first unseen hunk is.
    [[nodiscard]] bool load(Session& session, Reading reading);
    // What a load knows of each file it listed: its key, and its hunks' section once found.
    struct Listing;
    // Finds each file's section among the kept ones, and counts those it misses; only file `only`
    // is looked for when there is one.
    void lookUp(const Session& session, ds::Option<std::uint32_t> only, Listing& listing) const;
    // The kept section of key `key`, by its place among them.
    [[nodiscard]] ds::Option<std::uint32_t> cachedHunks(std::string_view key) const noexcept;
    // The git diff of the files missing, and their sections paired with them, from what it wrote.
    static void diffArguments(tbc::ref_a<Session> session, const Listing& listing, tbc::mut_a<ds::Vec<std::string_view, ConcurrentMemory>> arguments);
    static void pairSections(const Session& session, Listing& listing);
    // Keeps the sections of `diff` that may be kept, the oldest evicted past the cap.
    void cacheHunks(const Listing& listing, std::string_view diff);
    void appendSections(const Listing& listing, std::string_view written, Text& combined) const;
    void arrange(Session& session);
    void evidence(const ReviewRequest& request, Session& session);
    // Raises the configuration's flags on the session's files, once for each change set.
    void flag(Session& session);
    void remember(const Session& session);
    void reopen(const ReviewRequest& request, std::string_view key, Session& session);
    [[nodiscard]] std::uint32_t pendingOf(std::string_view key);
    [[nodiscard]] bool owns(const Session& session, std::uint64_t id);

    void notify(ReviewResult& result, std::uint64_t pane, std::string_view message, std::string_view level);
    void sendOpen(const Session& session, std::uint64_t pane, std::string_view wanted, ReviewResult& result);
    // The totals and file list of a review read whole, to every pane that shows it, and their files
    // placed again with each hunk's index in the whole review.
    void complete(const Session& session, std::uint64_t now, ReviewResult& result);
    void sendFile(const Session& session, std::uint64_t pane, std::string_view path, std::uint64_t now, ReviewResult& result);
    void refreshPanes(const Session& session, std::uint64_t now, ReviewResult& result);
    void showing(std::uint64_t pane, const Session& session, std::string_view path);

    // What the cards of a file a pane shows are made of: the review's comments, the file as it is
    // now, and the time.
    struct ShownFile {
      std::uint64_t pane = 0;
      std::span<const sessions::StoredComment> comments;
      std::string_view content;
      std::uint64_t now = 0;
    };

    // How pane `pane` shows thread `root`, in NvimCard flags: open, collapsed.
    [[nodiscard]] Byte threadFlags(std::uint64_t pane, const sessions::StoredComment& root, ReviewCommentState state) const noexcept;
    // The flags of the thread `comment` is in, as the file's pane shows it.
    [[nodiscard]] Byte threadFlagsOf(const ShownFile& shown, const sessions::StoredComment& comment) const;
    void threadCards(const Session& session, std::uint64_t root, const ReviewRequest& request, ReviewResult& result);
    [[nodiscard]] ShownReview* shownIn(std::uint64_t pane) noexcept;
    static ReviewCommentState shownState(const sessions::StoredComment& comment, std::string_view content) noexcept;
    static std::string_view stateName(ReviewCommentState state) noexcept;

    // Each part of `card` with `document`, as NvimCard sends it: one message for a card without one.
    static void pushCard(std::uint64_t pane, NvimCard card, std::span<const Byte> document, ReviewResult& result);
    // The shown file's content shows the lines a suggestion replaces.
    void commentCard(const Session& session, const ShownFile& shown, const sessions::StoredComment& comment, Byte thread, ReviewResult& result) const;
    // The thread's agent follows the card of `root`, in its lane: none clears the one the card showed.
    void threadAgentCard(std::uint64_t pane, const sessions::StoredComment& root, ReviewResult& result) const;
    // The last request that sent the thread of `root`, while the person keeps it open.
    [[nodiscard]] ds::Option<std::size_t> requestOf(const sessions::StoredComment& root) const noexcept;
    // The requests of review `key` the person still waits on: a thread of each is open, or, for
    // a review, the agent's turn goes on. For the editor's status line.
    [[nodiscard]] Text requestsOf(std::string_view key, std::span<const sessions::StoredComment> comments) const;
    static void withdrawCard(std::uint64_t pane, std::uint64_t id, std::uint64_t comment, ReviewResult& result);
    void render(std::string_view source, Text& document);

    void openReview(const ReviewRequest& request, const JsonValue& parsed, std::string_view path, ReviewResult& result);
    void markViewed(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result);
    void judgeComment(Session& session, const JsonValue& parsed, std::string_view operation, const ReviewRequest& request, ReviewResult& result);
    // Removes comment `id` and withdraws its card from every pane that shows the review.
    void deleteComment(const Session& session, std::uint64_t id, ReviewResult& result);
    void applied(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result);
    void openThread(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result);
    void stage(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result);
    void addComment(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result);
    void pickAgent(Session& session, const JsonValue& parsed, std::string_view operation, const ReviewRequest& request, ReviewResult& result);
    void deliver(Session& session, const JsonValue& parsed, std::string_view operation, const ReviewRequest& request, ReviewResult& result);
    // Who a delivery to a new agent goes to: the provider picked, kept to reading and commenting
    // when it is a new reviewer.
    void newAgent(const Session& session, const JsonValue& parsed, bool reviewer, ReviewDelivery& delivery);
    void restrictClaude(const Session& session, ReviewDelivery& delivery);
    void restrictPi(const Session& session, ReviewDelivery& delivery);
    [[nodiscard]] bool keptIn(const ReviewAgent& agent, std::string_view root) const noexcept;
    void replyTo(const Session& session, const ReviewRequest& request, Text& path, sessions::StoredComment& stored);
    void delivered(Session& session, const JsonValue& parsed, const ReviewRequest& request, ReviewResult& result);
    // The hunks `agent` is handed, to count once its turn ends the ones it changed, and the
    // threads, whose cards show it from now on.
    void rememberSent(const Session& session, const JsonValue& parsed, std::uint64_t agent);
    static void promptHeader(const Session& session, std::string_view what, Text& out);
    void hunkExcerpt(const Session& session, std::string_view path, std::uint32_t first_line, std::uint32_t last_line, Text& out) const;
    void fixPrompt(const Session& session, Text& out, ds::Vec<std::uint64_t, ConcurrentMemory>& sent);
    static void reviewPrompt(const Session& session, Text& out);
    void askPrompt(const Session& session, const JsonValue& ask, const ReviewRequest& request, Text& out, ds::Vec<std::uint64_t, ConcurrentMemory>& sent);

    ConcurrentMemory& memory_;
    ds::String<ConcurrentMemory> program_;
    ds::String<ConcurrentMemory> configuration_;
    ds::String<ConcurrentMemory> profile_;
    ds::String<ConcurrentMemory> data_home_;
    ds::Vec<KnownFlags, ConcurrentMemory> flags_;
    // The oldest first, at most ReviewLimits::cached_hunk_bytes of them.
    ds::Vec<CachedHunks, ConcurrentMemory> hunks_;
    std::size_t hunk_bytes_ = 0;
    sessions::Database store_;
    ds::Vec<KnownReview, ConcurrentMemory> sessions_;
    ds::Vec<ShownReview, ConcurrentMemory> panes_;
    // shortcut: kept in memory, so a runtime restart forgets what was sent, keep it in review.db if that matters.
    ds::Vec<SentReview, ConcurrentMemory> sent_;
    // shortcut: kept in memory, so a runtime restart forgets which turn wrote what, keep it in review.db if that matters.
    ds::Vec<Snapshot, ConcurrentMemory> snapshots_;
    ds::Vec<AgentTurn, ConcurrentMemory> turns_;
    std::uint64_t rendered_ = 0;
    std::uint64_t diffed_ = 0;
    std::atomic<bool> stopping_{false};
  };

}
