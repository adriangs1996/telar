module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.terminal.control:reply;

import std;
import telar.base.memory.allocators;
import :pty_response_queue;
import telar.base.ds;
import telar.wire.vocabulary;

export namespace telar::runtime::control {

  // How Reply::hex spells a number: at least `width` digits, in upper or lower case.
  struct HexFormat {
    unsigned width = 1;
    bool upper = false;
  };

  // A reply spelled in a fixed buffer, so it is appended whole. Its methods borrow it one call at a
  // time, as the closures that shared its length could not.
  template <std::size_t Capacity>
  class [[tbc::generic]] ReplyText {
  public:
    void put(char byte) noexcept {
      bytes_.atMut(length_++) = byte;
    }

    void text(std::string_view part) noexcept {
      std::ranges::copy(part, bytes_.viewMut().subspan(length_, part.size()).begin());
      length_ += part.size();
    }

    void number(std::uint64_t value) noexcept {
      const auto rest = bytes_.viewMut().subspan(length_);
      const auto formatted = std::to_chars(rest.data(), std::to_address(rest.end()), value);

      // to_chars reports success as the errc of value 0, which names no error.
      TELAR_ASSERT(std::to_underlying(formatted.ec) == 0);
      length_ += std::string_view{rest.data(), formatted.ptr}.size();
    }

    [[nodiscard]] std::size_t room() const noexcept {
      return Capacity - length_;
    }

    [[nodiscard]] std::string_view view() const noexcept {
      return std::string_view{bytes_.data(), length_};
    }

  private:
    ds::Array<char, Capacity> bytes_{};
    std::size_t length_ = 0;
  };

  // Generic over the caller's allocator, so it stays here.
  template <Allocator Memory>
  class [[tbc::generic]] Reply {
    // The bytes a sealed reply moved out of its overflow, in their memory's region `a`.
    struct Storage {
      explicit Storage(tbc::view<ds::Vec<std::uint8_t, Memory>&&, tbc::lt::a> moved)
          : bytes(std::move(moved)) {}

      tbc::val_a<ds::Vec<std::uint8_t, Memory>> bytes;
    };

  public:
    static constexpr std::size_t maximum_bytes = PtyResponseQueue::total_byte_capacity;

    explicit Reply(Memory& memory)
        : memory_(memory),
          overflow_(memory) {}

    Reply(const Reply&) = delete;
    Reply& operator=(const Reply&) = delete;
    Reply(Reply&&) = delete;
    Reply& operator=(Reply&&) = delete;
    ~Reply() = default;

    void append(std::string_view text) {
      if (text.empty()) {
        return;
      }

      if (owned_) {
        rejectSealedAppend();
      }

      if (text.size() > maximum_bytes - size_) {
        throw std::length_error{"Control reply exceeds its configured limit"};
      }

      const auto bytes = byteView(text);
      if (size_ + bytes.size() <= inline_.size()) {
        std::ranges::copy(bytes, inline_.viewMut().subspan(size_, bytes.size()).begin());
      } else {
        if (overflow_.empty()) {
          overflow_.reserve(std::max(inline_.size() * 2, size_ + bytes.size()));
          overflow_.extend(inline_.view().first(size_));
        }

        if (size_ + bytes.size() > overflow_.capacity()) {
          overflow_.reserve(std::min(maximum_bytes, std::max(size_ + bytes.size(), overflow_.capacity() * 2)));
        }

        overflow_.extend(bytes);
      }

      size_ += bytes.size();
    }

    void number(std::uint64_t value) {
      ds::Array<char, std::numeric_limits<std::uint64_t>::digits10 + 1> bytes{};
      const auto output = bytes.viewMut();
      const auto formatted = std::to_chars(output.data(), std::to_address(output.end()), value);

      append(std::string_view{bytes.data(), formatted.ptr});
    }

    void hex(std::uint64_t value, HexFormat format) {
      constexpr std::string_view lower_digits = "0123456789abcdef";
      constexpr std::string_view upper_digits = "0123456789ABCDEF";
      ds::Array<char, sizeof(value) * 2> bytes{};
      const auto width = std::min<unsigned>(format.width, bytes.size());
      const auto digits = format.upper ? upper_digits : lower_digits;
      auto offset = bytes.size();

      // Zero still spells one digit.
      while (true) {
        bytes.atMut(--offset) = digits[value & (digits.size() - 1)];
        value >>= 4U;
        if (value == 0) {
          break;
        }
      }

      while (bytes.size() - offset < width) {
        bytes.atMut(--offset) = '0';
      }

      const auto spelled = bytes.view().subspan(offset);

      append(std::string_view{spelled.begin(), spelled.end()});
    }

    template <typename Sink>
    bool publish(Sink& queue) {
      if (size_ == 0) {
        return true;
      }

      if (size_ <= inline_.size()) {
        return queue.tryPush(std::span<const std::uint8_t>{inline_}.first(size_));
      }

      seal();
      return queue.tryPushOwned(owned_->bytes, owned_);
    }

    void seal() {
      if (size_ > inline_.size() && !owned_) {
        owned_ = std::allocate_shared<Storage>(AllocatorRef<Storage, Memory>{memory_}, std::move(overflow_));
      }
    }

    void clear() noexcept {
      size_ = 0;
      overflow_.clear();
      owned_.reset();
    }

    [[nodiscard]] std::size_t size() const noexcept {
      return size_;
    }

    void discard() noexcept {
      clear();
      overflow_ = ds::Vec<std::uint8_t, Memory>{overflow_.memory()};
    }

  private:
    [[noreturn, gnu::cold, gnu::noinline]] static void rejectSealedAppend() {
      throw std::logic_error{"Cannot append to a sealed control reply"};
    }

    Memory& memory_;
    ds::Array<std::uint8_t, PtyResponseQueue::message_byte_capacity> inline_{};
    ds::Vec<std::uint8_t, Memory> overflow_;
    std::shared_ptr<Storage> owned_;
    std::size_t size_ = 0;
  };

}
