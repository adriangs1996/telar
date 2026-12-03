#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

[[tbc::unchecked("context is a live CGContext")]] static inline void telarFontSmoothing(CGContextRef context, bool enabled, uint8_t strength) {
  const CGFloat maximum_channel = UINT8_MAX;

  [[tbc::unsafe("given the precondition, each setter writes one rendering setting of context, a live CGContext, and reads no other memory")]] {
    CGContextSetAllowsFontSmoothing(context, true);
    CGContextSetShouldSmoothFonts(context, enabled);
    CGContextSetAllowsFontSubpixelPositioning(context, true);
    CGContextSetShouldSubpixelPositionFonts(context, true);
    CGContextSetAllowsFontSubpixelQuantization(context, false);
    CGContextSetShouldSubpixelQuantizeFonts(context, false);
    CGContextSetAllowsAntialiasing(context, true);
    CGContextSetShouldAntialias(context, true);
    CGContextSetGrayFillColor(context, strength / maximum_channel, 1);
    CGContextSetGrayStrokeColor(context, strength / maximum_channel, 1);
  }
}
