// The HTML documents of panes, kept in the history's file with the output they were shown in: the
// page of each, its version, and the state every view of it shares.
export module telar.runtime.resources.history.database.html_documents;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.sqlite;
import telar.runtime.transport.connection;
import telar.wire.html;

export namespace telar::runtime::resources::history::database {

  // The documents' tables and what reads and writes them, on the connection the caller passes: the
  // writer's for the writes, the reader's for the reads. Its buffers hold what one reply views.
  class HtmlDocuments {
  public:
    // Created with the history's other tables; a document's state goes with it.
    static constexpr std::string_view schema = R"sql(
CREATE TABLE IF NOT EXISTS html_document (
  id INTEGER PRIMARY KEY,
  title TEXT NOT NULL,
  html TEXT NOT NULL,
  version INTEGER NOT NULL,
  revision INTEGER NOT NULL,
  pane_id INTEGER NOT NULL,
  created_ms INTEGER NOT NULL,
  updated_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS html_document_updated ON html_document(updated_ms);
CREATE TABLE IF NOT EXISTS html_state (
  document_id INTEGER NOT NULL REFERENCES html_document(id) ON DELETE CASCADE,
  key TEXT NOT NULL,
  value TEXT NOT NULL,
  origin INTEGER NOT NULL,
  PRIMARY KEY (document_id, key)
) WITHOUT ROWID;
)sql";

    explicit HtmlDocuments(ConcurrentMemory& memory);

    // Writes: each answers HtmlStored, or throws RequestError for a document it does not keep or a
    // state past its bytes.
    static void put(SqliteConnection& database, const PutHtml& request, std::int64_t now_ms, EncodedReply<ConcurrentMemory>& reply);
    static void write(SqliteConnection& database, const WriteHtmlState& request, std::int64_t now_ms, EncodedReply<ConcurrentMemory>& reply);
    static void remove(SqliteConnection& database, const RemoveHtml& request, EncodedReply<ConcurrentMemory>& reply);

    // Reads.
    void read(SqliteConnection& database, const ReadHtml& request, EncodedReply<ConcurrentMemory>& reply);
    void list(SqliteConnection& database, const ListHtml& request, EncodedReply<ConcurrentMemory>& reply);

  private:
    // Where one text a reply views lies in `text_`, which grows while the rows are read.
    struct Span {
      std::size_t offset = 0;
      std::size_t size = 0;
    };

    Span keep(std::string_view text);
    [[nodiscard]] std::string_view view(Span span) const noexcept;

    ConcurrentMemory& memory_;
    ds::String<ConcurrentMemory> text_;
  };

}
