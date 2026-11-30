module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.terminal.control:cursor_report;

import std;
import telar.base.memory.allocators;
import :reply;
import :vt_state;
import telar.base.ds;

export namespace telar::runtime::control {

  // Generic over the caller's allocator, so it stays here.
  template <Allocator Memory>
  [[tbc::generic]] void cursorReport(Reply<Memory>& reply, Position position, bool extended) {
    constexpr std::size_t maximum_cursor_reply = 32;
    ds::Array<char, maximum_cursor_reply> encoded{};
    // One mutable borrow of the buffer, which `length` walks.
    const auto output = encoded.viewMut();
    std::size_t length = 0;
    const auto put = [&](char byte) {
      output[length++] = byte;
    };

    const auto number = [&](unsigned value) {
      const auto rest = output.subspan(length);
      const auto result = std::to_chars(rest.data(), std::to_address(rest.end()), value);

      // to_chars reports success as the errc of value 0, which names no error.
      TELAR_ASSERT(std::to_underlying(result.ec) == 0);
      length += std::string_view{rest.data(), result.ptr}.size();
    };

    put('\x1b');
    put('[');
    if (extended) {
      put('?');
    }

    number(static_cast<unsigned>(position.row) + 1);
    put(';');
    number(static_cast<unsigned>(position.column) + 1);
    if (extended) {
      put(';');
      put('1');
    }

    put('R');
    reply.append(std::string_view{std::span<const char>{output}.first(length)});
  }

}
