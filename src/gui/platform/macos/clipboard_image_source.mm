#include "cf_reference.hpp"
#include "platform/clipboard_image_file.h"
#include "platform/macos/clipboard_image_bridge.h"
#include "tbc/view.hpp"
#include <AppKit/AppKit.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <span>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>

using telar::gui::platform::NativeReference;

namespace {

  using NativeSource = NativeReference<CGImageSourceRef>;

  // Bytes a C API hands over as a pointer and a length: the one place the two meet a span.
  template <typename Byte>
  std::span<Byte> cBytes(Byte* data, std::size_t size) noexcept {
#pragma clang unsafe_buffer_usage begin
    return {data, size};
#pragma clang unsafe_buffer_usage end
  }

  void eraseBytes(std::span<std::byte> bytes) noexcept {
    for (std::size_t index = 0; index < bytes.size(); ++index) { // NOLINT(modernize-loop-convert): volatile write must stay indexed
      static_cast<volatile std::byte&>(bytes[index]) = std::byte{};
    }
  }

  class OwnedDescriptor {
  public:
    explicit OwnedDescriptor(int value) noexcept
        : value_(value) {}

    ~OwnedDescriptor() {
      if (value_ >= 0) {
        [[tbc::unsafe("value_ is the descriptor telarGuiOpenClipboardImageFile opened for this object alone, closed once here")]] {
          ::close(value_);
        }
      }
    }

    OwnedDescriptor(const OwnedDescriptor&) = delete;
    OwnedDescriptor& operator=(const OwnedDescriptor&) = delete;
    OwnedDescriptor(OwnedDescriptor&&) = delete;
    OwnedDescriptor& operator=(OwnedDescriptor&&) = delete;

    [[nodiscard]] explicit operator bool() const noexcept {
      return value_ >= 0;
    }

    [[nodiscard]] int get() const noexcept {
      return value_;
    }

  private:
    int value_;
  };

  // The source is a Core Foundation object it retains, depending on no argument.
  tbc::val_static<NativeSource> sourceFromFile(const char* path, std::uint64_t max_source_bytes, std::uint8_t& failure) {
    [[tbc::unsafe("path is the NUL-terminated fileSystemRepresentation of a URL the caller holds, and the descriptor open returns, or -1, is owned by descriptor alone")]] const OwnedDescriptor descriptor{telarGuiOpenClipboardImageFile(path)};
    if (!descriptor) {
      return NativeSource{nullptr};
    }

    struct stat status{};
    [[tbc::unsafe("fstat fills status, a struct stat of this frame, from the descriptor checked open above")]] const bool described = ::fstat(descriptor.get(), &status) == 0;
    if (!described || !S_ISREG(status.st_mode) || status.st_uid != ::geteuid() || status.st_size <= 0) {
      return NativeSource{nullptr};
    }

    if (std::cmp_greater(status.st_size, max_source_bytes)) {
      failure = telar_gui_clipboard_source_bytes;
      return NativeSource{nullptr};
    }

    // A capacity of st_size bytes, positive and at most max_source_bytes: checked above.
    [[tbc::unsafe("CFDataCreateMutable follows the Create rule: data owns the reference it returns, or null")]] const NativeReference<CFMutableDataRef> data{CFDataCreateMutable(nullptr, status.st_size)};
    if (data.get() == nullptr) {
      failure = telar_gui_clipboard_bad_alloc;
      return NativeSource{nullptr};
    }

    const auto size = static_cast<std::size_t>(status.st_size);
    std::span<UInt8> bytes;

    [[tbc::unsafe("data, checked non-null, was made with a capacity of st_size bytes, so CFDataSetLength to st_size stays within it, and the byte pointer then covers size bytes, which data keeps until the end of this function")]] {
      CFDataSetLength(data.get(), status.st_size);
      bytes = cBytes(CFDataGetMutableBytePtr(data.get()), size);
    }

    std::size_t offset = 0;

    while (offset < size) {
      const auto unread = bytes.subspan(offset);
      [[tbc::unsafe("read writes at most unread.size() bytes into unread, a subspan of bytes, from the descriptor checked open above")]] const auto count = ::read(descriptor.get(), unread.data(), unread.size());
      if (count < 0 && errno == EINTR) {
        continue;
      }

      if (count <= 0) {
        eraseBytes(std::as_writable_bytes(bytes));
        failure = telar_gui_clipboard_read_failed;
        return NativeSource{nullptr};
      }

      offset += static_cast<std::size_t>(count);
    }

    // ImageIO borrows lazily. Keep an immutable copy before clearing the read.
    [[tbc::unsafe("CFDataCreate copies st_size bytes from bytes, which holds that many, and follows the Create rule: copy owns the reference it returns, or null")]] const NativeReference<CFDataRef> copy{CFDataCreate(nullptr, bytes.data(), status.st_size)};

    eraseBytes(std::as_writable_bytes(bytes));
    if (copy.get() == nullptr) {
      failure = telar_gui_clipboard_bad_alloc;
      return NativeSource{nullptr};
    }

    [[tbc::unsafe("copy is a live CFData checked non-null, which the source retains, and CGImageSourceCreateWithData follows the Create rule: source owns the reference it returns, or null")]] NativeSource source{CGImageSourceCreateWithData(copy.get(), nullptr)};
    [[tbc::unsafe("CGImageSourceGetCount reads source, checked non-null first")]] const bool empty = source.get() != nullptr && CGImageSourceGetCount(source.get()) == 0;

    if (empty) {
      source.reset();
    }

    return source;
  }

