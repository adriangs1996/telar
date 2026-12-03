#pragma once

#include "platform/c_abi.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TelarGuiFileDrag TelarGuiFileDrag;

typedef struct TelarGuiDraggedOut {
  const char* text_data;
  size_t text_size;
  const char* path_data;
  size_t path_size;
  const char* promised_data;
  size_t promised_size;
  uint32_t row;
  bool directory;
} TelarGuiDraggedOut;

typedef struct TelarGuiPromiseRequest {
  uint32_t row;
  uint64_t ticket;
  const char* directory_data;
  size_t directory_size;
  const char* name_data;
  size_t name_size;
} TelarGuiPromiseRequest;

typedef void (*TelarGuiPromiseAskedCallback)(void* context, const TelarGuiPromiseRequest* request) TELAR_GUI_NOEXCEPT;

typedef struct TelarGuiFileDragRequest {
  const void* ns_view;
  const TelarGuiDraggedOut* rows;
  size_t row_count;
  TelarGuiPromiseAskedCallback callback;
  void* context;
} TelarGuiFileDragRequest;

#ifdef __cplusplus
[[tbc::raw]]
#endif
TelarGuiFileDrag* telarGuiFileDragCreate(void) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
[[tbc::raw]]
#endif
TELAR_GUI_UNCHECKED("self is null or a drag telarGuiFileDragCreate made, destroyed once") void telarGuiFileDragDestroy(TelarGuiFileDrag* self) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
[[tbc::raw]]
#endif
TELAR_GUI_UNCHECKED("self is a live drag, and request's rows hold row_count entries and its view is a live NSView, through the call") bool telarGuiFileDragGive(TelarGuiFileDrag* self, const TelarGuiFileDragRequest* request) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
[[tbc::raw]]
#endif
void telarGuiFileDragEnd(const TelarGuiFileDrag* self, uint64_t ticket, const char* failure_data, size_t failure_size) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
[[tbc::raw]]
#endif
const void* telarGuiFileDragWriters(const TelarGuiFileDrag* self) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
}
#endif
