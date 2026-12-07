module telar.runtime.resources.review.sessions.database;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.sqlite;
import telar.wire.review;

namespace telar::runtime::resources::review::sessions {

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

    // The parameters of the comment's INSERT.
    namespace comment_parameter {
      constexpr int review = 1;
      constexpr int parent = 2;
      constexpr int path = 3;
      constexpr int line_from = 4;
      constexpr int line_to = 5;
      constexpr int author_kind = 6;
      constexpr int author = 7;
      constexpr int author_pane = 8;
      constexpr int state = 9;
      constexpr int sent_to = 10;
      constexpr int created_at = 11;
      constexpr int source = 12;
      constexpr int document = 13;
      constexpr int anchor_hash = 14;
    }

    // The columns of the comments' SELECT.
    namespace comment_column {
      constexpr int id = 0;
      constexpr int parent = 1;
      constexpr int path = 2;
      constexpr int line_from = 3;
      constexpr int line_to = 4;
      constexpr int author_kind = 5;
      constexpr int author = 6;
      constexpr int author_pane = 7;
      constexpr int state = 8;
      constexpr int sent_to = 9;
      constexpr int created_at = 10;
      constexpr int source = 11;
      constexpr int document = 12;
      constexpr int anchor_hash = 13;
    }

  }

  Database::Database(ConcurrentMemory& memory, const char* path)
      : memory_(memory),
        database_(path),
        text_(memory),
        comments_(memory) {
    database_.execute("PRAGMA journal_mode=WAL");
    database_.execute(schema);
  }

  dispatch::DiskResult<> Database::markViewed(std::string_view key, std::uint64_t hunk, bool viewed) {
    return dispatch::onDisk([&] {
      Statement statement{database_, viewed ? "INSERT OR IGNORE INTO viewed (review, hunk) VALUES (?1, ?2)" : "DELETE FROM viewed WHERE review = ?1 AND hunk = ?2"};

      statement.bind(1, key);
      statement.bind(2, stored(hunk));
      static_cast<void>(statement.next());
    });
  }

  dispatch::DiskResult<> Database::viewed(std::string_view key, ds::Vec<std::uint64_t, ConcurrentMemory>& hunks) {
    return dispatch::onDisk([&] {
      Statement statement{database_, "SELECT hunk FROM viewed WHERE review = ?1"};

      statement.bind(1, key);
      while (statement.next()) {
        hunks.push(loaded(statement.integer(0)));
      }
    });
  }

  dispatch::DiskResult<std::uint64_t> Database::add(std::string_view key, const StoredComment& comment) {
    return dispatch::onDisk([&]() -> std::uint64_t {
      Statement statement{
          database_,
          "INSERT INTO comments (review, parent, path, line_from, line_to, author_kind, author, author_pane, state, sent_to, created_at, source, document, anchor_hash) "
          "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
      };

      statement.bind(comment_parameter::review, key);
      statement.bind(comment_parameter::parent, stored(comment.parent));
      statement.bind(comment_parameter::path, comment.path);
      statement.bind(comment_parameter::line_from, std::int64_t{comment.from});
      statement.bind(comment_parameter::line_to, std::int64_t{comment.to});
      statement.bind(comment_parameter::author_kind, std::int64_t{std::to_underlying(comment.author_kind)});
      statement.bind(comment_parameter::author, comment.author);
      statement.bind(comment_parameter::author_pane, stored(comment.author_pane));
      statement.bind(comment_parameter::state, std::int64_t{std::to_underlying(comment.state)});
      statement.bind(comment_parameter::sent_to, comment.sent_to);
      statement.bind(comment_parameter::created_at, stored(comment.created_at));
      statement.bind(comment_parameter::source, comment.source);
      statement.bind(comment_parameter::document, comment.document);
      statement.bind(comment_parameter::anchor_hash, stored(comment.anchor_hash));
      static_cast<void>(statement.next());

      Statement last{database_, "SELECT last_insert_rowid()"};

      static_cast<void>(last.next());
      return loaded(last.integer(0));
    });
  }

  dispatch::DiskResult<> Database::edit(std::uint64_t id, std::string_view source, std::string_view document) { // NOLINT(bugprone-easily-swappable-parameters): a comment's Markdown, then the document it renders to
    return dispatch::onDisk([&] {
      Statement statement{database_, "UPDATE comments SET source = ?2, document = ?3 WHERE id = ?1"};

      statement.bind(1, stored(id));
      statement.bind(2, source);
      statement.bind(3, document);
      static_cast<void>(statement.next());
    });
  }

  dispatch::DiskResult<> Database::setState(std::uint64_t id, ReviewCommentState state, std::string_view sent_to) {
    return dispatch::onDisk([&] {
      Statement statement{database_, "UPDATE comments SET state = ?2, sent_to = ?3 WHERE id = ?1"};

      statement.bind(1, stored(id));
      statement.bind(2, std::int64_t{std::to_underlying(state)});
      statement.bind(3, sent_to);
      static_cast<void>(statement.next());
    });
  }

  dispatch::DiskResult<> Database::remove(std::uint64_t id) {
    return dispatch::onDisk([&] {
      Statement statement{database_, "DELETE FROM comments WHERE id = ?1 OR parent = ?1"};

      statement.bind(1, stored(id));
      static_cast<void>(statement.next());
    });
  }

  dispatch::DiskResult<std::span<const StoredComment>> Database::comments(std::string_view key) {
    return dispatch::onDisk([&] {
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

      // Takes the row per call: the loop advances the statement between calls.
      const auto keep = [&text = text_](const Statement& row, int column) {
        const auto value = row.text(column);
        const Piece piece{.offset = text.size(), .size = value.size()};

        text.extend(std::span<const char>{value});
        return piece;
      };

      while (statement.next()) {
        const auto kind = statement.integer(comment_column::author_kind);
        const auto state = statement.integer(comment_column::state);

        comments_.push({
            .id = loaded(statement.integer(comment_column::id)),
            .parent = loaded(statement.integer(comment_column::parent)),
            .from = static_cast<std::uint32_t>(statement.integer(comment_column::line_from)),
            .to = static_cast<std::uint32_t>(statement.integer(comment_column::line_to)),
            .author_kind = kind >= 0 && std::cmp_less_equal(kind, std::to_underlying(ReviewAuthor::reviewer)) ? static_cast<ReviewAuthor>(kind) : ReviewAuthor::you,
            .author_pane = loaded(statement.integer(comment_column::author_pane)),
            .state = state >= 0 && std::cmp_less_equal(state, std::to_underlying(ReviewCommentState::resolved)) ? static_cast<ReviewCommentState>(state) : ReviewCommentState::pending,
            .created_at = loaded(statement.integer(comment_column::created_at)),
            .anchor_hash = loaded(statement.integer(comment_column::anchor_hash)),
        });

        const auto path = keep(statement, comment_column::path);
        const auto author = keep(statement, comment_column::author);
        const auto sent_to = keep(statement, comment_column::sent_to);
        const auto source = keep(statement, comment_column::source);
        const auto document = keep(statement, comment_column::document);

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
    }).transform([this] {
      return comments_.view();
    });
  }

  dispatch::DiskResult<std::string_view> Database::keyOf(std::uint64_t id) {
    return dispatch::onDisk([&] {
      Statement statement{database_, "SELECT review FROM comments WHERE id = ?1"};

      statement.bind(1, stored(id));
      text_.clear();
      if (statement.next()) {
        text_.extend(std::span<const char>{statement.text(0)});
      }
    }).transform([this] {
      return std::string_view{text_.data(), text_.size()};
    });
  }

  dispatch::DiskResult<> Database::setActive(std::string_view root, std::string_view source) { // NOLINT(bugprone-easily-swappable-parameters): a worktree, then the source it reviews
    return dispatch::onDisk([&] {
      Statement statement{database_, "INSERT OR REPLACE INTO active (root, source) VALUES (?1, ?2)"};

      statement.bind(1, root);
      statement.bind(2, source);
      static_cast<void>(statement.next());
    });
  }

  dispatch::DiskResult<std::string_view> Database::active(std::string_view root) {
    return dispatch::onDisk([&] {
      Statement statement{database_, "SELECT source FROM active WHERE root = ?1"};

      statement.bind(1, root);
      text_.clear();
      if (statement.next()) {
        text_.extend(std::span<const char>{statement.text(0)});
      }
    }).transform([this] {
      return std::string_view{text_.data(), text_.size()};
    });
  }

}
