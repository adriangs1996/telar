module telar.gui.platform;

import telar.tbc;
import std;
import telar.base.memory.allocators;
import telar.sys.posix;

namespace telar::gui::platform {

  void ClipboardImageTransfer::fail(ClipboardImageError error) noexcept {
    if (failed_.load(std::memory_order_relaxed)) {
      return;
    }

    error_ = error;
    failed_.store(true, std::memory_order_release);
  }

  ds::Option<ClipboardImageError> ClipboardImageTransfer::failure() const noexcept {
    if (failed_.load(std::memory_order_acquire)) {
      return error_;
    }

    return ds::none;
  }

  ClipboardImageFailure::ClipboardImageFailure(ClipboardImageError code) noexcept
      : code_(code) {}

  ClipboardImageError ClipboardImageFailure::code() const noexcept {
    return code_;
  }

  const char* ClipboardImageFailure::what() const noexcept {
    switch (code_) {
    case ClipboardImageError::no_image:
      return "NoImageOnClipboard";
    case ClipboardImageError::changed:
      return "ClipboardChanged";
    case ClipboardImageError::source_bytes:
      return "ClipboardSourceTooLarge";
    case ClipboardImageError::png_bytes:
      return "ClipboardPngTooLarge";
    case ClipboardImageError::pixels:
      return "ClipboardPixelsTooLarge";
    case ClipboardImageError::invalid_image:
      return "InvalidClipboardImage";
    case ClipboardImageError::read_failed:
      return "ClipboardReadFailed";
    }

    return "ClipboardReadFailed";
  }

  template <Allocator Memory>
  tbc::val_a<SensitiveBytes<Memory>> ClipboardImagePipe::read(tbc::mut_a<Memory> memory, int descriptor, ClipboardImagePipeLimits limits) {
    if (descriptor < 0) {
      throw ClipboardImageFailure{ClipboardImageError::read_failed};
    }

    SensitiveBytes<Memory> bytes{memory};
    Chunk chunk;
    const auto deadline = now() + timeout;

    while (true) {
      waitReadable(descriptor, deadline);
      [[tbc::unsafe("read writes at most chunk.bytes.size() bytes into chunk.bytes")]] const auto count = ::read(descriptor, chunk.bytes.dataMut(), chunk.bytes.size());
      if (count < 0 && (sys::lastError() == EINTR || sys::lastError() == EAGAIN)) {
        continue;
      }

      if (count < 0) {
        throw ClipboardImageFailure{ClipboardImageError::read_failed};
      }

      if (count == 0) {
        if (bytes.size() == 0) {
          throw ClipboardImageFailure{ClipboardImageError::no_image};
        }

        return bytes;
      }

      const auto size = static_cast<std::size_t>(count);
      if (size > limits.source_bytes - bytes.size()) {
        throw ClipboardImageFailure{ClipboardImageError::source_bytes};
      }

      if (size > limits.png_bytes - bytes.size()) {
        throw ClipboardImageFailure{ClipboardImageError::png_bytes};
      }

      bytes.append(std::span{chunk.bytes}.first(size), std::min(limits.source_bytes, limits.png_bytes));
    }
  }

  template SensitiveBytes<telar::Memory> ClipboardImagePipe::read<telar::Memory>(telar::Memory& memory, int descriptor, ClipboardImagePipeLimits limits);
  template SensitiveBytes<telar::ConcurrentMemory> ClipboardImagePipe::read<telar::ConcurrentMemory>(telar::ConcurrentMemory& memory, int descriptor, ClipboardImagePipeLimits limits);

  ClipboardImagePipe::Chunk::~Chunk() {
    eraseSensitiveBytes(bytes.viewMut());
  }

  std::chrono::milliseconds ClipboardImagePipe::now() {
    timespec time{};
    [[tbc::unsafe("clock_gettime fills time, a timespec of this frame")]] const bool read = ::clock_gettime(CLOCK_MONOTONIC, &time) == 0;
    if (!read) {
      throw std::runtime_error{"ClockFailed"};
    }

    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::seconds{time.tv_sec}) + std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::nanoseconds{time.tv_nsec});
  }

  void ClipboardImagePipe::waitReadable(int descriptor, std::chrono::milliseconds deadline) {
    while (true) {
      const auto remaining = deadline - now();
      if (remaining.count() <= 0) {
        throw ClipboardImageFailure{ClipboardImageError::read_failed};
      }

      pollfd waiting{.fd = descriptor, .events = POLLIN, .revents = 0};
      [[tbc::unsafe("poll reads and writes one pollfd, waiting, of this frame")]] const auto ready = ::poll(&waiting, 1, static_cast<int>(remaining.count()));
      if (ready < 0 && sys::lastError() == EINTR) {
        continue;
      }

      if (ready <= 0 || (static_cast<unsigned>(waiting.revents) & (static_cast<unsigned>(POLLERR) | static_cast<unsigned>(POLLNVAL))) != 0) {
        throw ClipboardImageFailure{ClipboardImageError::read_failed};
      }

      return;
    }
  }

}
