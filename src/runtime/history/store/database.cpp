module telar.runtime.history.store;

import std;
import telar.tbc;
import telar.native.sqlite;
import telar.sys.posix;

import telar.runtime.host.descriptor_path;
import telar.platform.error;
import telar.platform.fs;
import telar.wire.vocabulary;
import telar.platform.primitives;
import telar.base.ds;

namespace telar::runtime {

  namespace {

    // A column read is undefined without a current row or past the row's columns, and
    // sqlite3_data_count is 0 without a row.
    [[tbc::unchecked("statement is a live prepared statement")]] bool holdsColumn(sqlite3_stmt* statement, int column) noexcept {
      [[tbc::unsafe("holdsColumn's precondition: statement is a live prepared statement")]] {
        return column >= 0 && column < sqlite3_data_count(statement);
      }
    }

    [[tbc::unchecked("path is a NUL-terminated string")]] ds::Array<char, PATH_MAX> prepareDatabaseFile(const char* path) {
      constexpr mode_t private_file_mode = 0600;
      ds::Array<char, PATH_MAX> canonical{};

      if (std::string_view{path} == ":memory:") {
        // The array is zeroed, so the copy stays terminated.
        std::ranges::copy(std::string_view{path}, canonical.viewMut().begin());
        return canonical;
      }

      const auto parent = openPrivateParent(path);
      [[tbc::unsafe("prepareDatabaseFile's precondition: path is NUL-terminated; O_CREAT's mode is the third argument")]] const FileDescriptor file{::open(path, combineFlags(O_RDWR, O_CREAT, O_CLOEXEC, O_NOFOLLOW), private_file_mode)}; // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
      if (!file) {
        throw SystemError{"open history database"};
      }

      struct stat state{};

      [[tbc::unsafe("file is the descriptor opened above, and fstat fills the struct stat it is given")]] {
        if (::fstat(file.get(), &state) != 0 || !S_ISREG(state.st_mode) || state.st_uid != ::geteuid() || state.st_nlink != 1) {
          throw RequestError{FailureCode::permission_denied, "History database must be an owned regular file"};
        }
      }

      [[tbc::unsafe("file is the descriptor opened above")]] {
        if (::fchmod(file.get(), private_file_mode) != 0) {
          throw SystemError{"restrict history database permissions"};
        }
      }

      canonical = descriptorPath(parent.get());

      const std::string_view parent_text{canonical.data(), canonical.size()};
      const auto parent_length = std::min(parent_text.find('\0'), parent_text.size());
      const std::string_view input{path};
      const auto filename = input.substr(input.rfind('/') + 1);
      if (parent_length + 1 + filename.size() >= canonical.size()) {
        throw SystemError{"history database path is too long", ENAMETOOLONG};
      }

      canonical.atMut(parent_length) = '/';
      std::ranges::copy(filename, canonical.viewMut().subspan(parent_length + 1).begin());
      return canonical;
    }

    // The path with a NUL after it, for open and SQLite, which read C strings.
    ds::Array<char, PATH_MAX> terminatedPath(std::string_view path) {
      if (path.size() >= PATH_MAX || path.contains('\0')) {
        throw SystemError{"history database path is invalid", path.size() >= PATH_MAX ? ENAMETOOLONG : EINVAL};
      }

      ds::Array<char, PATH_MAX> terminated{};

      std::ranges::copy(path, terminated.viewMut().first(path.size()).begin());
      return terminated;
    }

    // SQLite takes a length as an int, and reads to a terminator when it is negative.
    int sqliteLength(std::size_t size) {
      if (size > static_cast<std::size_t>(std::numeric_limits<int>::max())) {
        throw RequestError{FailureCode::internal, "string or blob too big"};
      }

      return static_cast<int>(size);
    }

  }

  void checkSqlite(int result) {
    // An extended result code keeps its primary code in the low byte.
    constexpr unsigned primary_result_mask = 0xff;

    if (result == SQLITE_OK) {
      return;
    }

    if (static_cast<int>(static_cast<unsigned>(result) & primary_result_mask) == SQLITE_NOMEM) {
      throw std::bad_alloc{};
    }

    [[tbc::unsafe("sqlite3_errstr takes any result code and returns a static string")]] {
      throw RequestError{FailureCode::internal, sqlite3_errstr(result)};
    }
  }

