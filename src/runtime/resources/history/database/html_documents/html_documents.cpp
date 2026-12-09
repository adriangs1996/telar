module telar.runtime.resources.history.database.html_documents;

import std;
import telar.base.ds;
import telar.platform.primitives;
import telar.runtime.sqlite;
import telar.wire.html;
import telar.wire.vocabulary;

namespace telar::runtime::resources::history::database {

  namespace {

    [[nodiscard]] std::int64_t integer(std::uint64_t value) noexcept {
      return static_cast<std::int64_t>(value);
    }

    // 60 random bits, never 0: the id a new document is known by.
    [[nodiscard]] std::uint64_t randomId() noexcept {
      ds::Array<std::uint64_t, 1> drawn{};

      while (drawn[0] == 0) {
        randomBytes(std::as_writable_bytes(drawn.viewMut()));
        drawn.atMut(0) &= html_tag::id_limit - 1;
      }

      return drawn[0];
    }

    // The document's version and revision; throws for one the store does not keep.
    struct Counters {
      std::uint64_t version = 0;
      std::uint64_t revision = 0;
    };

    [[nodiscard]] Counters counters(SqliteConnection& database, std::uint64_t id) {
      Statement row{database, "SELECT version, revision FROM html_document WHERE id = ?1", Preparation::kept};

      row.bind(1, integer(id));
      if (!row.next()) {
        throw RequestError{FailureCode::invalid_request, "No such document"};
      }

      return {.version = static_cast<std::uint64_t>(row.integer(0)), .revision = static_cast<std::uint64_t>(row.integer(1))};
    }

  }

  HtmlDocuments::HtmlDocuments(ConcurrentMemory& memory)
      : memory_(memory),
        text_(memory) {}

  HtmlDocuments::Span HtmlDocuments::keep(std::string_view text) {
    const Span span{.offset = text_.size(), .size = text.size()};

    text_.append(text);
    return span;
  }

  std::string_view HtmlDocuments::view(Span span) const noexcept { // NOLINT(bugprone-exception-escape): a span is one keep returned, inside text_
    return text_.view().substr(span.offset, span.size);
  }

  void HtmlDocuments::put(SqliteConnection& database, const PutHtml& request, std::int64_t now_ms, EncodedReply<ConcurrentMemory>& reply) {
    Transaction transaction{database};
    HtmlStored stored{.request_id = request.request_id, .stored = {.id = request.id, .change = HtmlChange::page}};

    if (request.id == 0) {
      Statement insert{database, "INSERT OR IGNORE INTO html_document(id, title, html, version, revision, pane_id, created_ms, updated_ms) VALUES (?1, ?2, ?3, 1, 1, ?4, ?5, ?5) RETURNING id", Preparation::kept};

      constexpr int now_parameter = 5;

      // A clash of 60 random bits is all but impossible: another draw settles it.
      while (stored.stored.id == 0) {
        const auto id = randomId();

        insert.reset();
        insert.bind(1, integer(id));
        insert.bind(2, request.title);
        insert.bind(3, request.html);
        insert.bind(4, integer(request.pane_id));
        insert.bind(now_parameter, now_ms);
        // A clash returns no row; stepping its finished statement again would run it again.
        if (insert.next()) {
          stored.stored.id = id;
          insert.finish();
        }
      }

      stored.stored.version = 1;
      stored.stored.revision = 1;
    } else {
      Statement update{database, "UPDATE html_document SET title = ?2, html = ?3, version = version + 1, revision = revision + 1, updated_ms = ?4 WHERE id = ?1 RETURNING version, revision", Preparation::kept};

      update.bind(1, integer(request.id));
      update.bind(2, request.title);
      update.bind(3, request.html);
      update.bind(4, now_ms);
      if (!update.next()) {
        throw RequestError{FailureCode::invalid_request, "No such document"};
      }

      stored.stored.version = static_cast<std::uint64_t>(update.integer(0));
      stored.stored.revision = static_cast<std::uint64_t>(update.integer(1));
      update.finish();
    }

    transaction.commit();
    reply.send(stored);
  }

  void HtmlDocuments::write(SqliteConnection& database, const WriteHtmlState& request, std::int64_t now_ms, EncodedReply<ConcurrentMemory>& reply) {
    Transaction transaction{database};
    auto now = counters(database, request.id);

    {
      Statement set{database, "INSERT INTO html_state(document_id, key, value, origin) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(document_id, key) DO UPDATE SET value = excluded.value, origin = excluded.origin", Preparation::kept};
      Statement unset{database, "DELETE FROM html_state WHERE document_id = ?1 AND key = ?2", Preparation::kept};

      for (const auto& entry : request.entries) {
        auto& statement = entry.value.empty() ? unset : set;

        statement.reset();
        statement.bind(1, integer(request.id));
        statement.bind(2, entry.key);
        if (!entry.value.empty()) {
          statement.bind(3, entry.value);
          statement.bind(4, static_cast<std::int64_t>(std::to_underlying(entry.origin)));
        }

        statement.finish();
      }
    }

    {
      Statement total{database, "SELECT COALESCE(SUM(length(CAST(key AS BLOB)) + length(CAST(value AS BLOB))), 0) FROM html_state WHERE document_id = ?1", Preparation::kept};

      total.bind(1, integer(request.id));
      if (total.next() && std::cmp_greater(total.integer(0), HtmlWireLimits::state_bytes)) {
        throw RequestError{FailureCode::resource_limit, "The document's state passed its bytes"};
      }
    }

    {
      Statement touch{database, "UPDATE html_document SET revision = revision + 1, updated_ms = ?2 WHERE id = ?1", Preparation::kept};

      touch.bind(1, integer(request.id));
      touch.bind(2, now_ms);
      touch.finish();
    }

    transaction.commit();
    ++now.revision;
    reply.send(HtmlStored{.request_id = request.request_id, .stored = {.id = request.id, .change = HtmlChange::state, .version = now.version, .revision = now.revision, .entries = request.entries}});
  }

