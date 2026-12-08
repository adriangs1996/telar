// What changed between two states of a repository, as git's diff says, read into hunks a review
// shows: which files, in which group, and each hunk's lines and stable id.
export module telar.runtime.resources.review.sessions.change_set;

import std;
import telar.base.memory.allocators;
import telar.base.ds;
import telar.wire.review;

export namespace telar::runtime::resources::review::sessions {

  struct ReviewLimits {
    // The files one change set lists; past it the set says it was cut.
    static constexpr std::size_t files = 1024;
    // The bytes of one file's hunks; a file past it shows none, and says so.
    static constexpr std::size_t file_hunk_bytes = std::size_t{256} * 1024;
    // The bytes of the whole diff one change set reads.
    static constexpr std::size_t diff_bytes = std::size_t{16} * 1024 * 1024;
    // The bytes of the files' hunks kept between requests, by the content they were read from.
    static constexpr std::size_t cached_hunk_bytes = diff_bytes;
    // The bytes of the paths one git diff names; past it, the diff reads every file.
    static constexpr std::size_t pathspec_bytes = std::size_t{64} * 1024;
    // A line longer than this is not compared word by word.
    static constexpr std::size_t word_line_bytes = 512;
    // The unchanged lines that keep two runs of changes in one hunk.
    static constexpr std::uint32_t inter_hunk_context = 3;
    // The lines that are not blank a block needs to be taken for a move.
    static constexpr std::uint32_t moved_lines = 3;
  };

  // A piece of a change set's text.
  struct ReviewText {
    std::uint32_t offset = 0;
    std::uint32_t size = 0;
  };

  enum class ReviewLineKind : std::uint8_t {
    context,
    removed,
    added,
  };

  struct ReviewLine {
    ReviewLineKind kind = ReviewLineKind::context;
    // False for a last line the file does not end with a newline.
    bool newline = true;
    ReviewText text;
  };

  // A hunk as `git diff -U0` writes it, with the unchanged lines that join two runs of changes
  // inside it. Its id hashes the file's path and its lines, never their numbers, so a hunk that
  // only moves keeps it.
  struct ReviewHunk {
    std::uint64_t id = 0;
    std::uint32_t old_start = 0;
    std::uint32_t old_count = 0;
    std::uint32_t new_start = 0;
    std::uint32_t new_count = 0;
    std::uint32_t first_line = 0;
    std::uint32_t line_count = 0;
    // Its removed and added lines hold the same bytes once every space is left out.
    bool whitespace = false;
  };

  // A block of at least ReviewLimits::moved_lines lines that are not blank, removed in one place
  // and added unchanged, but for the spaces around each line, in another: one move, seen from
  // one side. `line` is where the other side is in `path`: its new line for the side that
  // removed it, its old line for the side that added it.
  struct ReviewMove {
    // Its hunk among allHunks(), and its lines among the hunk's.
    std::uint32_t hunk = 0;
    std::uint32_t first_line = 0;
    std::uint32_t line_count = 0;
    bool removed = false;
    ReviewText path;
    std::uint32_t line = 0;
  };

  struct ReviewFile {
    ReviewText path;
    // Where a renamed file was; empty for the others.
    ReviewText old_path;
    // Its raw record, `:old-mode new-mode old-blob new-blob status`: with its paths, what names
    // its content, so its hunks.
    ReviewText record;
    ReviewStatus status = ReviewStatus::modified;
    ReviewGroup group = ReviewGroup::code;
    std::uint32_t added = 0;
    std::uint32_t removed = 0;
    bool binary = false;
    // Listed, never diffed: binary, generated, or marked -diff.
    bool folded = false;
    // Its hunks passed ReviewLimits::file_hunk_bytes, and were dropped.
    bool too_large = false;
    std::uint32_t first_hunk = 0;
    std::uint32_t hunk_count = 0;
    // Its mode before and after, as git's raw record says it; zero where it has none.
    std::uint32_t old_mode = 0;
    std::uint32_t new_mode = 0;
    // The names of the flags the configuration raised on it, separated by spaces.
    ReviewText flags;
    std::uint32_t flag_count = 0;
  };

  // A run of changed lines inside a hunk: the lines it removed and the new lines that took their
  // place, from `new_start`, counted from one. A run that only removes sits after `new_start - 1`.
  struct ReviewRun {
    std::uint32_t first_line = 0;
    std::uint32_t removed = 0;
    std::uint32_t added = 0;
    std::uint32_t new_start = 0;
  };

