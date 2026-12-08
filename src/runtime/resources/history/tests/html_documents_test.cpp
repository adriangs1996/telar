import std;
import telar.testing;
import telar.testing.test_memory;
import telar.base.memory.allocators;
import telar.runtime.resources.history.database;
import telar.runtime.resources.history.database.html_documents;
import telar.runtime.transport.connection;
import telar.wire.html;
import telar.wire.vocabulary;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;
  using namespace telar::runtime::resources::history;

  template <typename Message>
  Message decodeReply(const EncodedReply<ConcurrentMemory>& reply, std::span<Byte> storage_bytes) {
    DecodeStorage storage{storage_bytes};

    return Codec::decode<Message>(reply.payload(), storage);
  }

  // The failure code `run` threw, or nothing when it succeeded.
  template <typename Run>
  ds::Option<FailureCode> requestFailure(Run run) {
    try {
      if (const auto done = run(); !done) {
        return done.error().code();
      }

      return ds::none;
    } catch (const RequestError& error) {
      return error.code();
    }
  }

  struct Store {
    telar::testing::TestMemory adapter;
    Database database{adapter, ":memory:"};
    EncodedReply<ConcurrentMemory> reply{adapter};
    std::vector<Byte> storage = std::vector<Byte>(4 * 1024 * 1024);

    HtmlChangeBody put(const PutHtml& request) {
      check(database.putHtml(request, reply).has_value());
      return decodeReply<HtmlStored>(reply, storage).stored;
    }

    HtmlChangeBody write(std::uint64_t id, std::span<const HtmlEntry> entries) {
      check(database.writeHtmlState(WriteHtmlState{.request_id = 1, .id = id, .entries = entries}, reply).has_value());
      return decodeReply<HtmlStored>(reply, storage).stored;
    }

    HtmlDocument read(std::uint64_t id) {
      check(database.readHtml(ReadHtml{.request_id = 1, .id = id}, reply).has_value());
      return decodeReply<HtmlDocument>(reply, storage);
    }
  };

  void testPutGivesAnIdAndAReplaceAVersion() {
    Store store;
    const auto created = store.put(PutHtml{.request_id = 1, .pane_id = 7, .title = "Plan", .html = "<p>one</p>"});

    check(created.id != 0 && created.id < html_tag::id_limit && created.version == 1 && created.change == HtmlChange::page, "a new document has an id of sixty bits");

    const auto replaced = store.put(PutHtml{.request_id = 2, .id = created.id, .pane_id = 7, .title = "Plan", .html = "<p>two</p>"});
    const auto read = store.read(created.id);

    check(replaced.id == created.id && replaced.version == 2 && replaced.revision > created.revision, "a put of its id is its next version");
    check(read.html == "<p>two</p>" && read.title == "Plan" && read.pane_id == 7 && read.version == 2, "a read is the last page");
    check(requestFailure([&] {
            return store.database.putHtml(PutHtml{.request_id = 3, .id = created.id + 1, .html = "x"}, store.reply);
          }) == FailureCode::invalid_request,
          "a put names a document the history keeps");
  }

  void testStateIsWrittenKeyByKey() {
    Store store;
    const auto id = store.put(PutHtml{.request_id = 1, .title = "Form", .html = "<input>"}).id;
    const std::array first{HtmlEntry{.key = "name", .value = "\"Ada\"", .origin = HtmlOrigin::user}, HtmlEntry{.key = "count", .value = "1", .origin = HtmlOrigin::agent}};
    const auto written = store.write(id, first);
    const std::array second{HtmlEntry{.key = "count", .value = "2", .origin = HtmlOrigin::user}, HtmlEntry{.key = "name", .value = "", .origin = HtmlOrigin::agent}};
    const auto rewritten = store.write(id, second);
    const auto read = store.read(id);

    check(written.change == HtmlChange::state && written.entries.size() == 2, "a write tells the keys it wrote");
    check(rewritten.revision == written.revision + 1 && rewritten.version == 1, "a write is a revision, not a version");
    check(read.entries.size() == 1 && read.entries[0].key == "count" && read.entries[0].value == "2" && read.entries[0].origin == HtmlOrigin::user, "the last write of a key wins, and an empty value removes it");
  }

  void testStateKeepsToItsBytes() {
    Store store;
    const auto id = store.put(PutHtml{.request_id = 1, .html = "<p></p>"}).id;
    const std::string value(HtmlWireLimits::value_bytes, 'a');
    std::vector<std::string> keys;
    std::vector<HtmlEntry> entries;

    for (std::size_t index = 0; index * value.size() <= HtmlWireLimits::state_bytes; ++index) {
      keys.push_back("k" + std::to_string(index));
    }

    for (const auto& key : keys) {
      entries.push_back(HtmlEntry{.key = key, .value = value, .origin = HtmlOrigin::agent});
    }

    check(requestFailure([&] {
            return store.database.writeHtmlState(WriteHtmlState{.request_id = 1, .id = id, .entries = entries}, store.reply);
          }) == FailureCode::resource_limit,
          "a state past a mebibyte is refused");
    check(store.read(id).entries.empty(), "and none of it is kept");
  }

  void testRemoveAndList() {
    Store store;
    const auto kept = store.put(PutHtml{.request_id = 1, .title = "kept", .html = "a"}).id;
    const auto removed = store.put(PutHtml{.request_id = 2, .title = "removed", .html = "b"}).id;
    const std::array entry{HtmlEntry{.key = "k", .value = "1", .origin = HtmlOrigin::user}};

    static_cast<void>(store.write(removed, entry));
    check(store.database.removeHtml(RemoveHtml{.request_id = 3, .id = removed}, store.reply).has_value());
    check(decodeReply<HtmlStored>(store.reply, store.storage).stored.change == HtmlChange::removed, "a removal is told as one");
    check(store.database.listHtml(ListHtml{.request_id = 4}, store.reply).has_value());

    const auto list = decodeReply<HtmlList>(store.reply, store.storage);

    check(list.documents.size() == 1 && list.documents[0].id == kept && list.documents[0].title == "kept" && !list.truncated, "the list holds what is kept");
    check(requestFailure([&] {
            return store.database.readHtml(ReadHtml{.request_id = 5, .id = removed}, store.reply);
          }) == FailureCode::invalid_request,
          "a removed document is gone");
  }

  void testTagsCollapseToOneLine() {
    telar::testing::TestMemory adapter;
    ds::String<ConcurrentMemory> out{adapter};
    ds::Array<char, html_tag::max_bytes> row{};
    std::string text = "before\n";

    for (std::uint16_t index = 1; index <= 3; ++index) {
      text.append(row.data(), html_tag::format(row.viewMut(), 42, index, 3));
      text.push_back('\n');
    }

    text += "after";
    database::collapseHtmlTags(text, out, [](std::uint64_t id) {
      return id == 42 ? std::string_view{"Plan"} : std::string_view{};
    });

    const auto id = html_tag::formatId(42);
    const auto expected = "before\n[HTML: Plan \xC2\xB7 t:" + std::string{id.data(), id.size()} + "]\n\n\nafter";

    check(out.view() == expected, "a document's rows are one line that names it");
  }

  const telar::testing::Case case_put{"html_documents.put_gives_an_id_and_a_replace_a_version", testPutGivesAnIdAndAReplaceAVersion};
  const telar::testing::Case case_state{"html_documents.state_is_written_key_by_key", testStateIsWrittenKeyByKey};
  const telar::testing::Case case_state_bytes{"html_documents.state_keeps_to_its_bytes", testStateKeepsToItsBytes};
  const telar::testing::Case case_remove_and_list{"html_documents.remove_and_list", testRemoveAndList};
  const telar::testing::Case case_collapse{"html_documents.tags_collapse_to_one_line", testTagsCollapseToOneLine};

}