  void HtmlDocuments::remove(SqliteConnection& database, const RemoveHtml& request, EncodedReply<ConcurrentMemory>& reply) {
    Transaction transaction{database};
    const auto now = counters(database, request.id);
    Statement erase{database, "DELETE FROM html_document WHERE id = ?1", Preparation::kept};

    erase.bind(1, integer(request.id));
    erase.finish();
    transaction.commit();
    reply.send(HtmlStored{.request_id = request.request_id, .stored = {.id = request.id, .change = HtmlChange::removed, .version = now.version, .revision = now.revision + 1}});
  }

  void HtmlDocuments::read(SqliteConnection& database, const ReadHtml& request, EncodedReply<ConcurrentMemory>& reply) {
    Statement document{database, "SELECT version, revision, pane_id, title, html FROM html_document WHERE id = ?1", Preparation::kept};

    document.bind(1, integer(request.id));
    if (!document.next()) {
      throw RequestError{FailureCode::invalid_request, "No such document"};
    }

    struct Kept {
      Span key;
      Span value;
      HtmlOrigin origin;
    };

    Statement state{database, "SELECT key, value, origin FROM html_state WHERE document_id = ?1 ORDER BY key", Preparation::kept};
    ds::Vec<Kept, ConcurrentMemory> kept{memory_};

    text_.clear();
    state.bind(1, integer(request.id));
    while (state.next() && kept.size() < HtmlWireLimits::entries) {
      const auto origin = state.integer(2) == std::to_underlying(HtmlOrigin::user) ? HtmlOrigin::user : HtmlOrigin::agent;

      kept.push({.key = keep(state.text(0)), .value = keep(state.text(1)), .origin = origin});
    }

    ds::Vec<HtmlEntry, ConcurrentMemory> entries{memory_};

    entries.reserve(kept.size());
    for (const auto& entry : kept.view()) {
      entries.push({.key = view(entry.key), .value = view(entry.value), .origin = entry.origin});
    }

    reply.send(HtmlDocument{
        .request_id = request.request_id,
        .id = request.id,
        .version = static_cast<std::uint64_t>(document.integer(0)),
        .revision = static_cast<std::uint64_t>(document.integer(1)),
        .pane_id = static_cast<std::uint64_t>(document.integer(2)),
        .title = document.text(3),
        .html = document.text(4),
        .entries = entries.view(),
    });
  }

  void HtmlDocuments::list(SqliteConnection& database, const ListHtml& request, EncodedReply<ConcurrentMemory>& reply) {
    Statement documents{
        database,
        "SELECT id, version, pane_id, updated_ms, length(CAST(html AS BLOB)) + COALESCE((SELECT SUM(length(CAST(key AS BLOB)) + length(CAST(value AS BLOB))) FROM html_state s WHERE s.document_id = d.id), 0), title FROM html_document d ORDER BY updated_ms DESC, id LIMIT ?1",
        Preparation::kept,
    };

    struct Kept {
      HtmlSummary summary;
      Span title;
    };

    constexpr int title_column = 5;

    ds::Vec<Kept, ConcurrentMemory> kept{memory_};
    HtmlList result{.request_id = request.request_id};

    text_.clear();
    // One more than a reply lists, to tell a full list from a truncated one.
    documents.bind(1, static_cast<std::int64_t>(HtmlWireLimits::listed) + 1);
    while (documents.next()) {
      if (kept.size() == HtmlWireLimits::listed) {
        result.truncated = true;
        break;
      }

      kept.push({
          .summary = {
              .id = static_cast<std::uint64_t>(documents.integer(0)),
              .version = static_cast<std::uint64_t>(documents.integer(1)),
              .pane_id = static_cast<std::uint64_t>(documents.integer(2)),
              .updated_ms = documents.integer(3),
              .bytes = static_cast<std::uint32_t>(std::clamp<std::int64_t>(documents.integer(4), 0, std::numeric_limits<std::uint32_t>::max())),
          },
          .title = keep(documents.text(title_column)),
      });
    }

    ds::Vec<HtmlSummary, ConcurrentMemory> summaries{memory_};

    summaries.reserve(kept.size());
    for (const auto& entry : kept.view()) {
      auto& summary = summaries.push(entry.summary);

      summary.title = view(entry.title);
    }

    result.documents = summaries.view();
    reply.send(result);
  }

}
