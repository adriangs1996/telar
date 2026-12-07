export module telar.runtime.terminal.text_reader.engine.glyph;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.terminal.control;
import telar.base.ds;

export namespace telar::runtime::control {

  ds::Option<std::uint32_t> glyphCodepoint(std::string_view value) noexcept;

  // The keys of a glyph request's options that telar reads.
  enum class GlyphKey : std::uint8_t {
    codepoint,
    reply,
  };

  tbc::val_a<ds::Option<std::string_view>> glyphOption(tbc::val_a<std::string_view> options, GlyphKey key) noexcept;

  // The current C++ clients have no session-glyph renderer. Advertise an empty
  // format set and reject registrations, rather than claiming invisible glyphs.
  void glyph(std::string_view request, Reply<ConcurrentMemory>& reply);

}
