export module telar.gui.foundation.core:attachments;

import std;
import :primitives;

export namespace telar::gui::inline foundation::inline core {

  void eraseSensitiveBytes(std::span<std::byte> bytes) noexcept;

  struct AttachmentLimits {
    static constexpr std::size_t maximum_items = 4;
    static constexpr std::size_t maximum_source_bytes = std::size_t{32} * 1024 * 1024;
    static constexpr std::size_t maximum_png_bytes = std::size_t{32} * 1024 * 1024;
    static constexpr std::uint64_t maximum_pixels = std::uint64_t{36} * 1024 * 1024;
    static constexpr std::size_t maximum_retained_bytes = std::size_t{32} * 1024 * 1024;
    static constexpr std::uint8_t maximum_marker_navigation_steps = 120;
    static constexpr std::uint8_t deletion_watch_frames = 3;
    static constexpr std::size_t maximum_input_bytes = std::size_t{8} * 1024;
    static constexpr std::size_t maximum_bytes_per_key = 32;
    static constexpr std::size_t maximum_removal_keys = maximum_input_bytes / maximum_bytes_per_key;
  };

  enum class AttachmentMarkerPolicy : std::uint8_t {
    ordered,
    stable_number,
    pasted_path,
  };

  struct AttachmentTarget {
    static constexpr std::uint64_t invalid_pane = 0;
    static constexpr std::uint64_t invalid_generation = 0;

    std::uint64_t pane_id = invalid_pane;
    std::uint64_t pane_generation = invalid_generation;

    void validate() const;

    bool operator==(const AttachmentTarget&) const = default;
  };

  struct ClipboardCapture {
    static constexpr std::uint64_t invalid_id = 0;
    static constexpr std::uint64_t first_id = 1;

    std::uint64_t id = invalid_id;
    AttachmentTarget target;

    bool operator==(const ClipboardCapture&) const = default;
  };

  struct ClipboardCaptureRequest {
    ClipboardCapture capture;
    AttachmentMarkerPolicy marker_policy = AttachmentMarkerPolicy::ordered;
  };

  // Owned bytes, erased before they are released, as a ds::Vec of bytes that erases.
  //
  // Send and Sync as its allocator is, as ds::Vec<u8, A> is. data_ is the one pointer to its
  // storage: copies are deleted and a move takes it, leaving the source empty, so the thread that
  // holds the object is the only one that writes or frees the bytes. A const member only reads
  // them, so shared objects are read, never written, from any thread. memory_ is only called to
  // allocate and release, from the thread that holds the object: an allocator other threads keep
  // using is safe to call there when it is Sync. The marker asks the argument for the trait it
  // declares, Send for Send, as ds::Vec's does; the allocators that declare Send, ConcurrentMemory,
  // declare Sync too.
  template <Allocator Memory>
  class [[tbc::generic]] [[tbc::send]] [[tbc::sync]] SensitiveBytes {
  public:
    explicit SensitiveBytes(Memory& memory) noexcept
        : memory_(&memory) {}

    ~SensitiveBytes() {
      clear();
    }

    SensitiveBytes(const SensitiveBytes&) = delete;
    SensitiveBytes& operator=(const SensitiveBytes&) = delete;

    SensitiveBytes(SensitiveBytes&& other) noexcept
        : memory_(other.memory_),
          data_(std::exchange(other.data_, nullptr)),
          size_(std::exchange(other.size_, 0)),
          capacity_(std::exchange(other.capacity_, 0)) {}

    SensitiveBytes& operator=(SensitiveBytes&& other) noexcept {
      if (this != &other) {
        clear();
        memory_ = other.memory_;
        data_ = std::exchange(other.data_, nullptr);
        size_ = std::exchange(other.size_, 0);
        capacity_ = std::exchange(other.capacity_, 0);
      }

      return *this;
    }

