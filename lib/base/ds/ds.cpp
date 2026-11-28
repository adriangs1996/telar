module telar.base.ds;

import std;

namespace telar::ds {
  namespace {
    struct FormatChunkBuffer {
      void* target;
      void (*append)(void*, std::string_view);
      Array<char, 256> bytes{};
      std::size_t used = 0;

      void push(char character) {
        if (used == bytes.size()) {
          flush();
        }

        bytes.atMut(used) = character;
        ++used;
      }

      void flush() {
        if (used != 0) {
          append(target, {bytes.data(), used});
          used = 0;
        }
      }
    };

    class FormatChunkAppender {
    public:
      using difference_type = std::ptrdiff_t;

      explicit FormatChunkAppender(FormatChunkBuffer* buffer) noexcept
          : buffer_(buffer) {}

      FormatChunkAppender& operator=(char character) {
        buffer_->push(character);
        return *this;
      }

      FormatChunkAppender& operator*() noexcept {
        return *this;
      }

      FormatChunkAppender& operator++() noexcept {
        return *this;
      }

      FormatChunkAppender operator++(int) noexcept {
        return *this;
      }

    private:
      FormatChunkBuffer* buffer_;
    };
  }

  void vformatTo(void* target, void (*append)(void*, std::string_view), std::string_view format, std::format_args arguments) {
    FormatChunkBuffer buffer{.target = target, .append = append};

    std::vformat_to(FormatChunkAppender{&buffer}, format, arguments);
    buffer.flush();
  }
}
