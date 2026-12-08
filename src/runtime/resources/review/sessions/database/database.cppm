// review.db: what survives a restart of a review, by its key: the hunks viewed and the comments.
// Staged state is git's index, never stored here.
export module telar.runtime.resources.review.sessions.database;

import std;
import telar.runtime.dispatch;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.tbc;
import telar.runtime.sqlite;
import telar.wire.review;

export namespace telar::runtime::resources::review::sessions {

  // A comment as stored; its texts view the store's buffer until the next read.
  struct StoredComment {
    std::uint64_t id = 0;
    std::uint64_t parent = 0;
    std::string_view path;
    std::uint32_t from = 0;
    std::uint32_t to = 0;
    ReviewAuthor author_kind = ReviewAuthor::you;
    // `you`, or the agent's provider.
    std::string_view author;
    std::uint64_t author_pane = 0;
    ReviewCommentState state = ReviewCommentState::pending;
    std::string_view sent_to;
    std::uint64_t created_at = 0;
    std::string_view source;
    // The rendered document in base64, as `telar render` prints it; empty when it could not render.
    std::string_view document;
    // A hash of the lines it was written on, to tell when they changed.
    std::uint64_t anchor_hash = 0;
  };

  // Send, as Rust's `unsafe impl Send` would say: the review's worker owns the service that owns
  // one its owner built, and only that worker's thread calls it after.
  // - memory_ is a ConcurrentMemory, which any thread may call.
  // - database_ is a connection only this store uses, one call at a time; SQLite lets a
  //   connection move between threads that do not use it at once.
  // - comments_ views only the store's own text_, never another object's data nor a thread's
  //   state, and the store cannot move, so the views stay valid on whichever thread holds it.
  // Not Sync: every call, the reads among them, rewrites text_ and comments_.
  class [[tbc::send]] Database {
  public:
    // `path` is a file, created private to the user, or `:memory:`.
    Database(ConcurrentMemory& memory, const char* path);

    [[nodiscard]] dispatch::DiskResult<> markViewed(std::string_view key, std::uint64_t hunk, bool viewed);
    // The viewed hunk ids of a review, appended to `hunks`.
    [[nodiscard]] dispatch::DiskResult<> viewed(std::string_view key, ds::Vec<std::uint64_t, ConcurrentMemory>& hunks);

    // Stores a new comment of review `key`; its id, created_at and state come from `comment`
    // except the id, which the store gives.
    [[nodiscard]] dispatch::DiskResult<std::uint64_t> add(std::string_view key, const StoredComment& comment);
    [[nodiscard]] dispatch::DiskResult<> edit(std::uint64_t id, std::string_view source, std::string_view document);
    [[nodiscard]] dispatch::DiskResult<> setState(std::uint64_t id, ReviewCommentState state, std::string_view sent_to);
    // Removes a comment and its replies.
    [[nodiscard]] dispatch::DiskResult<> remove(std::uint64_t id);
    // The comments of review `key`, oldest first; they view this store until the next call.
    [[nodiscard]] dispatch::DiskResult<std::span<const StoredComment>> comments(std::string_view key);
    // The review `key` a comment belongs to, empty for none; it views this store until the next call.
    [[nodiscard]] dispatch::DiskResult<std::string_view> keyOf(std::uint64_t id);

    // The source last opened in the worktree `root`.
    [[nodiscard]] dispatch::DiskResult<> setActive(std::string_view root, std::string_view source);
    [[nodiscard]] dispatch::DiskResult<std::string_view> active(std::string_view root);

  private:
    ConcurrentMemory& memory_;
    SqliteConnection database_;
    ds::Vec<char, ConcurrentMemory> text_;
    // Each views `text_`, so the store is pinned: SqliteConnection cannot move.
    tbc::val_self<ds::Vec<StoredComment, ConcurrentMemory>> comments_;
  };

  // What the review keeps in review.db, each failure of the disk in the signature:
  // sessions::Database, or what a test stands in for it.
  template <typename Store>
  concept Storage = requires(Store& store, std::string_view text, std::uint64_t id, bool viewed, ReviewCommentState state, const StoredComment& comment, ds::Vec<std::uint64_t, ConcurrentMemory>& hunks) {
    { store.markViewed(text, id, viewed) } -> std::same_as<dispatch::DiskResult<>>;
    { store.viewed(text, hunks) } -> std::same_as<dispatch::DiskResult<>>;
    { store.add(text, comment) } -> std::same_as<dispatch::DiskResult<std::uint64_t>>;
    { store.edit(id, text, text) } -> std::same_as<dispatch::DiskResult<>>;
    { store.setState(id, state, text) } -> std::same_as<dispatch::DiskResult<>>;
    { store.remove(id) } -> std::same_as<dispatch::DiskResult<>>;
    { store.comments(text) } -> std::same_as<dispatch::DiskResult<std::span<const StoredComment>>>;
    { store.keyOf(id) } -> std::same_as<dispatch::DiskResult<std::string_view>>;
    { store.setActive(text, text) } -> std::same_as<dispatch::DiskResult<>>;
    { store.active(text) } -> std::same_as<dispatch::DiskResult<std::string_view>>;
  };

  static_assert(Storage<Database>);

}
