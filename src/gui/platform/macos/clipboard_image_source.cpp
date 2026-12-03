module;
#include "platform/macos/clipboard_image_bridge.h"

module telar.gui.platform;

import std;
import telar.tbc;

namespace telar::gui::platform {

  namespace {

    // Bytes a C API hands over as a pointer and a length: the one place the two meet a span.
    template <typename Byte>
    std::span<Byte> cBytes(Byte* data, std::size_t size) noexcept {
#pragma clang unsafe_buffer_usage begin
      return {data, size};
#pragma clang unsafe_buffer_usage end
    }

    // A native callback's failure, kept to rethrow once the native call returned: no exception
    // unwinds through the C and Objective-C frames that called it.
    struct CallbackFailure {
      std::exception_ptr failure;

      template <typename Append>
      std::size_t run(std::size_t size, Append&& append) noexcept {
        if (failure != nullptr) {
          return 0;
        }

        try {
          std::forward<Append>(append)();
        } catch (...) {
          failure = std::current_exception();
          return 0;
        }

        return size;
      }

      // Rethrows the failure; a buffer past its limit as `too_large`.
      void rethrow(ClipboardImageError too_large) const {
        if (failure == nullptr) {
          return;
        }

        try {
          std::rethrow_exception(failure);
        } catch (const std::length_error&) {
          throw ClipboardImageFailure{too_large};
        }
      }
    };

    struct ByteWriter {
      SensitiveBytes<ApplicationAllocator>& bytes;
      std::size_t limit = 0;
      CallbackFailure failure{};

      [[tbc::unsafe("ImageIO's data consumer and the snapshot pass back the context, the ByteWriter their caller keeps live through the call, and size readable bytes at writer_bytes")]] static std::size_t write(void* writer_context, const void* writer_bytes, std::size_t size) noexcept { // NOLINT(bugprone-easily-swappable-parameters): the C callback type of clipboard_image_bridge.h
        auto& writer = *static_cast<ByteWriter*>(writer_context);
        const auto appended = cBytes(static_cast<const std::byte*>(writer_bytes), size);

        return writer.failure.run(size, [&] {
          writer.bytes.append(appended, writer.limit);
        });
      }
    };

    struct PathWriter {
      ApplicationAllocator& memory;
      ds::Vec<ds::String<ApplicationAllocator>, ApplicationAllocator>& paths;
      CallbackFailure failure{};

      [[tbc::unsafe("the snapshot passes back the context, the PathWriter copyPasteboard keeps live through the call, and size readable bytes at path")]] static std::size_t write(void* writer_context, const void* path, std::size_t size) noexcept { // NOLINT(bugprone-easily-swappable-parameters): the C callback type of clipboard_image_bridge.h
        auto& writer = *static_cast<PathWriter*>(writer_context);
        const std::string_view text{static_cast<const char*>(path), size};

        return writer.failure.run(size, [&] {
          writer.paths.push(ds::String<ApplicationAllocator>{writer.memory, text});
        });
      }
    };

    [[noreturn]] void throwClipboardStatus(std::uint8_t status) {
      switch (status) {
      case telar_gui_clipboard_no_image:
        throw ClipboardImageFailure{ClipboardImageError::no_image};
      case telar_gui_clipboard_changed:
        throw ClipboardImageFailure{ClipboardImageError::changed};
      case telar_gui_clipboard_source_bytes:
        throw ClipboardImageFailure{ClipboardImageError::source_bytes};
      case telar_gui_clipboard_png_bytes:
        throw ClipboardImageFailure{ClipboardImageError::png_bytes};
      case telar_gui_clipboard_pixels:
        throw ClipboardImageFailure{ClipboardImageError::pixels};
      case telar_gui_clipboard_invalid_image:
        throw ClipboardImageFailure{ClipboardImageError::invalid_image};
      case telar_gui_clipboard_bad_alloc:
        throw std::bad_alloc{};
      default:
        throw ClipboardImageFailure{ClipboardImageError::read_failed};
      }
    }

  }

