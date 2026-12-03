export module telar.runtime.terminal.control:cursor_report;

import std;
import telar.base.memory.allocators;
import :reply;
import :vt_state;

export namespace telar::runtime::control {

  // Generic over the caller's allocator, so it stays here.
  template <Allocator Memory>
  [[tbc::generic]] void cursorReport(Reply<Memory>& reply, Position position, bool extended) {
    constexpr std::size_t maximum_cursor_reply = 32;
    ReplyText<maximum_cursor_reply> encoded;

    encoded.put('\x1b');
    encoded.put('[');
    if (extended) {
      encoded.put('?');
    }

    encoded.number(static_cast<unsigned>(position.row) + 1);
    encoded.put(';');
    encoded.number(static_cast<unsigned>(position.column) + 1);
    if (extended) {
      encoded.put(';');
      encoded.put('1');
    }

    encoded.put('R');
    reply.append(encoded.view());
  }

}
