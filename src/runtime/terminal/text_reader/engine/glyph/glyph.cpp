module telar.runtime.terminal.text_reader.engine.glyph;
import telar.base.ds;
import telar.base.text;

namespace telar::runtime::control {

  ds::Option<std::uint32_t> glyphCodepoint(std::string_view value) noexcept {
    if (value.starts_with('+')) {
      value.remove_prefix(1);
    }

    constexpr std::uint32_t maximum_codepoint = (1U << 21U) - 1;
    constexpr unsigned hexadecimal_base = 16;
    const auto result = unsignedNumber<std::uint32_t>(value, maximum_codepoint, hexadecimal_base);

    return result ? ds::Option{*result} : ds::none;
  }

  tbc::val_a<ds::Option<std::string_view>> glyphOption(tbc::val_a<std::string_view> options, GlyphKey key) noexcept {
    const std::string_view name = key == GlyphKey::codepoint ? "cp" : "reply";
    ds::Option<std::string_view> result;

    while (!options.empty()) {
      const auto end = options.find(';');
      const auto pair = textPrefix(options, end);
      const auto separator = pair.find('=');
      if (separator != std::string_view::npos && textPrefix(pair, separator) == name) {
        result = textAfter(pair, separator + 1);
      }

      if (end == std::string_view::npos) {
        break;
      }

      options.remove_prefix(end + 1);
    }

    return result;
  }

  void glyph(std::string_view request, Reply<ConcurrentMemory>& reply) {
    if (request.empty() || (request.size() > 1 && request[1] != ';')) {
      return;
    }

    const auto options = request.size() > 1 ? request.substr(2) : std::string_view{};

    switch (request.front()) {
    case 's':
      reply.append("\x1b_25a1;s;fmt=\x1b\\");
      break;
    case 'q': {
      const auto encoded = glyphOption(options, GlyphKey::codepoint);
      const auto codepoint = encoded ? glyphCodepoint(*encoded) : ds::none;
      if (codepoint) {
        reply.append("\x1b_25a1;q;cp=");
        reply.hex(*codepoint, {.width = 1});
        reply.append(";status=\x1b\\");
      }

      break;
    }
    case 'r': {
      const auto payload_separator = options.rfind(';');
      if (payload_separator == std::string_view::npos) {
        return;
      }

      const auto metadata = options.substr(0, payload_separator);
      if (glyphOption(metadata, GlyphKey::reply) == "0") {
        return;
      }

      const auto encoded = glyphOption(metadata, GlyphKey::codepoint);
      const auto codepoint = encoded ? glyphCodepoint(*encoded) : ds::none;

      reply.append("\x1b_25a1;r;cp=");
      reply.hex(codepoint.valueOr(0), {.width = 1});
      reply.append(";status=1;reason=unsupported_format\x1b\\");
      break;
    }
    case 'c':
      reply.append("\x1b_25a1;c;status=0\x1b\\");
      break;
    default:
      break;
    }
  }

}