  // A changed piece of one line, in bytes from its start.
  struct ReviewWord {
    // Its line among the hunk's lines.
    std::uint32_t line = 0;
    std::uint32_t from = 0;
    std::uint32_t to = 0;
  };

  class ChangeSet {
  public:
    explicit ChangeSet(ConcurrentMemory& memory);

    void clear() noexcept;

    // Reads what `git diff -z --raw --numstat -p -U0` wrote, or the same without `--numstat`, when
    // the hunks' lines count what each file added and removed. False when it is not that.
    bool parse(std::string_view output);

    // A file git does not track yet, all of whose lines are new.
    void addUntracked(std::string_view path, std::string_view content);

    // Puts each file in its group, and folds binary files and those `folded` names: paths git's
    // attributes mark generated or -diff.
    void classify(std::span<const std::string_view> folded);

    // Sets the flags of file `file`: names, each ended by a newline.
    void flag(std::size_t file, std::string_view names, std::uint32_t count);

    // Flagged files first, the most flags first; then code, tests, docs and folded; by path within
    // a group.
    void order();

    // Finds the blocks of lines moved within the files' hunks, once the files are classified.
    // shortcut: a block is a whole run of removed or added lines, so a block moved inside a larger
    // change is not found; hash windows of lines if that matters.
    void findMoves();

    [[nodiscard]] std::string_view text(ReviewText piece) const noexcept;
    [[nodiscard]] std::span<const ReviewFile> files() const noexcept;
    [[nodiscard]] std::span<const ReviewHunk> hunks(const ReviewFile& file) const noexcept;
    [[nodiscard]] std::span<const ReviewHunk> allHunks() const noexcept;
    [[nodiscard]] std::span<const ReviewLine> lines(const ReviewHunk& hunk) const noexcept;
    // The moves seen from `hunk`, one of allHunks(), by their first line.
    [[nodiscard]] std::span<const ReviewMove> moves(const ReviewHunk& hunk) const noexcept;
    [[nodiscard]] const ReviewFile* find(std::string_view path) const noexcept;
    [[nodiscard]] bool truncated() const noexcept;
    [[nodiscard]] std::uint32_t added() const noexcept;
    [[nodiscard]] std::uint32_t removed() const noexcept;

  private:
    ReviewText keep(std::string_view piece);
    struct Patch;

    bool parseRaw(std::string_view& output);
    // False when the output holds no counts.
    bool parseCounts(std::string_view& output);
    bool parsePatch(std::string_view patch, bool count);
    [[nodiscard]] bool keeps(const Patch& read) const noexcept;
    void closeHunk(Patch& read);
    void startFile(Patch& read);
    bool startHunk(Patch& read, std::string_view text);
    // Reads `text` as a line of the hunk read; false when it is not one.
    bool hunkLine(Patch& read, std::string_view text);
    void finishHunk(std::size_t file, ReviewHunk& hunk, std::uint64_t path_hash);

    ConcurrentMemory& memory_;
    ds::Vec<char, ConcurrentMemory> text_;
    ds::Vec<ReviewFile, ConcurrentMemory> files_;
    ds::Vec<ReviewHunk, ConcurrentMemory> hunks_;
    ds::Vec<ReviewLine, ConcurrentMemory> lines_;
    ds::Vec<ReviewMove, ConcurrentMemory> moves_;
    bool truncated_ = false;
  };

  // The group a path belongs in by its name alone.
  [[nodiscard]] ReviewGroup groupOf(std::string_view path) noexcept;

  // As the editor, the configuration's flags and `telar review --json` name them.
  [[nodiscard]] std::string_view groupName(ReviewGroup group) noexcept;
  [[nodiscard]] std::string_view statusName(ReviewStatus status) noexcept;

  // The runs of changes of a hunk, in order.
  void runsOf(std::span<const ReviewLine> lines, std::uint32_t new_start, ds::Vec<ReviewRun, ConcurrentMemory>& runs);

  // What changed word by word in a run that removes as many lines as it adds: each removed line is
  // compared with the added one in its place, token by token. Nothing for other runs, or for lines
  // longer than ReviewLimits::word_line_bytes.
  void wordsOf(const ChangeSet& set, std::span<const ReviewLine> lines, const ReviewRun& run, ds::Vec<ReviewWord, ConcurrentMemory>& words);

  // The patch `git apply --cached --unidiff-zero` takes to stage one hunk of `file`.
  void patchOf(const ChangeSet& set, const ReviewFile& file, const ReviewHunk& hunk, ds::String<ConcurrentMemory>& patch);

}
