#pragma once
#include "platform/c_abi.h"
#include "platform/font.h"
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef __cplusplus
enum class TelarGlyphLimits {
#else
enum TelarGlyphLimits {
#endif
  telar_glyph_atlas_max_side = 2048,
};

#ifdef __cplusplus
inline constexpr auto telar_glyph_atlas_max_side = static_cast<uint32_t>(TelarGlyphLimits::telar_glyph_atlas_max_side);
#endif

typedef struct {
  const uint8_t* font;
  size_t font_len;
  const char* postscript;
  int32_t face_index;
  uint8_t* pixels;
  uint32_t side;
  uint32_t thicken, strength;
  const telar_font_variation* variation;
} telar_glyph_rasterizer_options;

typedef struct {
  uint32_t index, style;
  uint32_t x, y, width, height;
  int32_t left, top;
} telar_glyph_raster;

typedef struct telar_glyph_rasterizer telar_glyph_rasterizer; // NOLINT(readability-identifier-naming): a C type, named as the header's others.

// Borrowed font bytes and atlas storage outlive the single-owner rasterizer.
#ifdef __cplusplus
[[tbc::raw]]
#endif
TELAR_GUI_UNCHECKED("options->font holds font_len bytes, and the atlas storage its bytes, that outlive the rasterizer") telar_glyph_rasterizer* telarGlyphRasterizerCreate(const telar_glyph_rasterizer_options* options) TELAR_GUI_NOEXCEPT;

TELAR_GUI_UNCHECKED("self is null or a rasterizer telarGlyphRasterizerCreate made, destroyed once")
void telarGlyphRasterizerDestroy(const telar_glyph_rasterizer* self) TELAR_GUI_NOEXCEPT;
int telarGlyphRasterizerSelect(telar_glyph_rasterizer* self, uint32_t pixel_height) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
[[tbc::raw]]
#endif
int telarGlyphRasterizerMeasure(const telar_glyph_rasterizer* self, telar_glyph_raster* glyph) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
[[tbc::raw]]
#endif
void telarGlyphRasterizerDraw(const telar_glyph_rasterizer* self, const telar_glyph_raster* glyph) TELAR_GUI_NOEXCEPT;

#ifdef __cplusplus
}
#endif
