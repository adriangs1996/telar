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
#include <string_view>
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

  // An image source over a copy of `bytes`, null when they hold no image. ImageIO borrows lazily,
  // so the source keeps an immutable copy the caller's bytes do not outlive.
  tbc::val_static<NativeSource> sourceFromBytes(std::span<const UInt8> bytes, std::uint8_t& failure) {
    [[tbc::unsafe("CFDataCreate copies bytes.size() bytes from bytes, which holds that many, and follows the Create rule: copy owns the reference it returns, or null")]] const NativeReference<CFDataRef> copy{CFDataCreate(nullptr, bytes.data(), static_cast<CFIndex>(bytes.size()))};
    if (copy.get() == nullptr) {
      failure = telar_gui_clipboard_bad_alloc;
      return NativeSource{};
    }

    [[tbc::unsafe("copy is a live CFData checked non-null, which the source retains, and CGImageSourceCreateWithData follows the Create rule: source owns the reference it returns, or null")]] NativeSource source{CGImageSourceCreateWithData(copy.get(), nullptr)};
    [[tbc::unsafe("CGImageSourceGetCount reads source, checked non-null first")]] const bool empty = source.get() != nullptr && CGImageSourceGetCount(source.get()) == 0;

    if (empty) {
      source.reset();
    }

    return source;
  }

  // The source is a Core Foundation object it retains, depending on no argument.
  [[tbc::unchecked("path is a NUL-terminated string")]] tbc::val_static<NativeSource> sourceFromFile(const char* path, std::uint64_t max_source_bytes, std::uint8_t& failure) {
    [[tbc::unsafe("by the precondition path ends in a NUL, and the descriptor open returns, or -1, is owned by descriptor alone")]] const OwnedDescriptor descriptor{telarGuiOpenClipboardImageFile(path)};
    if (!descriptor) {
      return NativeSource{};
    }

    struct stat status{};
    [[tbc::unsafe("fstat fills status, a struct stat of this frame, from the descriptor checked open above")]] const bool described = ::fstat(descriptor.get(), &status) == 0;
    if (!described || !S_ISREG(status.st_mode) || status.st_uid != ::geteuid() || status.st_size <= 0) {
      return NativeSource{};
    }

    if (std::cmp_greater(status.st_size, max_source_bytes)) {
      failure = telar_gui_clipboard_source_bytes;
      return NativeSource{};
    }

    // A capacity of st_size bytes, positive and at most max_source_bytes: checked above.
    [[tbc::unsafe("CFDataCreateMutable follows the Create rule: data owns the reference it returns, or null")]] const NativeReference<CFMutableDataRef> data{CFDataCreateMutable(nullptr, status.st_size)};
    if (data.get() == nullptr) {
      failure = telar_gui_clipboard_bad_alloc;
      return NativeSource{};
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
      [[tbc::unsafe("errno is the calling thread's own variable, whose address the C library's errno function returns, never null")]] const bool interrupted = count < 0 && errno == EINTR;
      if (interrupted) {
        continue;
      }

      if (count <= 0) {
        eraseBytes(std::as_writable_bytes(bytes));
        failure = telar_gui_clipboard_read_failed;
        return NativeSource{};
      }

      offset += static_cast<std::size_t>(count);
    }

    auto source = sourceFromBytes(bytes, failure);

    eraseBytes(std::as_writable_bytes(bytes));
    return source;
  }

  [[tbc::unchecked("each path's data is null or followed by a NUL")]] tbc::val_static<NativeSource> fileSource(std::span<const TelarGuiClipboardPath> paths, std::uint64_t max_source_bytes, std::uint8_t& failure) {
    for (const auto& path : paths) {
      if (path.data == nullptr) {
        continue;
      }

      [[tbc::unsafe("by the precondition path.data, checked non-null, is followed by a NUL")]] auto source = sourceFromFile(path.data, max_source_bytes, failure);
      if (source.get() != nullptr || failure == telar_gui_clipboard_bad_alloc) {
        return source;
      }
    }

    return NativeSource{};
  }

  // Whether `data` holds an image ImageIO reads, by its header alone.
  bool holdsImage(NSData* data) {
    [[tbc::unsafe("data is a live NSData, toll-free bridged to CFData, which the source retains, and CGImageSourceCreateWithData follows the Create rule: source owns the reference it returns, or null")]] const NativeSource source{CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr)};
    [[tbc::unsafe("CGImageSourceGetCount reads source, checked non-null first")]] const bool images = source.get() != nullptr && CGImageSourceGetCount(source.get()) != 0;

    return images;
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

