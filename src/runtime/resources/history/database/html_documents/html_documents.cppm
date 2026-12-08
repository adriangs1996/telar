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
    void put(SqliteConnection& database, const PutHtml& request, std::int64_t now_ms, EncodedReply<ConcurrentMemory>& reply);
    void write(SqliteConnection& database, const WriteHtmlState& request, std::int64_t now_ms, EncodedReply<ConcurrentMemory>& reply);
    void remove(SqliteConnection& database, const RemoveHtml& request, EncodedReply<ConcurrentMemory>& reply);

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

  // Rewrites `text`, a terminal's output made plain, into `out`: the rows a document's tags cover
  // become one line, `[HTML: <title> · t:<id>]`, so a search finds the block by its title. `title`
  // names a document's title, empty when it is not known.
  template <typename Title>
  [[tbc::generic]] void collapseHtmlTags(std::string_view text, ds::String<ConcurrentMemory>& out, Title&& title) {
    out.clear();
    std::size_t from = 0;
    std::uint64_t last = 0;

    while (auto tag = html_tag::find(text, from)) {
      out.append(text.substr(from, tag->offset - from));
      // One line for every run of tags of one document, whichever rows of it the output holds.
      if (tag->id != last) {
        const auto id = html_tag::formatId(tag->id);
        const std::string_view name = title(tag->id);

        out.append("[HTML: ");
        out.append(name.empty() ? std::string_view{"untitled"} : name);
        out.append(" \xC2\xB7 t:");
        out.append(std::string_view{id.data(), id.size()});
        out.push(']');
      }

      last = tag->id;
      from = tag->offset + tag->size;
    }

    out.append(text.substr(from));
  }

}