  tbc::val_static<NativeSource> fileSource(NSPasteboard* board, std::uint64_t max_source_bytes, std::uint8_t& failure) {
    constexpr NSUInteger maximum_files = 16;
    const NSArray* const urls = [board readObjectsForClasses:@[ NSURL.class ] options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];

    for (NSUInteger index = 0; index < std::min(maximum_files, urls.count); ++index) {
      NSURL* const url = urls[index];
      const char* const path = url.fileSystemRepresentation;
      if (path == nullptr) {
        continue;
      }

      auto source = sourceFromFile(path, max_source_bytes, failure);
      if (source.get() != nullptr || failure == telar_gui_clipboard_bad_alloc) {
        return source;
      }
    }

    return NativeSource{nullptr};
  }

  tbc::val_static<NativeSource> dataSource(NSPasteboard* board, std::uint64_t max_source_bytes, std::uint8_t& failure) {
    for (NSPasteboardType kind in @[ NSPasteboardTypePNG, NSPasteboardTypeTIFF, @"public.jpeg" ]) {
      NSData* const data = [board dataForType:kind];
      if (data == nil || data.length == 0) {
        continue;
      }

      if (data.length > max_source_bytes) {
        failure = telar_gui_clipboard_source_bytes;
        continue;
      }

      failure = telar_gui_clipboard_read_failed;
      [[tbc::unsafe("data is a live NSData, toll-free bridged to CFData, which the source retains, and CGImageSourceCreateWithData follows the Create rule: source owns the reference it returns, or null")]] NativeSource source{CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr)};
      [[tbc::unsafe("CGImageSourceGetCount reads source, checked non-null first")]] const bool images = source.get() != nullptr && CGImageSourceGetCount(source.get()) != 0;

      if (images) {
        return source;
      }
    }