  Database::Database(std::string_view path, DatabaseAccess access) {
    constexpr int reader_busy_timeout_ms = 200;
    constexpr int writer_busy_timeout_ms = 2000;
    const bool read_only = access == DatabaseAccess::read_only;
    const auto terminated = terminatedPath(path);
    [[tbc::unsafe("terminatedPath starts zeroed and copies fewer than PATH_MAX bytes, so a NUL ends terminated")]] const auto canonical = read_only ? ds::Array<char, PATH_MAX>{} : prepareDatabaseFile(terminated.data());
    const int flags = read_only ? combineFlags(SQLITE_OPEN_READONLY, SQLITE_OPEN_NOMUTEX) : combineFlags(SQLITE_OPEN_READWRITE, SQLITE_OPEN_CREATE, SQLITE_OPEN_NOMUTEX, SQLITE_OPEN_NOFOLLOW);
    [[tbc::unsafe("a NUL ends terminated, as terminatedPath writes it, and canonical, as prepareDatabaseFile writes it; sqlite3_open_v2 writes the handle to database_")]] const int result = sqlite3_open_v2(read_only ? terminated.data() : canonical.data(), &database_, flags, nullptr);
    if (result != SQLITE_OK) {
      [[tbc::unsafe("a failed sqlite3_open_v2 leaves a handle to close, or null, which sqlite3_close accepts")]] {
        sqlite3_close(database_);
      }

      database_ = nullptr;
      checkSqlite(result);
    }

    [[tbc::unsafe("database_ is the connection opened above")]] {
      sqlite3_extended_result_codes(database_, 1);
      sqlite3_limit(database_, SQLITE_LIMIT_LENGTH, static_cast<int>(max_payload_size));
      sqlite3_busy_timeout(database_, read_only ? reader_busy_timeout_ms : writer_busy_timeout_ms);
    }
  }

  Database::~Database() {
    // A connection with a statement left closes as a zombie that is never freed.
    [[tbc::unsafe("kept_ holds this connection's statements or null, which sqlite3_finalize accepts; no Statement, which borrows the database, holds one now")]] {
      for (const auto& kept : kept_.view()) {
        sqlite3_finalize(kept.statement);
      }
    }

    [[tbc::unsafe("database_ is the connection the constructor opened, closed only here")]] {
      sqlite3_close(database_);
    }
  }

  void Database::execute(std::string_view sql) {
    if (sql.contains('\0')) {
      throw RequestError{FailureCode::internal, "SQL statement contains NUL"};
    }

    SystemAllocator allocator{};
    const ds::String<SystemAllocator> owned{allocator, sql};

    [[tbc::unsafe("ds::String::data() is NUL-terminated; database_ is this open connection")]] {
      checkSqlite(sqlite3_exec(database_, owned.data(), nullptr, nullptr, nullptr));
    }
  }

  bool Database::tryExecute(std::string_view sql) noexcept {
    if (sql.contains('\0')) {
      return false;
    }

    // Small stack buffer avoids allocation on short statements such as ROLLBACK in destructors.
    constexpr std::size_t inline_capacity = 256;
    if (sql.size() < inline_capacity) {
      ds::Array<char, inline_capacity> buffer{};

      std::ranges::copy(sql, buffer.viewMut().first(sql.size()).begin());
      [[tbc::unsafe("buffer starts zeroed and sql.size() < inline_capacity, so a NUL ends buffer; database_ is this open connection")]] {
        return sqlite3_exec(database_, buffer.data(), nullptr, nullptr, nullptr) == SQLITE_OK;
      }
    }

    try {
      SystemAllocator allocator{};
      const ds::String<SystemAllocator> owned{allocator, sql};

      [[tbc::unsafe("ds::String::data() is NUL-terminated; database_ is this open connection")]] {
        return sqlite3_exec(database_, owned.data(), nullptr, nullptr, nullptr) == SQLITE_OK;
      }
    } catch (...) {
      return false;
    }
  }

  sqlite3* Database::handle() const noexcept {
    return database_;
  }

  std::int64_t Database::changes() const noexcept {
    [[tbc::unsafe("database_ is this open connection")]] {
      return sqlite3_changes64(database_);
    }
  }

