module telar.wire.html;

import std;
import telar.wire.vocabulary;
import telar.base.ds;
import telar.base.text;

namespace telar {

  void PutHtml::validate() const {
    if (id >= html_tag::id_limit) {
      throw EncodingError{"Invalid document id"};
    }
  }

  void CreateHtmlPane::validate() const {
    if (id >= html_tag::id_limit) {
      throw EncodingError{"Invalid document id"};
    }
  }

  namespace html_tag {

    namespace {

      // A number of one to three digits, from one to `HtmlWireLimits::rows`.
      [[nodiscard]] ds::Option<std::uint16_t> parseCount(std::string_view text) noexcept {
        const auto value = text.size() > 3 || text.starts_with('0') ? ds::Option<std::uint16_t>{} : runtime::parseExact<std::uint16_t>(text);
        if (!value || *value > HtmlWireLimits::rows) {
          return ds::none;
        }

        return value;
      }

      // The tag that starts at `at`, which holds `open`.
      [[nodiscard]] ds::Option<Tag> parse(std::string_view text, std::size_t at) noexcept {
        const auto body_start = at + open.size();
        const auto end = text.find(close, body_start);
        // `<id> k/N`: the id, a space and at most seven more bytes.
        if (end == std::string_view::npos || end - body_start > id_characters + 8) {
          return ds::none;
        }

        const auto body = text.substr(body_start, end - body_start);
        if (body.size() < id_characters + 4 || body[id_characters] != ' ') {
          return ds::none;
        }

        const auto id = parseId(body.substr(0, id_characters));
        const auto counts = body.substr(id_characters + 1);
        const auto slash = counts.find('/');
        if (!id || slash == std::string_view::npos) {
          return ds::none;
        }

        const auto row = parseCount(counts.substr(0, slash));
        const auto rows = parseCount(counts.substr(slash + 1));
        if (!row || !rows || *row > *rows) {
          return ds::none;
        }

        return Tag{.id = *id, .row = *row, .rows = *rows, .offset = at, .size = end + close.size() - at};
      }

    }

    ds::Option<Tag> find(std::string_view text, std::size_t from) noexcept {
      while (from < text.size()) {
        const auto at = text.find(open, from);
        if (at == std::string_view::npos) {
          return ds::none;
        }

        if (auto tag = parse(text, at)) {
          return tag;
        }

        from = at + open.size();
      }

      return ds::none;
    }

    std::size_t format(std::span<char> output, std::uint64_t id, std::uint16_t row, std::uint16_t rows) noexcept {
      const auto text = formatId(id);
      const auto written = std::format_to_n(output.data(), static_cast<std::ptrdiff_t>(output.size()), "{}{} {}/{}{}", open, std::string_view{text.data(), text.size()}, row, rows, close);

      return std::min(output.size(), static_cast<std::size_t>(written.size));
    }

  }

}