    [[nodiscard]] std::span<const std::byte> view() const noexcept {
      return std::as_bytes(bytesAt(static_cast<const std::uint8_t*>(data_), size_));
    }

    [[nodiscard]] std::size_t size() const noexcept {
      return size_;
    }

    [[nodiscard]] std::span<std::byte> writable() noexcept {
      return std::as_writable_bytes(bytesAt(data_, size_));
    }

    [[nodiscard]] std::span<std::uint8_t> unsignedBytesMut() noexcept {
      return bytesAt(data_, size_);
    }

    [[nodiscard]] std::span<const std::uint8_t> unsignedBytes() const noexcept {
      return bytesAt(static_cast<const std::uint8_t*>(data_), size_);
    }

    void resizeZeroed(std::size_t size, std::size_t limit) {
      if (size > limit) {
        throw std::length_error{"SensitiveBytesTooLarge"};
      }

      if (size > capacity_) {
        reserve(size);
      }

      if (size > size_) {
        std::ranges::fill(bytesAt(data_, size).subspan(size_), std::uint8_t{});
      } else if (size < size_) {
        eraseSensitiveBytes(std::as_writable_bytes(bytesAt(data_, size_).subspan(size)));
      }

      size_ = size;
    }

    void append(std::span<const std::byte> bytes, std::size_t limit) {
      if (size_ > limit || bytes.size() > limit - size_) {
        throw std::length_error{"ClipboardPngTooLarge"};
      }

      const auto required = size_ + bytes.size();
      if (required > capacity_) {
        constexpr std::size_t initial_capacity = 64;
        const auto growth = capacity_ <= limit / 2 ? capacity_ + (capacity_ / 2) : limit;

        reserve(std::min(limit, std::max({required, growth, initial_capacity})));
      }

      if (!bytes.empty()) {
        if (data_ == nullptr) {
          throw std::bad_alloc{};
        }

        std::ranges::copy(bytes, std::as_writable_bytes(bytesAt(data_, required)).subspan(size_).begin());
      }

      size_ = required;
    }

    void clear() noexcept {
      if (data_ != nullptr) {
        eraseSensitiveBytes(std::as_writable_bytes(bytesAt(data_, size_)));
        [[tbc::unsafe("memory_ is never null: the constructor takes it from a reference, and a move from another SensitiveBytes's")]] {
          memory_->deallocate(data_, capacity_, alignof(std::uint8_t));
        }
      }

      data_ = nullptr;
      size_ = 0;
      capacity_ = 0;
    }

  private:
    // The first `count` bytes at `data` as a span: the one place the allocation's pointer meets a
    // count, which every caller keeps within the capacity.
    template <typename Byte>
    [[nodiscard]] static std::span<Byte> bytesAt(Byte* data, std::size_t count) noexcept {
#pragma clang unsafe_buffer_usage begin
      return {data, count};
#pragma clang unsafe_buffer_usage end
    }

    void reserve(std::size_t capacity) {
      [[tbc::unsafe("the allocator returns capacity bytes aligned for a byte, or null, which the next line checks")]] auto* const replacement = static_cast<std::uint8_t*>(memory_->allocate(capacity, alignof(std::uint8_t)));
      if (replacement == nullptr) {
        throw std::bad_alloc{};
      }

      if (size_ != 0) {
        std::ranges::copy(bytesAt(static_cast<const std::uint8_t*>(data_), size_), replacement);
      }

      const auto retained = size_;

      clear();
      data_ = replacement;
      size_ = retained;
      capacity_ = capacity;
    }

    Memory* memory_;
    std::uint8_t* data_ = nullptr;
    std::size_t size_ = 0;
    std::size_t capacity_ = 0;
  };

  template <Allocator Memory>
  struct AttachmentCapture {
    ClipboardCaptureRequest request;
    SensitiveBytes<Memory> png;
    std::uint32_t width = 0;
    std::uint32_t height = 0;
  };

}
