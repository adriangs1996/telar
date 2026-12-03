module;
#include "telar_base/diagnostics/config.hpp"

module telar.base.ds;

import std;

namespace telar::ds {
  namespace {
    // Holds what std::vformat_to writes and hands it to `append` a chunk at a time, so that
    // formatting into a String neither allocates nor appends a byte at a time.
    class FormatChunks {
    public:
      using value_type = char;

      FormatChunks(void* target, void (*append)(void*, std::string_view)) noexcept
          : target_(target),
            append_(append) {}

      // NOLINTNEXTLINE(readability-identifier-naming): the name std::back_insert_iterator calls.
      void push_back(char character) {
        if (used_ == bytes_.size()) {
          flush();
        }

        bytes_.atMut(used_) = character;
        ++used_;
      }

      void flush() {
        if (used_ != 0) {
          TELAR_CHECK(append_ != nullptr);
          append_(target_, {bytes_.data(), used_});
          used_ = 0;
        }
      }

    private:
      static constexpr std::size_t chunk_size = 256;

      void* target_;
      void (*append_)(void*, std::string_view);
      Array<char, chunk_size> bytes_{};
      std::size_t used_ = 0;
    };
  }

  void vformatTo(void* target, void (*append)(void*, std::string_view), std::string_view format, std::format_args arguments) {
    FormatChunks chunks{target, append};

    std::vformat_to(std::back_inserter(chunks), format, arguments);
    chunks.flush();
  }
}
