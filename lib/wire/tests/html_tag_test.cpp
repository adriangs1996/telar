import std;
import telar.testing;
import telar.wire.html;
import telar.wire.vocabulary;
import telar.base.ds;

namespace {

  using telar::testing::check;

  using namespace telar;

  // What format writes for one row of a document.
  std::string formatted(std::uint64_t id, std::uint16_t row, std::uint16_t rows) {
    ds::Array<char, html_tag::max_bytes> output{};
    const auto size = html_tag::format(output.viewMut(), id, row, rows);

    return std::string{output.data(), size};
  }

  void testFormatThenFindIsTheSameTag() {
    const std::uint64_t id = html_tag::id_limit - 1;
    const auto row = formatted(id, 3, 12);
    const auto text = "  $ " + row + "  ";
    const auto tag = html_tag::find(text);

    check(row.size() <= html_tag::max_bytes, "a row fits max_bytes");
    check(tag && tag->id == id && tag->row == 3 && tag->rows == 12, "the tag found is the one written");
    check(tag && tag->offset == 4 && tag->size == row.size(), "where it lies in the row");
    check(html_tag::parseId(std::string_view{html_tag::formatId(id).data(), html_tag::id_characters}) == id, "an id reads back");
  }

  void testRefusesWhatIsNotATag() {
    const auto good = formatted(42, 1, 2);

    for (const std::string text : {
             std::string{"\xE2\x9F\xA6t:0000000000ZZ 1/2\xE2\x9F\xA7"},
             std::string{"\xE2\x9F\xA6t:000000000001 0/2\xE2\x9F\xA7"},
             std::string{"\xE2\x9F\xA6t:000000000001 3/2\xE2\x9F\xA7"},
             std::string{"\xE2\x9F\xA6t:000000000001 1/201\xE2\x9F\xA7"},
             std::string{"\xE2\x9F\xA6t:000000000001 01/2\xE2\x9F\xA7"},
             std::string{"\xE2\x9F\xA6t:000000000001 1/2"},
             std::string{"\xE2\x9F\xA6t:00000000001 1/2\xE2\x9F\xA7"},
             good.substr(0, good.size() - 1),
         }) {
      check(!html_tag::find(text), "a malformed tag is no tag");
    }

    // One malformed tag before a good one does not hide it.
    const auto mixed = std::string{"\xE2\x9F\xA6t:x "} + good;
    check(html_tag::find(mixed) && html_tag::find(mixed)->id == 42, "the next tag is still found");
  }

  void testRefusesAnIdPastSixtyBits() {
    check(!html_tag::parseId("zzzzzzzzzzzzz"), "thirteen characters are no id");
    check(!html_tag::parseId("0000000000AB"), "uppercase is not the alphabet");
    check(!html_tag::parseId("0000000000il"), "nor are the letters it leaves out");
  }

  const telar::testing::Case case_format_then_find{"html_tag.format_then_find_is_the_same_tag", testFormatThenFindIsTheSameTag};
  const telar::testing::Case case_refuses_what_is_not_a_tag{"html_tag.refuses_what_is_not_a_tag", testRefusesWhatIsNotATag};
  const telar::testing::Case case_refuses_an_id_past_sixty_bits{"html_tag.refuses_an_id_past_sixty_bits", testRefusesAnIdPastSixtyBits};

}
