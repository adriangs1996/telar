module telar.runtime.review.store;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.history.store;
import telar.wire.review;

namespace telar::runtime {

  namespace {

    constexpr const char* schema = R"SQL(
      CREATE TABLE IF NOT EXISTS viewed (
        review TEXT NOT NULL,
        hunk INTEGER NOT NULL,
        PRIMARY KEY (review, hunk)
      ) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS comments (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        review TEXT NOT NULL,
        parent INTEGER NOT NULL,
        path TEXT NOT NULL,
        line_from INTEGER NOT NULL,
        line_to INTEGER NOT NULL,
        author_kind INTEGER NOT NULL,
        author TEXT NOT NULL,
        author_pane INTEGER NOT NULL,
        state INTEGER NOT NULL,
        sent_to TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        source TEXT NOT NULL,
        document TEXT NOT NULL,
        anchor_hash INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS comments_review ON comments (review, id);
      CREATE TABLE IF NOT EXISTS active (
        root TEXT PRIMARY KEY,
        source TEXT NOT NULL
      ) WITHOUT ROWID;
    )SQL";

    // SQLite keeps integers signed: a hunk id's bits go as they are.
    std::int64_t stored(std::uint64_t value) noexcept {
      return std::bit_cast<std::int64_t>(value);
    }

    std::uint64_t loaded(std::int64_t value) noexcept {
      return std::bit_cast<std::uint64_t>(value);
    }

  }

  ReviewStore::ReviewStore(ConcurrentMemory& memory, const char* path)
      : memory_(memory),
        database_(path),
        text_(memory),
        comments_(memory) {
    database_.execute("PRAGMA journal_mode=WAL");
    database_.execute(schema);
  }

  void ReviewStore::markViewed(std::string_view key, std::uint64_t hunk, bool viewed) {
    Statement statement{database_, viewed ? "INSERT OR IGNORE INTO viewed (review, hunk) VALUES (?1, ?2)" : "DELETE FROM viewed WHERE review = ?1 AND hunk = ?2"};

    statement.bind(1, key);
    statement.bind(2, stored(hunk));
    static_cast<void>(statement.next());
  }

  void ReviewStore::viewed(std::string_view key, ds::Vec<std::uint64_t, ConcurrentMemory>& hunks) {
    Statement statement{database_, "SELECT hunk FROM viewed WHERE review = ?1"};

    statement.bind(1, key);
    while (statement.next()) {
      hunks.push(loaded(statement.integer(0)));
    }
  }

  std::uint64_t ReviewStore::add(std::string_view key, const StoredComment& comment) {
    Statement statement{
        database_,
        "INSERT INTO comments (review, parent, path, line_from, line_to, author_kind, author, author_pane, state, sent_to, created_at, source, document, anchor_hash) "
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
    };

    statement.bind(1, key);
    statement.bind(2, stored(comment.parent));
    statement.bind(3, comment.path);
    statement.bind(4, std::int64_t{comment.from});
    statement.bind(5, std::int64_t{comment.to});
    statement.bind(6, std::int64_t{std::to_underlying(comment.author_kind)});
    statement.bind(7, comment.author);
    statement.bind(8, stored(comment.author_pane));
    statement.bind(9, std::int64_t{std::to_underlying(comment.state)});
    statement.bind(10, comment.sent_to);
    statement.bind(11, stored(comment.created_at));
    statement.bind(12, comment.source);
    statement.bind(13, comment.document);
    statement.bind(14, stored(comment.anchor_hash));
    static_cast<void>(statement.next());

    Statement last{database_, "SELECT last_insert_rowid()"};

    static_cast<void>(last.next());
    return loaded(last.integer(0));
  }

  void ReviewStore::edit(std::uint64_t id, std::string_view source, std::string_view document) {
    Statement statement{database_, "UPDATE comments SET source = ?2, document = ?3 WHERE id = ?1"};

    statement.bind(1, stored(id));
    statement.bind(2, source);
    statement.bind(3, document);
    static_cast<void>(statement.next());
  }

