#include <cstddef>
#include <utility>

#include "scrollback.hpp"

namespace telar::terminal {

  Scrollback::Scrollback(std::size_t budget) noexcept : budget_{budget} {}

  std::size_t Scrollback::bytes() const noexcept {
    return bytes_;
  }

  std::size_t Scrollback::size() const noexcept {
    return lines_.size();
  }

  // Lines are kept oldest first, and the newest is appended last.
  // Each line counts its bytes against the budget.

  // Drops the oldest lines until the scrollback fits its budget.
  void Scrollback::trim(std::size_t budget) noexcept {
    while (bytes_ > budget && !lines_.empty()) {
      bytes_ -= lines_.front().size();
      lines_.pop_front();
    }
  }

  void Scrollback::pinCursor(std::size_t index) noexcept {
    // Counts from the oldest line, so trim must shift it.
    pinned_ = index;
  }

  bool Scrollback::holds(std::size_t index) const noexcept {
    return index < lines_.size();
  }

  bool Scrollback::empty() const noexcept { return lines_.empty(); }

  // Takes the line; its bytes count against the budget.
  void Scrollback::append(Line line) {
    bytes_ += line.size();
    lines_.push_back(std::move(line));
  }

  std::size_t Scrollback::pinned() const noexcept {
    return pinned_;
  }

}