  ClipboardImageSource::ClipboardImageSource(tbc::mut_a<ApplicationAllocator> memory) noexcept
      : paths_(memory),
        data_(memory) {}

  ClipboardImageSource ClipboardImageSource::copyPasteboard(tbc::mut_a<ApplicationAllocator> memory, void* pasteboard) {
    ClipboardImageSource source{memory};
    PathWriter paths{.memory = memory, .paths = source.paths_};
    ByteWriter data{.bytes = source.data_, .limit = AttachmentLimits::maximum_source_bytes};
    const TelarGuiClipboardSnapshotRequest request{
        .max_source_bytes = AttachmentLimits::maximum_source_bytes,
        .path_callback = &PathWriter::write,
        .path_context = tbc::raw(&paths),
        .data_callback = &ByteWriter::write,
        .data_context = tbc::raw(&data),
    };

    std::uint8_t data_failure = telar_gui_clipboard_no_image;
    [[tbc::unsafe("pasteboard is null or a live NSPasteboard read on the thread that owns it, the precondition; request and data_failure are locals, and the callbacks are noexcept writers whose contexts, paths and data, live through the call")]] const auto status = telarGuiClipboardSnapshot(pasteboard, &request, &data_failure);

    paths.failure.rethrow(ClipboardImageError::read_failed);
    data.failure.rethrow(ClipboardImageError::source_bytes);
    if (status != telar_gui_clipboard_ok) {
      throwClipboardStatus(status);
    }

    source.data_failure_ = data_failure;
    return source;
  }

  ClipboardImageSource ClipboardImageSource::snapshot(tbc::mut_a<ApplicationAllocator> memory) {
    [[tbc::unsafe("null names the general pasteboard, which the GUI thread owns, and snapshot runs on it, its own precondition")]] {
      return copyPasteboard(memory, nullptr);
    }
  }

  ClipboardImageSource::~ClipboardImageSource() = default;
  ClipboardImageSource::ClipboardImageSource(ClipboardImageSource&& other) noexcept = default;

  tbc::val_a<AttachmentCapture<ApplicationAllocator>> ClipboardImageSource::read(tbc::mut_a<ApplicationAllocator> memory, ClipboardCaptureRequest request) const {
    ds::Vec<TelarGuiClipboardPath, ApplicationAllocator> paths{memory};

    paths.reserve(paths_.size());
    for (const auto& path : paths_.view()) {
      paths.push({.data = path.data(), .size = path.size()});
    }

    SensitiveBytes<ApplicationAllocator> png{memory};
    ByteWriter writer{.bytes = png, .limit = AttachmentLimits::maximum_png_bytes};
    const auto data = data_.view();
    const TelarGuiClipboardEncodeRequest encode_request{
        .paths = paths.view().data(),
        .path_count = paths.size(),
        .data = data.data(),
        .data_size = data.size(),
        .data_failure = data_failure_,
        .max_source_bytes = AttachmentLimits::maximum_source_bytes,
        .max_pixels = AttachmentLimits::maximum_pixels,
        .write_callback = &ByteWriter::write,
        .write_context = tbc::raw(&writer),
    };

    TelarGuiClipboardDimensions dimensions{.width = 0, .height = 0};
    [[tbc::unsafe("encode_request names paths, a local whose entries view paths_, ds::Strings whose bytes are followed by a NUL, and data_, which this source keeps, all live through the call; dimensions is a local, and the callback is ByteWriter::write, noexcept, with writer, which lives through the call, as its context")]] const auto status = telarGuiClipboardEncode(&encode_request, &dimensions);

    writer.failure.rethrow(ClipboardImageError::png_bytes);
    if (status != telar_gui_clipboard_ok) {
      throwClipboardStatus(status);
    }

    if (png.size() == 0) {
      throw ClipboardImageFailure{ClipboardImageError::read_failed};
    }

    request.capture.target.validate();
    return {.request = request, .png = std::move(png), .width = dimensions.width, .height = dimensions.height};
  }

}
