// What changed between two states of a repository, as git's diff says, read into hunks a review
// shows: which files, in which group, and each hunk's lines and stable id.
export module telar.runtime.review.diff;

import std;
import telar.base.memory.allocators;
import telar.base.ds;

export namespace telar::runtime {

  struct ReviewLimits {
    // The files one change set lists; past it the set says it was cut.
    static constexpr std::size_t files = 1024;
    // The bytes of one file's hunks; a file past it shows none, and says so.
    static constexpr std::size_t file_hunk_bytes = std::size_t{256} * 1024;
    // The bytes of the whole diff one change set reads.
    static constexpr std::size_t diff_bytes = std::size_t{16} * 1024 * 1024;
    // A line longer than this is not compared word by word.
    static constexpr std::size_t word_line_bytes = 512;
    // The unchanged lines that keep two runs of changes in one hunk.
    static constexpr std::uint32_t inter_hunk_context = 3;
  };

  // Where a file is listed in a review: code first, then its tests, its docs, and what is listed
  // but never diffed.
  enum class ReviewGroup : std::uint8_t {
    code,
    tests,
    docs,
    folded,
  };

  enum class ReviewStatus : std::uint8_t {
    added,
    modified,
    deleted,
    renamed,
    type_changed,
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
  };

  struct ReviewFile {
    ReviewText path;
    // Where a renamed file was; empty for the others.
    ReviewText old_path;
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

    // Reads what `git diff -z --raw --numstat -p -U0` wrote. False when it is not that.
    bool parse(std::string_view output);

    // A file git does not track yet, all of whose lines are new.
    void addUntracked(std::string_view path, std::string_view content);

    // Puts each file in its group, and folds binary files and those `folded` names: paths git's
    // attributes mark generated or -diff.
    void classify(std::span<const std::string_view> folded);

    // Code, tests, docs then folded; by path within a group.
    void order();

    [[nodiscard]] std::string_view text(ReviewText piece) const noexcept;
    [[nodiscard]] std::span<const ReviewFile> files() const noexcept;
    [[nodiscard]] std::span<const ReviewHunk> hunks(const ReviewFile& file) const noexcept;
    [[nodiscard]] std::span<const ReviewHunk> allHunks() const noexcept;
    [[nodiscard]] std::span<const ReviewLine> lines(const ReviewHunk& hunk) const noexcept;
    [[nodiscard]] const ReviewFile* find(std::string_view path) const noexcept;
    [[nodiscard]] bool truncated() const noexcept;
    [[nodiscard]] std::uint32_t added() const noexcept;
    [[nodiscard]] std::uint32_t removed() const noexcept;

  private:
    ReviewText keep(std::string_view piece);
    bool parseRecords(std::string_view& output);
    bool parsePatch(std::string_view patch);
    void finishHunk(std::size_t file, ReviewHunk& hunk, std::uint64_t path_hash);

    ConcurrentMemory& memory_;
    ds::Vec<char, ConcurrentMemory> text_;
    ds::Vec<ReviewFile, ConcurrentMemory> files_;
    ds::Vec<ReviewHunk, ConcurrentMemory> hunks_;
    ds::Vec<ReviewLine, ConcurrentMemory> lines_;
    bool truncated_ = false;
  };

  // The group a path belongs in by its name alone.
  [[nodiscard]] ReviewGroup groupOf(std::string_view path) noexcept;

  // The runs of changes of a hunk, in order.
  void runsOf(std::span<const ReviewLine> lines, std::uint32_t new_start, ds::Vec<ReviewRun, ConcurrentMemory>& runs);

  // What changed word by word in a run that removes as many lines as it adds: each removed line is
  // compared with the added one in its place, token by token. Nothing for other runs, or for lines
  // longer than ReviewLimits::word_line_bytes.
  void wordsOf(const ChangeSet& set, std::span<const ReviewLine> lines, const ReviewRun& run, ds::Vec<ReviewWord, ConcurrentMemory>& words);

  // The patch `git apply --cached --unidiff-zero` takes to stage one hunk of `file`.
  void patchOf(const ChangeSet& set, const ReviewFile& file, const ReviewHunk& hunk, ds::String<ConcurrentMemory>& patch);

}