uint8_t telarGuiClipboardSnapshot(
    const void* pasteboard,
    const TelarGuiClipboardSnapshotRequest* request,
    uint8_t* data_failure
) noexcept {
  if (request == nullptr || data_failure == nullptr) {
    return telar_gui_clipboard_read_failed;
  }

  @autoreleasepool {
    NSPasteboard* const board = pasteboard == nullptr ? NSPasteboard.generalPasteboard : (__bridge NSPasteboard*)pasteboard;
    if (board == nil) {
      return telar_gui_clipboard_no_image;
    }

    const NSInteger revision = board.changeCount;
    constexpr NSUInteger maximum_files = 16;
    const NSArray* const urls = [board readObjectsForClasses:@[ NSURL.class ] options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];

    for (NSUInteger index = 0; index < std::min(maximum_files, urls.count); ++index) {
      NSURL* const url = urls[index];
      const char* const path = url.fileSystemRepresentation;
      if (path == nullptr) {
        continue;
      }

      [[tbc::unsafe("fileSystemRepresentation returns a NUL-terminated string the URL keeps while this pool lives")]] const std::string_view text{path};
      [[tbc::unsafe("path_callback, the caller's, reads text.size() bytes at text.data(), which live through the call")]] const bool copied = request->path_callback != nullptr && request->path_callback(request->path_context, text.data(), text.size()) == text.size();

      if (!copied) {
        return telar_gui_clipboard_read_failed;
      }
    }

    *data_failure = telar_gui_clipboard_no_image;
    for (NSPasteboardType kind in @[ NSPasteboardTypePNG, NSPasteboardTypeTIFF, @"public.jpeg" ]) {
      NSData* const data = [board dataForType:kind];
      if (data == nil || data.length == 0) {
        continue;
      }

      if (data.length > request->max_source_bytes) {
        *data_failure = telar_gui_clipboard_source_bytes;
        continue;
      }

      *data_failure = telar_gui_clipboard_read_failed;
      if (!holdsImage(data)) {
        continue;
      }

      [[tbc::unsafe("data is a live NSData of data.length bytes at data.bytes, and data_callback, the caller's, reads that many")]] const bool copied = request->data_callback != nullptr && request->data_callback(request->data_context, data.bytes, data.length) == data.length;

      if (!copied) {
        return telar_gui_clipboard_read_failed;
      }

      break;
    }

    return board.changeCount == revision ? telar_gui_clipboard_ok : telar_gui_clipboard_changed;
  }
}

uint8_t telarGuiClipboardEncode(
    const TelarGuiClipboardEncodeRequest* request,
    TelarGuiClipboardDimensions* dimensions
) noexcept {
  if (request == nullptr) {
    return telar_gui_clipboard_read_failed;
  }

  @autoreleasepool {
    std::span<const TelarGuiClipboardPath> paths;
    std::span<const UInt8> data;

    [[tbc::unsafe("by the precondition request holds path_count paths at paths and data_size bytes at data, which live through the call")]] {
      paths = cBytes(request->paths, request->paths == nullptr ? 0 : request->path_count);
      data = cBytes(static_cast<const UInt8*>(request->data), request->data == nullptr ? 0 : request->data_size);
    }

    std::uint8_t failure = telar_gui_clipboard_no_image;
    [[tbc::unsafe("by the precondition each path is followed by a NUL")]] const auto file_source = fileSource(paths, request->max_source_bytes, failure);

    if (failure == telar_gui_clipboard_bad_alloc) {
      return failure;
    }

    // The order the snapshot's representations were read in: those left out first, then the one it kept.
    if (file_source.get() == nullptr && request->data_failure != telar_gui_clipboard_no_image) {
      failure = request->data_failure;
    }

    if (file_source.get() == nullptr && !data.empty()) {
      failure = telar_gui_clipboard_read_failed;
    }

    const auto data_source = file_source.get() == nullptr && !data.empty() ? sourceFromBytes(data, failure) : NativeSource{};
    auto* const active = file_source.get() != nullptr ? file_source.get() : data_source.get();
    if (active == nullptr) {
      return failure;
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