  void Database::interruptWhen(const std::atomic<bool>* cancelled) noexcept {
    // How many virtual machine steps run between two looks at the flag: a few microseconds.
    constexpr int steps = 4096;

    if (cancelled == nullptr) {
      [[tbc::unsafe("database_ is this open connection, and a null handler removes the one installed")]] {
        sqlite3_progress_handler(database_, 0, nullptr, nullptr);
      }

      return;
    }

    // SQLite's context is a void*, which the handler only reads through.
    void* flag = tbc::raw(const_cast<std::atomic<bool>*>(cancelled)); // NOLINT(cppcoreguidelines-pro-type-const-cast): as above

    [[tbc::unsafe("database_ is this open connection; the handler only reads the flag, which the precondition keeps alive while it is installed")]] {
      sqlite3_progress_handler(database_, steps, [](void* context) noexcept -> int {
        [[tbc::unsafe("SQLite hands the handler back flag, a const std::atomic<bool>*")]] {
          return static_cast<const std::atomic<bool>*>(context)->load(std::memory_order_relaxed) ? 1 : 0;
        }
      },
          flag);
    }
  }

  Database::Prepared Database::prepared(std::string_view sql) {
    constexpr std::uint64_t offset_basis = 0xcbf29ce484222325;
    constexpr std::uint64_t prime = 0x100000001b3;
    std::uint64_t hash = offset_basis;

    for (const char byte : sql) {
      hash = (hash ^ static_cast<unsigned char>(byte)) * prime;
    }

    const auto same = [&](const Kept& kept) noexcept {
      [[tbc::unsafe("kept.statement, checked non-null first, is this connection's, and sqlite3_sql returns the C string it was prepared from")]] {
        return kept.statement != nullptr && kept.hash == hash && std::string_view{sqlite3_sql(kept.statement)} == sql;
      }
    };

    Kept* room = nullptr;
    bool in_use = false;

    for (auto& kept : kept_.viewMut()) {
      if (same(kept)) {
        if (!kept.busy) {
          kept.busy = true;
          kept.used = ++kept_clock_;
          return {.statement = kept.statement, .kept = true};
        }

        in_use = true;
      }

      if (!kept.busy && (room == nullptr || kept.used < room->used)) {
        room = &kept;
      }
    }

    sqlite3_stmt* statement = nullptr;
    const bool keep = !in_use && room != nullptr;

    // Without SQLITE_PREPARE_PERSISTENT: that hint keeps a statement out of the connection's
    // lookaside memory, and a run then reads a row of the history 13 us slower (35 us to 48 us
    // for an entry, history-store-bench's inspect.entry), more than preparing it again costs.
    const int length = sqliteLength(sql.size());

    [[tbc::unsafe("database_ is this open connection, sql holds length bytes, and the statement is written to statement")]] {
      checkSqlite(sqlite3_prepare_v3(database_, sql.data(), length, 0, &statement, nullptr));
    }

    if (!keep) {
      return {.statement = statement, .kept = false};
    }

    [[tbc::unsafe("room is not busy, so no Statement holds its statement, a statement of this connection or null")]] {
      sqlite3_finalize(room->statement);
    }

    *room = {.hash = hash, .used = ++kept_clock_, .statement = statement, .busy = true};
    return {.statement = statement, .kept = true};
  }

  void Database::release(sqlite3_stmt* statement) noexcept {
    // A failed step left its error with the statement, which its caller already had.
    [[tbc::unsafe("statement is a kept one this connection handed out, which its Statement hands back once")]] {
      static_cast<void>(sqlite3_reset(statement));
      static_cast<void>(sqlite3_clear_bindings(statement));
    }

    for (auto& kept : kept_.viewMut()) {
      if (kept.statement == statement) {
        kept.busy = false;
        return;
      }
    }
  }

  Transaction::Transaction(Database& database)
      : database_(database) {
    database_.execute("BEGIN IMMEDIATE");
  }

  Transaction::~Transaction() {
    if (!committed_) {
      database_.tryExecute("ROLLBACK");
    }
  }

  void Transaction::commit() {
    database_.execute("COMMIT");
    committed_ = true;
  }

  WriteScope::WriteScope(Database& database)
      : database_(database) {
    database_.execute("SAVEPOINT history_write");
  }

  WriteScope::~WriteScope() {
    if (!committed_) {
      database_.tryExecute("ROLLBACK TO history_write");
      database_.tryExecute("RELEASE history_write");
    }
  }

  void WriteScope::commit() {
    database_.execute("RELEASE history_write");
    committed_ = true;
  }

  Statement::Statement(Database& database, std::string_view sql, Preparation preparation) {
    if (preparation == Preparation::once) {
      const int length = sqliteLength(sql.size());

      [[tbc::unsafe("the database's handle is its open connection, sql holds length bytes, and the statement is written to statement_")]] {
        checkSqlite(sqlite3_prepare_v3(database.handle(), sql.data(), length, 0, &statement_, nullptr));
      }

      return;
    }

    const auto prepared = database.prepared(sql);

    statement_ = prepared.statement;
    keeper_ = prepared.kept ? &database : nullptr;
  }

