#pragma once

#include <utility>

namespace telar::gui::platform {

  // Owns one Core Foundation reference: the CFRelease that balances the Create or Copy call that
  // returned it. Empty when that call returned null.
  template <typename Value>
  class NativeReference {
  public:
    NativeReference() noexcept = default;

    [[tbc::unchecked("value is null or a reference the caller owns, from a Create or Copy call or a retain, that nothing else releases")]] explicit NativeReference(Value value) noexcept
        : value_(value) {}

    ~NativeReference() {
      reset();
    }

    NativeReference(const NativeReference&) = delete;
    NativeReference& operator=(const NativeReference&) = delete;

    NativeReference(NativeReference&& other) noexcept
        : value_(std::exchange(other.value_, nullptr)) {}

    NativeReference& operator=(NativeReference&& other) noexcept {
      if (this != &other) {
        [[tbc::unsafe("other owned its reference, and hands it over: exchange leaves other without it")]] {
          reset(std::exchange(other.value_, nullptr));
        }
      }

      return *this;
    }

    [[nodiscard]] Value get() const noexcept {
      return value_;
    }

    explicit operator bool() const noexcept {
      return value_ != nullptr;
    }

    void reset() noexcept {
      if (value_ != nullptr) {
        [[tbc::unsafe("value_ is the one reference this object owns, which the constructor's or reset's caller handed over, and CFRelease balances it once: value_ is cleared after it")]] {
          CFRelease(value_);
        }

        value_ = nullptr;
      }
    }

    [[tbc::unchecked("value is null or a reference the caller owns, from a Create or Copy call or a retain, that nothing else releases")]] void reset(Value value) noexcept {
      reset();
      value_ = value;
    }

    // Hands the reference to a caller that releases it.
    [[nodiscard]] Value release() noexcept {
      return std::exchange(value_, nullptr);
    }

  private:
    Value value_ = nullptr;
  };

}