  void ReviewStore::setState(std::uint64_t id, ReviewCommentState state, std::string_view sent_to) {
    Statement statement{database_, "UPDATE comments SET state = ?2, sent_to = ?3 WHERE id = ?1"};

    statement.bind(1, stored(id));
    statement.bind(2, std::int64_t{std::to_underlying(state)});
    statement.bind(3, sent_to);
    static_cast<void>(statement.next());
  }

  void ReviewStore::remove(std::uint64_t id) {
    Statement statement{database_, "DELETE FROM comments WHERE id = ?1 OR parent = ?1"};

    statement.bind(1, stored(id));
    static_cast<void>(statement.next());
  }

  std::span<const StoredComment> ReviewStore::comments(std::string_view key) {
    // Each text is kept as an offset into `text_` while it grows, then turned into a view.
    struct Piece {
      std::size_t offset = 0;
      std::size_t size = 0;
    };

    struct Pieces {
      Piece path;
      Piece author;
      Piece sent_to;
      Piece source;
      Piece document;
    };

    Statement statement{
        database_,
        "SELECT id, parent, path, line_from, line_to, author_kind, author, author_pane, state, sent_to, created_at, source, document, anchor_hash "
        "FROM comments WHERE review = ?1 ORDER BY id",
    };

    ds::Vec<Pieces, ConcurrentMemory> pieces{memory_};

    text_.clear();
    comments_.clear();
    statement.bind(1, key);

    const auto keep = [&](int column) {
      const auto value = statement.text(column);
      const Piece piece{.offset = text_.size(), .size = value.size()};

      text_.extend(std::span<const char>{value});
      return piece;
    };

    while (statement.next()) {
      const auto kind = statement.integer(5);
      const auto state = statement.integer(8);

      comments_.push({
          .id = loaded(statement.integer(0)),
          .parent = loaded(statement.integer(1)),
          .from = static_cast<std::uint32_t>(statement.integer(3)),
          .to = static_cast<std::uint32_t>(statement.integer(4)),
          .author_kind = kind >= 0 && kind <= std::to_underlying(ReviewAuthor::reviewer) ? static_cast<ReviewAuthor>(kind) : ReviewAuthor::you,
          .author_pane = loaded(statement.integer(7)),
          .state = state >= 0 && state <= std::to_underlying(ReviewCommentState::outdated) ? static_cast<ReviewCommentState>(state) : ReviewCommentState::pending,
          .created_at = loaded(statement.integer(10)),
          .anchor_hash = loaded(statement.integer(13)),
      });

      const auto path = keep(2);
      const auto author = keep(6);
      const auto sent_to = keep(9);
      const auto source = keep(11);
      const auto document = keep(12);

      pieces.push({.path = path, .author = author, .sent_to = sent_to, .source = source, .document = document});
    }

    const std::string_view all{text_.data(), text_.size()};

    for (std::size_t index = 0; index < comments_.size(); ++index) {
      const auto& piece = pieces[index];
      auto& comment = comments_.atMut(index);

      comment.path = all.substr(piece.path.offset, piece.path.size);
      comment.author = all.substr(piece.author.offset, piece.author.size);
      comment.sent_to = all.substr(piece.sent_to.offset, piece.sent_to.size);
      comment.source = all.substr(piece.source.offset, piece.source.size);
      comment.document = all.substr(piece.document.offset, piece.document.size);
    }

    return comments_.view();
  }

  std::string_view ReviewStore::keyOf(std::uint64_t id) {
    Statement statement{database_, "SELECT review FROM comments WHERE id = ?1"};

    statement.bind(1, stored(id));
    text_.clear();
    if (statement.next()) {
      text_.extend(std::span<const char>{statement.text(0)});
    }

    return {text_.data(), text_.size()};
  }

  void ReviewStore::setActive(std::string_view root, std::string_view source) {
    Statement statement{database_, "INSERT OR REPLACE INTO active (root, source) VALUES (?1, ?2)"};

    statement.bind(1, root);
    statement.bind(2, source);
    static_cast<void>(statement.next());
  }

  std::string_view ReviewStore::active(std::string_view root) {
    Statement statement{database_, "SELECT source FROM active WHERE root = ?1"};

    statement.bind(1, root);
    text_.clear();
    if (statement.next()) {
      text_.extend(std::span<const char>{statement.text(0)});
    }

    return {text_.data(), text_.size()};
  }

}
