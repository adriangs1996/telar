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

  // Creates a non-empty ImageIO source from a live CFDataRef, or returns null when it holds no image.
  [[tbc::unchecked("data is a live non-null CFDataRef")]] tbc::val_static<NativeSource> imageSourceFromCFData(CFDataRef data) {
    [[tbc::unsafe("precondition: data is a live non-null CFDataRef retained by the source; CGImageSourceCreateWithData follows the Create rule and GetCount reads the checked non-null source")]] {
      NativeSource source{CGImageSourceCreateWithData(data, nullptr)};
      if (source.get() != nullptr && CGImageSourceGetCount(source.get()) == 0) {
        source.reset();
      }

      return source;
    }
  }

  // Reads a 64-bit integer property from a live CFDictionaryRef, returning false if absent or non-numeric.
  [[tbc::unchecked("properties is a live non-null CFDictionaryRef")]] bool readCFNumberInt64(CFDictionaryRef properties, CFStringRef key, std::int64_t& out) noexcept {
    [[tbc::unsafe("precondition: properties is a live non-null CFDictionaryRef; value is checked non-null and CFNumberRef before CFNumberGetValue writes 8 bytes into out")]] {
      const void* const value = CFDictionaryGetValue(properties, key);
      if (value == nullptr || CFGetTypeID(value) != CFNumberGetTypeID()) {
        return false;
      }

      return CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberSInt64Type, &out) != 0;
    }
  }

  // Invokes a caller-provided clipboard write callback with a live byte slice, verifying all bytes were accepted.
  [[tbc::unchecked("context outlives the call when callback is non-null")]] bool writeAllBytes(TelarGuiClipboardWriteCallback callback, void* context, std::span<const std::byte> bytes) noexcept {
    if (callback == nullptr) {
      return false;
    }

    [[tbc::unsafe("precondition: context is live for the call, and bytes.data() holds bytes.size() readable bytes")]] {
      return callback(context, bytes.data(), bytes.size()) == bytes.size();
    }
  }

  // An image source over a copy of `bytes`, null when they hold no image. ImageIO borrows lazily,
  // so the source keeps an immutable copy the caller's bytes do not outlive.
  tbc::val_static<NativeSource> sourceFromBytes(std::span<const UInt8> bytes, std::uint8_t& failure) {
    [[tbc::unsafe("CFDataCreate copies bytes.size() bytes from bytes, which holds that many, and follows the Create rule: copy owns the reference it returns, or null")]] const NativeReference<CFDataRef> copy{CFDataCreate(nullptr, bytes.data(), static_cast<CFIndex>(bytes.size()))};
    if (copy.get() == nullptr) {
      failure = telar_gui_clipboard_bad_alloc;
      return NativeSource{};
    }

    [[tbc::unsafe("copy is checked non-null above")]] {
      return imageSourceFromCFData(copy.get());
    }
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
    [[tbc::unsafe("data is a live non-null NSData toll-free bridged to CFDataRef")]] const NativeSource source = imageSourceFromCFData((__bridge CFDataRef)data);

    return source.get() != nullptr;
  }

  std::uint8_t readDimensions(CGImageSourceRef source, std::uint64_t max_pixels, TelarGuiClipboardDimensions& out) {
    [[tbc::unsafe("source is a live image source with at least one image, as both of its makers check, and CGImageSourceCopyPropertiesAtIndex follows the Copy rule: properties owns the reference it returns, or null")]] const NativeReference<CFDictionaryRef> properties{CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr)};
    if (properties.get() == nullptr) {
      return telar_gui_clipboard_read_failed;
    }

    std::int64_t width = 0;
    std::int64_t height = 0;

    [[tbc::unsafe("properties is checked non-null above")]] const bool numbers = readCFNumberInt64(properties.get(), kCGImagePropertyPixelWidth, width) && readCFNumberInt64(properties.get(), kCGImagePropertyPixelHeight, height);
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
      [[tbc::unsafe("path_context outlives the call")]] const bool copied = writeAllBytes(request->path_callback, request->path_context, std::as_bytes(std::span{text}));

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

      [[tbc::unsafe("data is a live NSData of data.length bytes at data.bytes, and data_context outlives the call")]] const bool copied = writeAllBytes(request->data_callback, request->data_context, std::as_bytes(cBytes(static_cast<const std::byte*>(data.bytes), data.length)));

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