  Statement::~Statement() {
    if (keeper_ != nullptr) {
      keeper_->release(statement_);
    } else {
      [[tbc::unsafe("statement_ was prepared for this Statement alone, and is finalized once, here")]] {
        sqlite3_finalize(statement_);
      }
    }
  }

  void Statement::bind(int index, std::int64_t value) {
    [[tbc::unsafe("statement_ is the statement this object holds, and SQLite refuses an index out of range")]] {
      checkSqlite(sqlite3_bind_int64(statement_, index, value));
    }
  }

  void Statement::bind(int index, std::string_view value) {
    const int length = sqliteLength(value.size());

    [[tbc::unsafe("statement_ is the statement this object holds; the text holds length bytes, which SQLITE_TRANSIENT copies before the call returns")]] {
      checkSqlite(sqlite3_bind_text(statement_, index, value.empty() ? "" : value.data(), length, SQLITE_TRANSIENT));
    }
  }

  void Statement::bind(int index, std::span<const Byte> value) {
    const int length = sqliteLength(value.size());

    [[tbc::unsafe("statement_ is the statement this object holds; the blob holds length bytes, which SQLITE_TRANSIENT copies before the call returns")]] {
      checkSqlite(sqlite3_bind_blob(statement_, index, value.data(), length, SQLITE_TRANSIENT));
    }
  }

  void Statement::bind(int index, ds::Option<std::int32_t> value) {
    if (value) {
      bind(index, std::int64_t{*value});
    } else {
      bindNull(index);
    }
  }

  void Statement::bindNull(int index) {
    [[tbc::unsafe("statement_ is the statement this object holds, and SQLite refuses an index out of range")]] {
      checkSqlite(sqlite3_bind_null(statement_, index));
    }
  }

  bool Statement::next() {
    [[tbc::unsafe("statement_ is the statement this object holds")]] const int result = sqlite3_step(statement_);
    if (result == SQLITE_ROW) {
      return true;
    }

    if (result == SQLITE_DONE) {
      return false;
    }

    checkSqlite(result);
    return false;
  }

  void Statement::finish() {
    if (next()) {
      throw RequestError{FailureCode::internal, "Unexpected history result row"};
    }
  }

  void Statement::reset() {
    [[tbc::unsafe("statement_ is the statement this object holds")]] {
      checkSqlite(sqlite3_reset(statement_));
      checkSqlite(sqlite3_clear_bindings(statement_));
    }
  }

  std::int64_t Statement::integer(int column) const noexcept {
    [[tbc::unsafe("statement_ is the prepared statement this object holds")]] const bool held = holdsColumn(statement_, column);
    if (!held) {
      return 0;
    }

    [[tbc::unsafe("statement_ is the statement this object holds, on a row that has column")]] {
      return sqlite3_column_int64(statement_, column);
    }
  }

  std::string_view Statement::text(int column) const {
    [[tbc::unsafe("statement_ is the prepared statement this object holds")]] const bool held = holdsColumn(statement_, column);
    if (!held) {
      return {};
    }

    // The text is read before its length, as SQLite asks, so the length is the converted text's.
    [[tbc::unsafe("statement_ is the statement this object holds, on a row that has column")]] const auto* bytes = sqlite3_column_text(statement_, column);
    [[tbc::unsafe("statement_ is the statement this object holds, on a row that has column")]] const auto length = sqlite3_column_bytes(statement_, column);

    if (bytes == nullptr) {
      [[tbc::unsafe("statement_ belongs to an open connection, which sqlite3_db_handle returns")]] {
        if (sqlite3_errcode(sqlite3_db_handle(statement_)) == SQLITE_NOMEM) {
          throw std::bad_alloc{};
        }
      }

      return {};
    }

    [[tbc::unsafe("SQLite's text holds length bytes until the statement steps, resets or finalizes, which needs the Statement mutably; char may alias its unsigned char")]] {
      return {reinterpret_cast<const char*>(bytes), static_cast<std::size_t>(length)}; // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): SQLite hands text as unsigned char, which char may alias
    }
  }

  bool Statement::isNull(int column) const noexcept {
    [[tbc::unsafe("statement_ is the prepared statement this object holds")]] const bool held = holdsColumn(statement_, column);
    if (!held) {
      return true;
    }

    [[tbc::unsafe("statement_ is the statement this object holds, on a row that has column")]] {
      return sqlite3_column_type(statement_, column) == SQLITE_NULL;
    }
  }

}
