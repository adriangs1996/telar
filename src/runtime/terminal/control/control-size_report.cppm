export module telar.runtime.terminal.control:size_report;

import std;
import telar.base.memory.allocators;
import telar.vocabulary;
import :reply;

export namespace telar::runtime::control {

  enum class SizeReport : std::uint8_t {
    pixels = 4,
    cell = 6,
    text = 8,
    screen = 9,
    event = 48,
  };

  // The CSI that begins a report: its number is the request's.
  constexpr std::string_view sizeReportPrefix(SizeReport kind) noexcept {
    switch (kind) {
    case SizeReport::pixels:
      return "\x1b[4;";
    case SizeReport::cell:
      return "\x1b[6;";
    case SizeReport::text:
      return "\x1b[8;";
    case SizeReport::screen:
      return "\x1b[9;";
    case SizeReport::event:
      return "\x1b[48;";
    }

    // A value outside the enum reports as an event.
    return "\x1b[48;";
  }

  // Generic over the caller's allocator, so it stays here.
  template <SizeReport Kind, Allocator Memory>
  [[tbc::generic]] void sizeReport(Reply<Memory>& reply, TerminalSize size) {
    // Two uint16 dimensions and two uint32 products fit, including separators.
    constexpr std::size_t maximum_reply_bytes = 48;
    static_assert(sizeof(size.rows) == sizeof(std::uint16_t));
    static_assert(sizeof(size.cols) == sizeof(std::uint16_t));
    static_assert(sizeof(size.cell_height_px) == sizeof(std::uint16_t));
    static_assert(sizeof(size.cell_width_px) == sizeof(std::uint16_t));
    constexpr std::string_view prefix = sizeReportPrefix(Kind);
    ReplyText<maximum_reply_bytes> encoded;

    encoded.text(prefix);
    if constexpr (Kind == SizeReport::pixels) {
      encoded.number(static_cast<std::uint64_t>(size.rows) * size.cell_height_px);
      encoded.put(';');
      encoded.number(static_cast<std::uint64_t>(size.cols) * size.cell_width_px);
    } else if constexpr (Kind == SizeReport::cell) {
      encoded.number(size.cell_height_px);
      encoded.put(';');
      encoded.number(size.cell_width_px);
    } else {
      encoded.number(size.rows);
      encoded.put(';');
      encoded.number(size.cols);
      if constexpr (Kind == SizeReport::event) {
        encoded.put(';');
        encoded.number(static_cast<std::uint64_t>(size.rows) * size.cell_height_px);
        encoded.put(';');
        encoded.number(static_cast<std::uint64_t>(size.cols) * size.cell_width_px);
      }
    }

    encoded.put('t');
    reply.append(encoded.view());
  }

}
