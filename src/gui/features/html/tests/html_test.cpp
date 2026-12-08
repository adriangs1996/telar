import std;
import telar.testing;
import telar.testing.test_memory;
import telar.base.memory.allocators;
import telar.gui.features.html;
import telar.wire.clients;
import telar.wire.html;
import telar.wire.vocabulary;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::gui::features::html;

  constexpr std::uint64_t id = 42;

  // Reads document `id` as the runtime answers it: version 1, revision 1, key `step`.
  void load(State& state) {
    const auto read = want(state, id);

    check(read && read->id == id, "an unknown document is read");
    reading(state, id, 7);
    check(!want(state, id), "and read once");

    const std::array entries{HtmlEntry{.key = "step", .value = "1", .origin = HtmlOrigin::agent}};

    check(receive(state, HtmlDocument{.request_id = 7, .id = id, .version = 1, .revision = 1, .title = "Plan", .html = "<p>", .entries = entries}));
  }

  void keepsWhatTheRuntimeSays() {
    telar::testing::TestMemory memory;
    State state{memory};

    load(state);
    const auto* kept = document(state, id);

    check(kept != nullptr && kept->title.view() == "Plan" && kept->state.size() == 1 && kept->state[0].value.view() == "1");

    // The next revision is kept in place; an empty value removes its key.
    const std::array next{HtmlEntry{.key = "name", .value = "\"Ada\"", .origin = HtmlOrigin::user}, HtmlEntry{.key = "step", .value = "", .origin = HtmlOrigin::agent}};

    check(receive(state, HtmlChangeBody{.id = id, .change = HtmlChange::state, .version = 1, .revision = 2, .entries = next}) == Changed::state);
    kept = document(state, id);
    check(kept->revision == 2 && kept->state.size() == 1 && kept->state[0].key.view() == "name" && kept->state[0].origin == HtmlOrigin::user);
    check(receive(state, HtmlChangeBody{.id = id, .change = HtmlChange::state, .version = 1, .revision = 2, .entries = next}) == Changed::none, "a change it has is no change");
  }

  void readsAgainWhatItMissed() {
    telar::testing::TestMemory memory;
    State state{memory};

    load(state);
    check(receive(state, HtmlChangeBody{.id = id, .change = HtmlChange::state, .version = 1, .revision = 3}) == Changed::state);
    check(document(state, id) == nullptr && want(state, id), "a skipped revision is read again");

    reading(state, id, 8);
    check(receive(state, HtmlDocument{.request_id = 8, .id = id, .version = 2, .revision = 3, .html = "<p>2"}));
    check(receive(state, HtmlChangeBody{.id = id, .change = HtmlChange::page, .version = 3, .revision = 4}) == Changed::page && want(state, id), "a new page is read again");
    check(receive(state, HtmlChangeBody{.id = 9, .change = HtmlChange::page, .version = 1, .revision = 1}) == Changed::none, "a document no view shows is not read");
  }

  void aDocumentNotKeptStaysText() {
    telar::testing::TestMemory memory;
    State state{memory};

    static_cast<void>(want(state, id));
    reading(state, id, 7);
    check(fail(state, 7) && !fail(state, 7), "the read's failure is the document's");
    check(document(state, id) == nullptr && !want(state, id), "it is not read again");
  }

  void measuresOneAtATime() {
    telar::testing::TestMemory memory;
    State state{memory};
    const auto text = html_tag::formatId(id);
    ClientCommand command{.request_id = 3, .route = {.id = 5, .generation = 1}, .action = ClientAction::html_measure, .target_id = 11, .text = {text.data(), text.size()}};

    check(measure(state, command) && !measure(state, command), "one measure is owed at a time");
    check(measuring(state)->document == id && measuring(state)->pane_id == 11);

    const auto reply = measured(state, 9);

    check(reply && reply->value == 9 && reply->status == ClientCommandStatus::applied && reply->route.id == 5 && reply->target_id == 11 && reply->request_id == 3);
    check(!measuring(state) && !measured(state, 9), "it is answered once");
    command.text = "not an id";
    check(!measure(state, command));
  }

  void slotsGroupTheRowsOfADocument() {
    telar::testing::TestMemory memory;
    ds::Vec<Slot, Memory> slots{memory};
    ds::Array<char, html_tag::max_bytes> row{};
    // The block's rows 3 and 4 of 5 show, at view rows 0 and 1, four columns in.
    for (std::uint16_t index = 3; index <= 4; ++index) {
      const std::string line = "  > " + std::string{row.data(), html_tag::format(row.viewMut(), id, index, 5)};
      std::vector<std::uint16_t> columns;

      for (std::size_t byte = 0; byte < line.size(); ++byte) {
        columns.push_back(static_cast<std::uint16_t>(byte < 4 ? byte : 4 + (byte - 4) / 3));
      }

      scanRow(line, columns, index - 3, slots);
    }

    scanRow("no tag here", {}, 2, slots);
    check(slots.size() == 1 && slots[0].first_row == -2 && slots[0].low == 0 && slots[0].high == 1 && slots[0].rows == 5 && slots[0].column == 4);

    // The same document printed again further down is a block of its own.
    const std::string again{row.data(), html_tag::format(row.viewMut(), id, 1, 5)};
    std::vector<std::uint16_t> columns(again.size(), 0);

    scanRow(again, columns, 9, slots);
    check(slots.size() == 2 && slots[1].first_row == 9 && slots[0].high == 1, "a second printing is a second block");
  }

  const telar::testing::Case case_keeps{"html.keeps_what_the_runtime_says", keepsWhatTheRuntimeSays};
  const telar::testing::Case case_missed{"html.reads_again_what_it_missed", readsAgainWhatItMissed};
  const telar::testing::Case case_missing{"html.a_document_not_kept_stays_text", aDocumentNotKeptStaysText};
  const telar::testing::Case case_measure{"html.measures_one_at_a_time", measuresOneAtATime};
  const telar::testing::Case case_slots{"html.slots_group_the_rows_of_a_document", slotsGroupTheRowsOfADocument};

}
