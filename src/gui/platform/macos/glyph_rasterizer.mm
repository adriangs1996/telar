#include "glyph_rasterizer.h"
#include "cf_reference.hpp"
#include "font_smoothing.h"
#include "tbc/view.hpp"
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#include <cmath>
#include <memory>
#include <new>
#include <span>
#include <utility>

#include <cstdlib>

using telar::gui::platform::NativeReference;

// Each owned reference is released with the rasterizer.
struct telar_glyph_rasterizer {
  NativeReference<CTFontRef> base, regular, italic;
  NativeReference<CGContextRef> context;
  uint32_t side = 0, pixel_height = 0;
  bool thicken = false;
};

namespace {

  constexpr CFIndex maximum_font_faces = 256;
  constexpr uint32_t synthetic_bold_style = 1;
  constexpr uint32_t synthetic_italic_style = 2;
  constexpr uint32_t maximum_glyph_style = synthetic_bold_style | synthetic_italic_style;
  constexpr CGFloat synthetic_bold_divisor = 24;
  constexpr CGFloat synthetic_italic_slant = 0.21256;

  [[tbc::unchecked("options->font holds font_len bytes that outlive the rasterizer the font is made for")]] CTFontRef createFontFromData(const telar_glyph_rasterizer_options* options) {
    // kCFAllocatorNull: the data borrows the caller's font bytes, which outlive the rasterizer.
    [[tbc::unsafe("options->font holds font_len bytes, at most telar_font_max_bytes, that the caller keeps for the rasterizer's life, and CFDataCreateWithBytesNoCopy follows the Create rule: data owns the reference it returns, or null")]] const NativeReference<CFDataRef> data{CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, options->font, static_cast<CFIndex>(options->font_len), kCFAllocatorNull)};
    if (!data) {
      return nullptr;
    }

    [[tbc::unsafe("data is checked non-null, and CTFontManagerCreateFontDescriptorsFromData follows the Create rule: descriptors owns the reference it returns, or null")]] const NativeReference<CFArrayRef> descriptors{CTFontManagerCreateFontDescriptorsFromData(data.get())};
    if (!descriptors) {
      return nullptr;
    }

    [[tbc::unsafe("postscript, when not null, is the caller's NUL-terminated name, and CFStringCreateWithCString follows the Create rule: name owns the reference it returns, or null")]] const NativeReference<CFStringRef> name{options->postscript != nullptr ? CFStringCreateWithCString(kCFAllocatorDefault, options->postscript, kCFStringEncodingUTF8) : nullptr};
    if (options->postscript != nullptr && !name) {
      return nullptr;
    }

