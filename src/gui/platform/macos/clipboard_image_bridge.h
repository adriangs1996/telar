#pragma once

#include "platform/c_abi.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef __cplusplus
enum class TelarGuiClipboardStatus : uint8_t {
#else
enum TelarGuiClipboardStatus {
#endif
  telar_gui_clipboard_ok = 0,
  telar_gui_clipboard_no_image = 1,
  telar_gui_clipboard_changed = 2,
  telar_gui_clipboard_source_bytes = 3,
  telar_gui_clipboard_png_bytes = 4,
  telar_gui_clipboard_pixels = 5,
  telar_gui_clipboard_invalid_image = 6,
  telar_gui_clipboard_read_failed = 7,
  telar_gui_clipboard_bad_alloc = 8,
};

#ifdef __cplusplus
inline constexpr auto telar_gui_clipboard_ok = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_ok);
inline constexpr auto telar_gui_clipboard_no_image = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_no_image);
inline constexpr auto telar_gui_clipboard_changed = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_changed);
inline constexpr auto telar_gui_clipboard_source_bytes = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_source_bytes);
inline constexpr auto telar_gui_clipboard_png_bytes = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_png_bytes);
inline constexpr auto telar_gui_clipboard_pixels = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_pixels);
inline constexpr auto telar_gui_clipboard_invalid_image = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_invalid_image);
inline constexpr auto telar_gui_clipboard_read_failed = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_read_failed);
inline constexpr auto telar_gui_clipboard_bad_alloc = static_cast<uint8_t>(TelarGuiClipboardStatus::telar_gui_clipboard_bad_alloc);
#endif

// Appends size bytes to the context's buffer and returns size, or less when it cannot.
typedef size_t (*TelarGuiClipboardWriteCallback)(void* context, const void* bytes, size_t size);

typedef struct TelarGuiClipboardDimensions {
  uint32_t width;
  uint32_t height;
} TelarGuiClipboardDimensions;

// What a snapshot copies out of a pasteboard: the path of each file URL, up to 16, through
// path_callback, one call per path without its NUL; then the bytes of the first PNG, TIFF or JPEG
// representation that holds an image and fits in max_source_bytes, through data_callback, in one
// or more calls.
typedef struct TelarGuiClipboardSnapshotRequest {
  uint64_t max_source_bytes;
  TelarGuiClipboardWriteCallback path_callback;
  void* path_context;
  TelarGuiClipboardWriteCallback data_callback;
  void* data_context;
} TelarGuiClipboardSnapshotRequest;

// A path a snapshot copied: size bytes at data, followed by a NUL.
typedef struct TelarGuiClipboardPath {
  const char* data;
  size_t size;
} TelarGuiClipboardPath;

// What an encode reads: the files a snapshot named, else the image bytes it copied. data_failure
// is what the snapshot's representations that were left out report, or no_image when none was.
typedef struct TelarGuiClipboardEncodeRequest {
  const TelarGuiClipboardPath* paths;
  size_t path_count;
  const void* data;
  size_t data_size;
  uint8_t data_failure;
  uint64_t max_source_bytes;
  uint64_t max_pixels;
  TelarGuiClipboardWriteCallback write_callback;
  void* write_context;
} TelarGuiClipboardEncodeRequest;

// Copies the image candidates of `pasteboard`, an NSPasteboard, or of the general pasteboard when
// it is null, on the thread that owns the pasteboard. data_failure receives what the snapshot's
// left-out representations report. changed when the pasteboard changed while it was read.
#ifdef __cplusplus
[[tbc::raw]]
#endif
TELAR_GUI_UNCHECKED("pasteboard is null or a live NSPasteboard read on the thread that owns it; request's callbacks are noexcept and live, with their contexts, through the call") uint8_t telarGuiClipboardSnapshot(
    const void* pasteboard,
    const TelarGuiClipboardSnapshotRequest* request,
    uint8_t* data_failure
) TELAR_GUI_NOEXCEPT;

// Reads and validates the first image of a snapshot's candidates, files first, and writes it as
// PNG through write_callback. It touches no pasteboard, so any thread may run it.
#ifdef __cplusplus
[[tbc::raw]]
#endif
TELAR_GUI_UNCHECKED("request names path_count paths, each followed by a NUL, data_size bytes at data, and a noexcept write callback with its context, all live through the call") uint8_t telarGuiClipboardEncode(
    const TelarGuiClipboardEncodeRequest* request,
    TelarGuiClipboardDimensions* dimensions
) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
}
#endif
