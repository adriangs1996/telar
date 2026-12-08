#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cstddef>
#include <cstdint>
#include <string>

import telar.testing;
import telar.gui.application.tests.session_fixture;
import telar.gui.application;
import telar.wire.clients;
import telar.wire.clipboard;
import telar.wire.html;
import telar.base.ds;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

namespace {

  using telar::testing::check;
  using namespace telar;
  using namespace telar::gui;
  using namespace telar::gui::application::tests::session_fixture;

  constexpr std::uint64_t document = 42;

  // The rows `telar html put` prints for document 42, three of them, between two lines of text.
  std::string taggedRows() {
    ds::Array<char, html_tag::max_bytes> row{};
    std::string text = "before\n";

    for (std::uint16_t index = 1; index <= 3; ++index) {
      text.append(row.data(), html_tag::format(row.viewMut(), document, index, 3));
      text.push_back('\n');
    }

    return text + "after";
  }

  void aDocumentIsReadOnceAndCopiesAsItsTitle() {
    SystemAllocator memory;
    Transport transport;
    TestSession client{memory, transport};

    openFirstPane(client, transport);
    check(transport.count(ClientTag::watch_html) == 1, "a window follows the documents' changes from the start");

    const auto rows = taggedRows();
    const auto id = html_tag::formatId(document);
    const std::string name{id.data(), id.size()};

    check(deliver(client, PaneClipboard{.pane_id = 1, .bytes = byteView(rows)}) == application::Change::clipboard, "a copy reaches the clipboard");
    check(client.clipboard() == "before\n[HTML: untitled \xC2\xB7 t:" + name + "]\nafter", "a document the window has not read copies as one line");

    application::html::want(client, document);
    application::html::want(client, document);
    check(transport.count(ClientTag::read_html) == 1, "a document is read once");

    const auto read = transport.last<ReadHtml>();

    check(deliver(client, HtmlDocument{.request_id = read.request_id, .id = document, .version = 1, .revision = 1, .title = "Plan", .html = "<p>"}) == application::Change::html, "the read's answer is kept");
    deliver(client, PaneClipboard{.pane_id = 1, .bytes = byteView(rows)});
    check(client.clipboard() == "before\n[HTML: Plan \xC2\xB7 t:" + name + "]\nafter", "a document copies as its title");
  }

  void aMeasureIsAnsweredOnceThePageMeasured() {
    SystemAllocator memory;
    Transport transport;
    TestSession client{memory, transport};

    openFirstPane(client, transport);
    const auto id = html_tag::formatId(document);
    const auto replies = transport.count(ClientTag::complete_client_command);

    deliver(client, ClientCommand{.request_id = 5, .route = {.id = 3, .generation = 1}, .action = ClientAction::html_measure, .target_id = 1, .text = {id.data(), id.size()}});
    check(transport.count(ClientTag::complete_client_command) == replies, "a measure waits for the page");
    check(application::html::measuring(client) && application::html::measuring(client)->document == document, "the window owes the measure");

    application::html::measured(client, 9);

    const auto reply = transport.last<CompleteClientCommand>();

    check(reply.request_id == 5 && reply.value == 9 && reply.status == ClientCommandStatus::applied && !application::html::measuring(client), "the measure is answered with the page's rows");
  }

  const telar::testing::Case case_read{"html_session.a_document_is_read_once_and_copies_as_its_title", aDocumentIsReadOnceAndCopiesAsItsTitle};
  const telar::testing::Case case_measure{"html_session.a_measure_is_answered_once_the_page_measured", aMeasureIsAnsweredOnceThePageMeasured};

}