    [[tbc::unsafe("CFArrayGetCount reads descriptors, checked non-null")]] const CFIndex count = CFArrayGetCount(descriptors.get());
    if (count <= maximum_font_faces) {
      for (CFIndex i = 0; i < count; i++) {
        // The array holds CTFontDescriptors, which follow the Get rule: descriptors keeps them.
        [[tbc::unsafe("i is below count, the array's size, and CTFontManagerCreateFontDescriptorsFromData fills it with CTFontDescriptors")]] const auto* descriptor = static_cast<CTFontDescriptorRef>(CFArrayGetValueAtIndex(descriptors.get(), i));
        [[tbc::unsafe("descriptor is live, kept by descriptors; kCTFontNameAttribute's value is a CFString or null, and CTFontDescriptorCopyAttribute follows the Copy rule: candidate owns it")]] const NativeReference<CFStringRef> candidate{static_cast<CFStringRef>(CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute))};
        [[tbc::unsafe("CFEqual compares name and candidate only when both are non-null")]] const bool matches = name ? candidate && (CFEqual(name.get(), candidate.get()) != 0U) : i == options->face_index;
        if (matches) {
          [[tbc::unsafe("descriptor is live, kept by descriptors, and CTFontCreateWithFontDescriptor follows the Create rule: the caller owns the font it returns, or null")]] CTFontRef const font = CTFontCreateWithFontDescriptor(descriptor, 1, nullptr);

          return font;
        }
      }
    }

    return nullptr;
  }

  // The font with the variation applied, or none; the font itself is consumed. The result is a new
  // reference the caller owns, borrowing none of the arguments.
  [[tbc::unchecked("consumed is null or a CTFont reference the caller owns and hands over")]] tbc::val_static<CTFontRef> vary(CF_CONSUMED CTFontRef consumed, const telar_font_variation* variation) {
    [[tbc::unsafe("vary's precondition: consumed is null or a reference the caller handed over, which font now owns")]] NativeReference<CTFontRef> font{consumed};
    if (!font || variation == nullptr || variation->count == 0) {
      return tbc::raw(font.release());
    }

    if (variation->count > telar_font_max_axes) {
      return nullptr;
    }

    // The CFType callbacks retain each key and value the dictionary is given, and release them with it.
    [[tbc::unsafe("CFDictionaryCreateMutable takes a capacity hint and the static CFType callbacks, and follows the Create rule: axes owns the reference it returns, or null")]] const NativeReference<CFMutableDictionaryRef> axes{CFDictionaryCreateMutable(kCFAllocatorDefault, variation->count, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};

    const auto tags = std::span{variation->tags};
    const auto values = std::span{variation->values};

    for (uint32_t i = 0; axes && i < variation->count; i++) {
      [[tbc::unsafe("kCFNumberSInt32Type reads the 4 bytes of a uint32_t tag, and CFNumberCreate follows the Create rule: tag owns the reference it returns, or null")]] const NativeReference<CFNumberRef> tag{CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &tags[i])};
      [[tbc::unsafe("kCFNumberFloat32Type reads the 4 bytes of a float value, and CFNumberCreate follows the Create rule: value owns the reference it returns, or null")]] const NativeReference<CFNumberRef> value{CFNumberCreate(kCFAllocatorDefault, kCFNumberFloat32Type, &values[i])};
      if (tag && value) {
        [[tbc::unsafe("axes, tag and value are checked non-null, and the dictionary retains the pair")]] {
          CFDictionarySetValue(axes.get(), tag.get(), value.get());
        }
      }
    }

    [[tbc::unsafe("CFDictionaryGetCount reads axes only when it is non-null")]] const bool complete = axes && std::cmp_equal(CFDictionaryGetCount(axes.get()), variation->count);
    if (!complete) {
      return nullptr;
    }

    const void* key = kCTFontVariationAttribute;
    const void* entry = axes.get();
    [[tbc::unsafe("CFDictionaryCreate reads one key and one value, key and entry, which the CFType callbacks retain, and follows the Create rule: attributes owns the reference it returns, or null")]] const NativeReference<CFDictionaryRef> attributes{CFDictionaryCreate(kCFAllocatorDefault, &key, &entry, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
    [[tbc::unsafe("attributes is read only when non-null, and CTFontDescriptorCreateWithAttributes follows the Create rule: descriptor owns the reference it returns, or null")]] const NativeReference<CTFontDescriptorRef> descriptor{attributes ? CTFontDescriptorCreateWithAttributes(attributes.get()) : nullptr};
    if (!descriptor) {
      return nullptr;
    }

    [[tbc::unsafe("font and descriptor are checked non-null, and CTFontCreateCopyWithAttributes follows the Create rule: the caller owns the font it returns, or null")]] CTFontRef const varied = CTFontCreateCopyWithAttributes(font.get(), CTFontGetSize(font.get()), nullptr, descriptor.get());

    return tbc::raw(varied);
  }

}

void telarGlyphRasterizerDestroy(const telar_glyph_rasterizer* self) noexcept {
  [[tbc::unsafe("self is null or the rasterizer telarGlyphRasterizerCreate released from a unique_ptr, and its owners, GlyphRasterizer::Deleter and the tests' unique_ptr, pass it here once")]] {
    std::default_delete<const telar_glyph_rasterizer>{}(self);
  }
}

telar_glyph_rasterizer* telarGlyphRasterizerCreate(const telar_glyph_rasterizer_options* options) noexcept {
  if (options->font_len == 0 || options->font_len > telar_font_max_bytes ||
      options->side < 2 || options->side > telar_glyph_atlas_max_side || options->strength > UINT8_MAX) {
    return nullptr;
  }

  [[tbc::unsafe("nothrow new makes one telar_glyph_rasterizer, or yields null, which is checked below, and self owns it at once")]] std::unique_ptr<telar_glyph_rasterizer> self{new (std::nothrow) telar_glyph_rasterizer{}};
  if (self == nullptr) {
    return nullptr;
  }

  self->side = options->side;
  self->thicken = options->thicken != 0;
  [[tbc::unsafe("telarGlyphRasterizerCreate's C contract is createFontFromData's, and GlyphRasterizer, its caller, labels the font bytes with the rasterizer's lifetime; createFontFromData follows the Create rule, so vary is handed a font this function owns, or null; vary returns a font the caller owns, or null, and base takes it")]] {
    self->base.reset(vary(createFontFromData(options), options->variation));
  }

  [[tbc::unsafe("CGColorSpaceCreateWithName takes a constant name and follows the Create rule: space owns the reference it returns, or null")]] const NativeReference<CGColorSpaceRef> space{CGColorSpaceCreateWithName(kCGColorSpaceLinearGray)};
  if (self->base && space) {
    // One byte of alpha per pixel.
    constexpr size_t bits_per_component = 8;

    // The caller's buffer, which the context draws into from now on: C's, by address.
    [[tbc::unsafe("pixels is the caller's side * side bytes, one row of side bytes per line, which outlive the rasterizer; space is checked non-null; CGBitmapContextCreate follows the Create rule, and context owns the reference it returns, or null")]] {
      self->context.reset(CGBitmapContextCreate(tbc::raw(options->pixels), options->side, options->side, bits_per_component, options->side, space.get(), static_cast<CGBitmapInfo>(kCGImageAlphaOnly)));
    }
  }

  if (!self->context) {
    return nullptr;
  }

  [[tbc::unsafe("context is checked non-null above, and self keeps it")]] {
    telarFontSmoothing(self->context.get(), self->thicken, static_cast<uint8_t>(options->strength));
  }

  return self.release();
}

int telarGlyphRasterizerSelect(telar_glyph_rasterizer* self, uint32_t pixel_height) noexcept {
  if (pixel_height == 0 || pixel_height > UINT16_MAX) {
    return -1;
  }

  if (self->pixel_height == pixel_height) {
    return 0;
  }

  const CGAffineTransform skew = CGAffineTransformMake(1, 0, synthetic_italic_slant, 1, 0, 0);
  [[tbc::unsafe("base is non-null in every rasterizer Create returns, and CTFontCreateCopyWithAttributes follows the Create rule: regular owns the reference it returns, or null")]] NativeReference<CTFontRef> regular{CTFontCreateCopyWithAttributes(self->base.get(), pixel_height, nullptr, nullptr)};
  [[tbc::unsafe("base is non-null in every rasterizer Create returns, skew is a local transform, and CTFontCreateCopyWithAttributes follows the Create rule: italic owns the reference it returns, or null")]] NativeReference<CTFontRef> italic{CTFontCreateCopyWithAttributes(self->base.get(), pixel_height, &skew, nullptr)};
  if (!regular || !italic) {
    return -1;
  }

  self->regular = std::move(regular);
  self->italic = std::move(italic);
  self->pixel_height = pixel_height;
  return 0;
}

int telarGlyphRasterizerMeasure(const telar_glyph_rasterizer* self, telar_glyph_raster* glyph) noexcept {
  if (!self->regular || glyph->index > UINT16_MAX || glyph->style > maximum_glyph_style) {
    return -1;
  }

  CTFontRef font = ((glyph->style & synthetic_italic_style) != 0U) ? self->italic.get() : self->regular.get();
  const auto index = static_cast<CGGlyph>(glyph->index);
  [[tbc::unsafe("font is a selected face, non-null once regular is, checked above; the call reads one glyph, index, and writes no per-glyph rectangles")]] const CGRect rect = CTFontGetBoundingRectsForGlyphs(font, kCTFontOrientationHorizontal, &index, nullptr, 1);
  [[tbc::unsafe("CGRectIsEmpty reads a rectangle passed by value")]] const bool empty = CGRectIsEmpty(rect);
  if (empty) {
    glyph->width = glyph->height = 0;
    return 0;
  }

  const CGFloat stroke = ((glyph->style & synthetic_bold_style) != 0U) ? static_cast<CGFloat>(self->pixel_height) / synthetic_bold_divisor : 0;
  const CGFloat extra = (stroke / 2) + (self->thicken ? 1 : 0);
  [[tbc::unsafe("CGRectGetMinX reads a rectangle passed by value")]] const CGFloat left = floor(CGRectGetMinX(rect) - extra);
  [[tbc::unsafe("CGRectGetMinY reads a rectangle passed by value")]] const CGFloat bottom = floor(CGRectGetMinY(rect) - extra);
  [[tbc::unsafe("CGRectGetMaxX reads a rectangle passed by value")]] const CGFloat right = ceil(CGRectGetMaxX(rect) + extra);
  [[tbc::unsafe("CGRectGetMaxY reads a rectangle passed by value")]] const CGFloat top = ceil(CGRectGetMaxY(rect) + extra);
  if (!isfinite(left) || !isfinite(bottom) || !isfinite(right) || !isfinite(top) ||
      left < INT32_MIN || right > INT32_MAX || bottom < INT32_MIN || top > INT32_MAX ||
      right - left > self->side || top - bottom > self->side) {
    return -1;
  }

  glyph->left = static_cast<int32_t>(left);
  glyph->top = static_cast<int32_t>(top);
  glyph->width = static_cast<uint32_t>(right - left);
  glyph->height = static_cast<uint32_t>(top - bottom);
  return 0;
}

void telarGlyphRasterizerDraw(const telar_glyph_rasterizer* self, const telar_glyph_raster* glyph) noexcept {
  if (!self->regular || glyph->x > self->side || glyph->y > self->side ||
      glyph->width > self->side - glyph->x || glyph->height > self->side - glyph->y ||
      glyph->width == 0 || glyph->height == 0) {
    return;
  }

  CGContextRef context = self->context.get();
  CTFontRef font = ((glyph->style & synthetic_italic_style) != 0U) ? self->italic.get() : self->regular.get();
  const CGRect region = CGRectMake(glyph->x, self->side - glyph->y - glyph->height, glyph->width, glyph->height);
  const auto index = static_cast<CGGlyph>(glyph->index);
  const CGPoint point = {.x = static_cast<CGFloat>(glyph->x) - glyph->left, .y = static_cast<CGFloat>(self->side) - glyph->y - glyph->top};

  // The region lies within the side * side bitmap: the bounds are checked above.
  [[tbc::unsafe("context is the rasterizer's live bitmap context, non-null in every rasterizer Create returns; font is a face Select made, as regular, checked above, and italic are set together; the draw reads one glyph and one position, index and point, and every write is clipped to region")]] {
    CGContextSaveGState(context);
    CGContextClipToRect(context, region);
    CGContextClearRect(context, region);
    CGContextSetTextDrawingMode(context, ((glyph->style & synthetic_bold_style) != 0U) ? kCGTextFillStroke : kCGTextFill);
    CGContextSetLineWidth(context, static_cast<CGFloat>(self->pixel_height) / synthetic_bold_divisor);
    CTFontDrawGlyphs(font, &index, &point, 1, context);
    CGContextRestoreGState(context);
    CGContextFlush(context);
  }
}
