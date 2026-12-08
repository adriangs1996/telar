export module telar.runtime.sqlite;

import std;
import telar.native.sqlite;
import telar.tbc;
import telar.wire.vocabulary;
import telar.base.ds;

// A SQLite connection, its statements and transactions, for the stores that keep a database
// of their own: the history, the review, an agent's session files.
export {
  namespace telar::runtime {

    void checkSqlite(int result);

    enum class DatabaseAccess : std::uint8_t {
      private_history,
      read_only,
    };

    // Trusted to keep the statements it hands out valid: SQLite keeps a connection's statements
    // across its other calls, and the connection finalizes a kept one only while none uses it.
    class [[tbc::shared]] SqliteConnection {
    public:
      // SQLite reads the path as a C string: the constructor copies it into one, so any view will do.
      explicit SqliteConnection(std::string_view path, DatabaseAccess access = DatabaseAccess::private_history);
      ~SqliteConnection();
      SqliteConnection(const SqliteConnection&) = delete;
      SqliteConnection& operator=(const SqliteConnection&) = delete;
      SqliteConnection(SqliteConnection&&) = delete;
      SqliteConnection& operator=(SqliteConnection&&) = delete;

      void execute(std::string_view sql);
      bool tryExecute(std::string_view sql) noexcept;

      [[nodiscard]] sqlite3* handle() const noexcept;
      [[nodiscard]] std::int64_t changes() const noexcept;

      // Ends the statement that runs while `cancelled` is set, as a newer query takes its place;
      // nothing ends one while it is null.
      [[tbc::unchecked("cancelled is null, or outlives the handler: until the next call or the connection closes")]] void interruptWhen(const std::atomic<bool>* cancelled) noexcept;

      // A statement this connection keeps prepared, by its SQL, for a read that runs again with
      // other values; `kept` is false for one prepared for this call alone, as when the kept one
      // is in use. Each is handed back with `release`.
      struct Prepared {
        sqlite3_stmt* statement = nullptr;
        bool kept = false;
      };

      [[nodiscard]] Prepared prepared(std::string_view sql);
      // Resets a kept statement and clears its values, for its next use.
      void release(sqlite3_stmt* statement) noexcept;

    private:
      // Statements whose SQL a read builds from its filters: as many shapes as a person's
      // searches and browsing ask for, the one used least lately making room for a new one.
      static constexpr std::size_t kept_statements = 24;

      struct Kept {
        std::uint64_t hash = 0;
        std::uint64_t used = 0;
        sqlite3_stmt* statement = nullptr;
        bool busy = false;
      };

      sqlite3* database_ = nullptr;
      ds::Array<Kept, kept_statements> kept_{};
      std::uint64_t kept_clock_ = 0;
    };

    // How long a statement stays prepared: for this call, or kept by its database for the next
    // call with the same SQL.
    enum class Preparation : std::uint8_t {
      once,
      kept,
    };

    class Statement {
    public:
      // A prepared statement must be finalized before its database closes; a kept one, which
      // its database finalizes, is handed back to it.
      explicit Statement(tbc::mut_a<SqliteConnection> database, std::string_view sql, Preparation preparation = Preparation::once);
      ~Statement();
      Statement(const Statement&) = delete;
      Statement& operator=(const Statement&) = delete;
      Statement(Statement&&) = delete;
      Statement& operator=(Statement&&) = delete;

      void bind(int index, std::int64_t value);
      void bind(int index, std::string_view value);
      void bind(int index, std::span<const Byte> value);
      void bind(int index, ds::Option<std::int32_t> value);
      void bindNull(int index);
      bool next();
      void finish();
      void reset();
      [[nodiscard]] std::int64_t integer(int column) const noexcept;
      [[nodiscard]] std::string_view text(int column) const;
      [[nodiscard]] bool isNull(int column) const noexcept;

    private:
      tbc::val_a<sqlite3_stmt*> statement_ = nullptr;
      // The database that keeps the statement, or null for one this finalizes.
      tbc::val_a<SqliteConnection*> keeper_ = nullptr;
    };

    class Transaction {
    public:
      explicit Transaction(SqliteConnection& database);
      ~Transaction();
      Transaction(const Transaction&) = delete;
      Transaction& operator=(const Transaction&) = delete;
      Transaction(Transaction&&) = delete;
      Transaction& operator=(Transaction&&) = delete;

      void commit();

    private:
      SqliteConnection& database_;
      bool committed_ = false;
    };

    // A write that commits whole or not at all, inside a transaction already open or as one of its
    // own: a savepoint, which nests.
    class WriteScope {
    public:
      explicit WriteScope(SqliteConnection& database);
      ~WriteScope();
      WriteScope(const WriteScope&) = delete;
      WriteScope& operator=(const WriteScope&) = delete;
      WriteScope(WriteScope&&) = delete;
      WriteScope& operator=(WriteScope&&) = delete;

      void commit();

    private:
      SqliteConnection& database_;
      bool committed_ = false;
    };

  }
}

