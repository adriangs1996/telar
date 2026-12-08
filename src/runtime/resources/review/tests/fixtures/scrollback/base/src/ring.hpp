#pragma once

#include <cstddef>

namespace telar::ds {

  template <typename T>
  class Ring {
  public:
    explicit Ring(std::size_t capacity);

    std::size_t size() const noexcept { return size_; }

  private:
    T* data_ = nullptr;
    std::size_t head_ = 0;
    std::size_t size_ = 0;
    std::size_t capacity_ = 0;
  };

}