    return NativeSource{nullptr};
  }

  std::uint8_t readDimensions(CGImageSourceRef source, std::uint64_t max_pixels, TelarGuiClipboardDimensions& out) {
    [[tbc::unsafe("source is a live image source with at least one image, as both of its makers check, and CGImageSourceCopyPropertiesAtIndex follows the Copy rule: properties owns the reference it returns, or null")]] const NativeReference<CFDictionaryRef> properties{CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr)};
    if (properties.get() == nullptr) {
      return telar_gui_clipboard_read_failed;
    }

    // ImageIO documents both values as CFNumbers, which follow the Get rule: properties keeps them.
    [[tbc::unsafe("CFDictionaryGetValue reads properties, checked non-null, and the pixel width's value is a CFNumber or null")]] const auto* const width_value = static_cast<CFNumberRef>(CFDictionaryGetValue(properties.get(), kCGImagePropertyPixelWidth));
    [[tbc::unsafe("CFDictionaryGetValue reads properties, checked non-null, and the pixel height's value is a CFNumber or null")]] const auto* const height_value = static_cast<CFNumberRef>(CFDictionaryGetValue(properties.get(), kCGImagePropertyPixelHeight));
    std::int64_t width = 0;
    std::int64_t height = 0;

    [[tbc::unsafe("each CFNumber is checked non-null before CFNumberGetValue reads it, and kCFNumberSInt64Type writes 8 bytes into an std::int64_t of this frame")]] const bool numbers = width_value != nullptr && height_value != nullptr && CFNumberGetValue(width_value, kCFNumberSInt64Type, &width) != 0 && CFNumberGetValue(height_value, kCFNumberSInt64Type, &height) != 0;
    if (!numbers || width <= 0 || height <= 0) {
      return telar_gui_clipboard_invalid_image;
    }

    if (std::cmp_greater(width, std::numeric_limits<std::uint32_t>::max()) || std::cmp_greater(height, std::numeric_limits<std::uint32_t>::max()) || static_cast<std::uint64_t>(width) > max_pixels / static_cast<std::uint64_t>(height)) {
      return telar_gui_clipboard_pixels;
    }

    out.width = static_cast<std::uint32_t>(width);
    out.height = static_cast<std::uint32_t>(height);
    return telar_gui_clipboard_ok;
  }

  std::uint8_t encodeSource(CGImageSourceRef source, TelarGuiClipboardWriteCallback write_callback, void* write_context) {
    const CGDataConsumerCallbacks callbacks{.putBytes = write_callback, .releaseConsumer = nullptr};
    [[tbc::unsafe("callbacks outlives consumer and destination, released before it at the end of this function; write_context is the caller's writer, live for the call; CGDataConsumerCreate follows the Create rule: consumer owns the reference it returns, or null")]] const NativeReference<CGDataConsumerRef> consumer{CGDataConsumerCreate(write_context, &callbacks)};
    if (consumer.get() == nullptr) {
      return telar_gui_clipboard_bad_alloc;
    }

    [[tbc::unsafe("consumer is checked non-null, CFSTR makes a constant CFString of a literal that lives for the program, and CGImageDestinationCreateWithDataConsumer follows the Create rule: destination owns the reference it returns, or null")]] const NativeReference<CGImageDestinationRef> destination{CGImageDestinationCreateWithDataConsumer(consumer.get(), CFSTR("public.png"), 1, nullptr)};
    if (destination.get() == nullptr) {
      return telar_gui_clipboard_read_failed;
    }

    // The destination was made for one image: image 0 of the source, which has at least one.
    [[tbc::unsafe("destination is checked non-null and source is the caller's live image source with at least one image")]] {
      CGImageDestinationAddImageFromSource(destination.get(), source, 0, nullptr);
    }

    [[tbc::unsafe("destination is checked non-null, and Finalize writes through consumer, whose callbacks and context outlive the call")]] const bool finalized = CGImageDestinationFinalize(destination.get());

    return finalized ? telar_gui_clipboard_ok : telar_gui_clipboard_read_failed;
  }

}

void* telarGuiClipboardGeneralPasteboard(int64_t* revision) noexcept {
  return telarGuiClipboardRetainPasteboard((__bridge const void*)NSPasteboard.generalPasteboard, revision);
}

void* telarGuiClipboardRetainPasteboard(const void* pasteboard, int64_t* revision) noexcept {
  auto* const board = (__bridge NSPasteboard*)pasteboard;
  if (board == nil) {
    return nullptr;
  }

  if (revision != nullptr) {
    *revision = board.changeCount;
  }

  return (__bridge_retained void*)board;
}

void telarGuiClipboardReleasePasteboard(const void* native) noexcept {
  if (native != nullptr) {
    [[tbc::unsafe("native is the reference telarGuiClipboardRetainPasteboard returned by __bridge_retained, and its owner releases it once")]] {
      CFRelease(native);
    }
  }
}

uint8_t telarGuiClipboardReadPng(
    const void* native,
    const TelarGuiClipboardReadRequest* request,
    TelarGuiClipboardDimensions* dimensions
) noexcept {
  if (request == nullptr) {
    return telar_gui_clipboard_read_failed;
  }

  @autoreleasepool {
    auto* const board = (__bridge NSPasteboard*)native;
    if (board == nil || board.changeCount != request->revision) {
      return telar_gui_clipboard_changed;
    }

    std::uint8_t failure = telar_gui_clipboard_no_image;
    const auto file_source = fileSource(board, request->max_source_bytes, failure);

    if (failure == telar_gui_clipboard_bad_alloc) {
      return failure;
    }

    const auto data_source = file_source.get() == nullptr ? dataSource(board, request->max_source_bytes, failure) : NativeSource{nullptr};
    auto* const active = file_source.get() != nullptr ? file_source.get() : data_source.get();
    if (active == nullptr) {
      return failure;
    }

    if (board.changeCount != request->revision) {
      return telar_gui_clipboard_changed;
    }

    TelarGuiClipboardDimensions measured{.width = 0, .height = 0};
    const auto dim_status = readDimensions(active, request->max_pixels, measured);
    if (dim_status != telar_gui_clipboard_ok) {
      return dim_status;
    }

    const auto encode_status = encodeSource(active, request->write_callback, request->write_context);
    if (encode_status != telar_gui_clipboard_ok) {
      return encode_status;
    }

    if (dimensions != nullptr) {
      *dimensions = measured;
    }

    return telar_gui_clipboard_ok;
  }
}
