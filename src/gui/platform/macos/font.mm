#include "platform/font.h"
#include "cf_reference.hpp"
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <iterator>
#include <span>
#include <string_view>
#include <sys/stat.h>
#include <utility>

using telar::gui::platform::NativeReference;

namespace {

  // The point size fonts are created at to read their names, tables and coverage, none of which
  // depends on it.
  constexpr CGFloat lookup_size = 15;
  constexpr std::size_t max_query_units = 32;
  constexpr CFIndex max_candidates = 512;

  [[tbc::unchecked("font is a live CTFont")]] CTFontRef defaultInstance(CTFontRef font) {
    [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it; null, for a font without axes, becomes nil")]] NSArray* const axes = CFBridgingRelease(CTFontCopyVariationAxes(font));
    NSMutableDictionary* const defaults = [NSMutableDictionary dictionaryWithCapacity:axes.count];

    for (NSDictionary* axis in axes) {
      const id tag = axis[(__bridge id)kCTFontVariationAxisIdentifierKey];
      const id value = axis[(__bridge id)kCTFontVariationAxisDefaultValueKey];
      if (tag != nil && value != nil) {
        defaults[tag] = value;
      }
    }

    [[tbc::unsafe("the attributes are a live NSDictionary, toll-free bridged, and CTFontDescriptorCreateWithAttributes follows the Create rule: reset owns the reference it returns, or null")]] const NativeReference<CTFontDescriptorRef> reset {
      CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef) @{(__bridge id)kCTFontVariationAttribute : defaults})
    };
    if (!reset) {
      return nullptr;
    }

    [[tbc::unsafe("the precondition makes font a live CTFont, reset is checked non-null, and CTFontCreateCopyWithAttributes follows the Create rule: the caller owns the font it returns, or null")]] CTFontRef const instance = CTFontCreateCopyWithAttributes(font, CTFontGetSize(font), nullptr, reset.get());

    return instance;
  }

  int fillVariation(NSDictionary* variation, telar_font_variation& out) {
    if (variation.count > telar_font_max_axes) {
      return -1;
    }

    uint32_t count = 0;

    for (NSNumber* tag in variation) {
      NSNumber* const value = variation[tag];
      if (![tag isKindOfClass:[NSNumber class]] || ![value isKindOfClass:[NSNumber class]] || !isfinite(value.doubleValue)) {
        return -1;
      }

      std::span{out.tags}[count] = tag.unsignedIntValue;
      std::span{out.values}[count] = value.floatValue;
      count++;
    }

    out.count = count;
    return 0;
  }

  [[tbc::unchecked("font is a live CTFont")]] int fill(CTFontRef font, telar_font_match& match) {
    [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it; null, for a font without variation, becomes nil")]] NSDictionary* const variation = CFBridgingRelease(CTFontCopyVariation(font));
    [[tbc::unsafe("font is a live CTFont, as the precondition says and defaultInstance's requires; defaultInstance returns a font the caller owns, or null, and CFRetain of font returns it with one more reference, so face owns what it is given; CFRetain returns its argument, a CTFont")]] const NativeReference<CTFontRef> face{variation.count > 0 ? defaultInstance(font) : static_cast<CTFontRef>(CFRetain(font))};
    if (!face) {
      return -1;
    }

    [[tbc::unsafe("face is checked non-null, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it")]] NSString* const postscript = CFBridgingRelease(CTFontCopyPostScriptName(face.get()));
    [[tbc::unsafe("the precondition makes font a live CTFont, kCTFontURLAttribute's value is a CFURL or null, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it")]] NSURL* const url = CFBridgingRelease(CTFontCopyAttribute(font, kCTFontURLAttribute));
    const char* path = url.fileSystemRepresentation;
    const char* name = postscript.UTF8String;
    if (path == nullptr || name == nullptr) {
      return -1;
    }

    const std::string_view path_text{path};
    const std::string_view name_text{name};
    if (path_text.size() >= sizeof match.path || name_text.size() >= sizeof match.postscript) {
      return -1;
    }

    match = telar_font_match{};
    if (fillVariation(variation, match.variation) != 0) {
      return -1;
    }

    // The zeroed match keeps each copy's terminator: both texts are shorter than their arrays.
    std::ranges::copy(path_text, std::begin(match.path));
    std::ranges::copy(name_text, std::begin(match.postscript));
    match.face_index = -1;
    return 0;
  }

  // A family and an optional style, as the configuration names them.
  struct FontQuery {
    NSString* family;
    NSString* style;
  };

  CTFontRef createFont(const FontQuery& query) {
    if (query.style.length == 0) {
      [[tbc::unsafe("the family is a live NSString, toll-free bridged, and CTFontCreateWithName follows the Create rule: the caller owns the font it returns, or null")]] CTFontRef const named = CTFontCreateWithName((__bridge CFStringRef)query.family, lookup_size, nullptr);

      return named;
    }

    [[tbc::unsafe("the attributes are a live NSDictionary, toll-free bridged, and CTFontDescriptorCreateWithAttributes follows the Create rule: descriptor owns the reference it returns, or null")]] const NativeReference<CTFontDescriptorRef> descriptor {
      CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef) @{
        (__bridge id)kCTFontFamilyNameAttribute : query.family,
        (__bridge id)kCTFontStyleNameAttribute : query.style,
      })
    };
    if (!descriptor) {
      return nullptr;
    }

    [[tbc::unsafe("descriptor is checked non-null, and CTFontCreateWithFontDescriptor follows the Create rule: the caller owns the font it returns, or null")]] CTFontRef const described = CTFontCreateWithFontDescriptor(descriptor.get(), lookup_size, nullptr);

    return described;
  }

  [[tbc::unchecked("font is a live CTFont")]] int verify(CTFontRef font, const FontQuery& query) {
    [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it")]] NSString* const resolved = CFBridgingRelease(CTFontCopyFamilyName(font));
    if ([query.family caseInsensitiveCompare:resolved] != NSOrderedSame) {
      if (query.style.length != 0) {
        return telar_font_family_not_found;
      }

      [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it")]] NSString* const full = CFBridgingRelease(CTFontCopyFullName(font));
      [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it")]] NSString* const postscript = CFBridgingRelease(CTFontCopyPostScriptName(font));
      if ([query.family caseInsensitiveCompare:full] != NSOrderedSame &&
          [query.family caseInsensitiveCompare:postscript] != NSOrderedSame) {
        return telar_font_family_not_found;
      }
    }

    if (query.style.length == 0) {
      return telar_font_found;
    }

    [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it; null, for a font without a style name, becomes nil")]] NSString* const face = CFBridgingRelease(CTFontCopyName(font, kCTFontStyleNameKey));
    if (face == nil) {
      return telar_font_style_not_found;
    }

    return [query.style caseInsensitiveCompare:face] == NSOrderedSame ? telar_font_found : telar_font_style_not_found;
  }

  [[tbc::unchecked("font is a live CTFont")]] bool covers(CTFontRef font, NSString* text) {
    if (text.length > max_query_units) {
      return false;
    }

    NSMutableData* const units_data = [NSMutableData dataWithLength:text.length * sizeof(unichar)];
    NSMutableData* const glyphs_data = [NSMutableData dataWithLength:text.length * sizeof(CGGlyph)];
    if (units_data == nil || glyphs_data == nil) {
      return false;
    }

    // Each buffer holds text.length elements, at most max_query_units: checked above.
    [[tbc::unsafe("units_data and glyphs_data are checked non-nil and hold text.length unichars and CGGlyphs, the most getCharacters and CTFontGetGlyphsForCharacters write, and the precondition makes font a live CTFont")]] {
      auto* const glyphs = static_cast<CGGlyph*>(glyphs_data.mutableBytes);

      [text getCharacters:static_cast<unichar*>(units_data.mutableBytes) range:NSMakeRange(0, text.length)];
      const auto* const units = static_cast<const unichar*>(units_data.bytes);

      return CTFontGetGlyphsForCharacters(font, units, glyphs, static_cast<CFIndex>(text.length));
    }
  }

  [[tbc::unchecked("font is a live CTFont")]] bool monochrome(CTFontRef font) {
    [[tbc::unsafe("CTFontGetSymbolicTraits reads font, a live CTFont by the precondition")]] const auto traits = CTFontGetSymbolicTraits(font);
    if ((traits & kCTFontTraitColorGlyphs) != 0U) {
      return false;
    }

    [[tbc::unsafe("the precondition makes font a live CTFont, and CTFontCopyAvailableTables follows the Copy rule: tables owns the reference it returns, or null")]] const NativeReference<CFArrayRef> tables{CTFontCopyAvailableTables(font, kCTFontTableOptionNoOptions)};
    [[tbc::unsafe("CFArrayGetCount reads tables only when it is non-null")]] const CFIndex count = tables ? CFArrayGetCount(tables.get()) : 0;

    for (CFIndex i = 0; i < count; i++) {
      // The array holds each tag in place of a pointer.
      [[tbc::unsafe("i is below count, the size of tables, which is non-null whenever count is positive")]] const auto tag = static_cast<CTFontTableTag>(std::bit_cast<std::uintptr_t>(CFArrayGetValueAtIndex(tables.get(), i)));
      if (tag == kCTFontTableSbix || tag == kCTFontTableCBDT || tag == kCTFontTableCOLR) {
        return false;
      }
    }

    [[tbc::unsafe("the precondition makes font a live CTFont, and CFBridgingRelease hands the reference it owns by the Copy rule to ARC, which releases it")]] NSString* const postscript = CFBridgingRelease(CTFontCopyPostScriptName(font));

    return ![postscript isEqualToString:@"LastResort"] && ![postscript hasPrefix:@"."];
  }

  // Where a fallback search writes the font it accepts, and the caller's own check of it.
  struct FallbackTarget {
    telar_font_match& match;
    telar_font_validator validator;
    void* context;
  };

  [[tbc::unchecked("font is a live CTFont")]] int accept(CTFontRef font, NSString* text, FallbackTarget target) {
    [[tbc::unsafe("accept's precondition: font is a live CTFont, as covers, monochrome and fill require")]] const bool rejected = !covers(font, text) || !monochrome(font) || fill(font, target.match) != 0;
    if (rejected) {
      return -1;
    }

    struct stat info{};
    // fill zeroed the match before it copied a path shorter than the array.
    [[tbc::unsafe("the match's path ends with a NUL within its array, and stat fills info, a struct stat of this frame")]] const bool described = stat(std::data(target.match.path), &info) == 0;
    if (!described || !S_ISREG(info.st_mode) || std::cmp_greater(info.st_size, telar_font_max_bytes)) {
      return -1;
    }

    return target.validator == nullptr ? 0 : target.validator(&target.match, target.context);
  }

  // The font Core Text's cascade from Menlo picks for the text.
  int acceptCascaded(NSString* text, FallbackTarget target) {
    [[tbc::unsafe("CFSTR makes a constant CFString of a literal that lives for the program, and CTFontCreateWithName follows the Create rule: base owns the reference it returns, or null")]] const NativeReference<CTFontRef> base{CTFontCreateWithName(CFSTR("Menlo"), lookup_size, nullptr)};
    if (!base) {
      return -1;
    }

    [[tbc::unsafe("base is checked non-null, text is a live NSString, toll-free bridged, the range is all of it, and CTFontCreateForString follows the Create rule: direct owns the reference it returns, or null")]] const NativeReference<CTFontRef> direct{CTFontCreateForString(base.get(), (__bridge CFStringRef)text, CFRangeMake(0, static_cast<CFIndex>(text.length)))};
    if (!direct) {
      return -1;
    }

    [[tbc::unsafe("direct, checked non-null, owns a live CTFont")]] {
      return accept(direct.get(), text, target);
    }
  }

  // The installed fonts whose character set covers the text, the monospaced ones first.
  int acceptCovering(NSString* text, FallbackTarget target) {
    NSCharacterSet* const set = [NSCharacterSet characterSetWithCharactersInString:text];
    [[tbc::unsafe("the attributes are a live NSDictionary, toll-free bridged, and CTFontDescriptorCreateWithAttributes follows the Create rule: query owns the reference it returns, or null")]] const NativeReference<CTFontDescriptorRef> query {
      CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef) @{(__bridge id)kCTFontCharacterSetAttribute : set})
    };
    if (!query) {
      return -1;
    }

    [[tbc::unsafe("query is checked non-null, and CTFontDescriptorCreateMatchingFontDescriptors follows the Create rule: candidates owns the reference it returns, or null")]] const NativeReference<CFArrayRef> candidates{CTFontDescriptorCreateMatchingFontDescriptors(query.get(), nullptr)};
    if (!candidates) {
      return -1;
    }

    int status = -1;
    [[tbc::unsafe("CFArrayGetCount reads candidates, checked non-null")]] const CFIndex count = std::min<CFIndex>(CFArrayGetCount(candidates.get()), max_candidates);

    for (int pass = 0; pass < 2 && status != 0; pass++) {
      for (CFIndex i = 0; i < count && status != 0; i++) {
        // The array holds CTFontDescriptors, which follow the Get rule: candidates keeps them.
        [[tbc::unsafe("i is below count, at most the size of candidates, which holds CTFontDescriptors, and CTFontCreateWithFontDescriptor follows the Create rule: font owns the reference it returns, or null")]] const NativeReference<CTFontRef> font{CTFontCreateWithFontDescriptor(static_cast<CTFontDescriptorRef>(CFArrayGetValueAtIndex(candidates.get(), i)), lookup_size, nullptr)};
        if (!font) {
          continue;
        }

        [[tbc::unsafe("CTFontGetSymbolicTraits reads font, checked non-null")]] const bool mono = (CTFontGetSymbolicTraits(font.get()) & kCTFontTraitMonoSpace) != 0;
        if (mono != (pass == 0)) {
          continue;
        }

        [[tbc::unsafe("font, checked non-null, owns a live CTFont")]] {
          status = accept(font.get(), text, target);
        }
      }
    }

    return status;
  }

}

int telarGuiFindFont(const char* family, const char* style, telar_font_match* match) noexcept { // NOLINT(bugprone-easily-swappable-parameters): font.h's C ABI, which the Linux backend implements too.
  if (match == nullptr) {
    return telar_font_family_not_found;
  }

  @autoreleasepool {
    [[tbc::unsafe("telarGuiFindFont's precondition: family is NUL-terminated")]] NSString* const requested = [NSString stringWithUTF8String:family];
    [[tbc::unsafe("telarGuiFindFont's precondition: style is NUL-terminated")]] NSString* const face = [NSString stringWithUTF8String:style];
    if (requested == nil || requested.length == 0 || face == nil) {
      return telar_font_family_not_found;
    }

    const FontQuery query{.family = requested, .style = face};
    [[tbc::unsafe("createFont returns a font the caller owns, or null, which font takes")]] const NativeReference<CTFontRef> font{createFont(query)};
    if (!font) {
      return telar_font_family_not_found;
    }

    [[tbc::unsafe("font, checked non-null, owns a live CTFont")]] {
      int status = verify(font.get(), query);
      if (status == telar_font_found && fill(font.get(), *match) != 0) {
        status = telar_font_family_not_found;
      }

      return status;
    }
  }
}

int telarGuiFindValidatedFallbackFont(const char* text, telar_font_match* match, telar_font_validator validator, void* context) noexcept {
  if (match == nullptr) {
    return -1;
  }

  @autoreleasepool {
    [[tbc::unsafe("telarGuiFindValidatedFallbackFont's precondition: text is NUL-terminated")]] NSString* const requested = [NSString stringWithUTF8String:text];
    if (requested == nil || requested.length == 0 || requested.length > max_query_units) {
      return -1;
    }

    const FallbackTarget target{.match = *match, .validator = validator, .context = context};
    if (acceptCascaded(requested, target) == 0) {
      return 0;
    }

    return acceptCovering(requested, target);
  }
}

int telarGuiFindFallbackFont(const char* text, telar_font_match* match) noexcept {
  [[tbc::unsafe("telarGuiFindFallbackFont's precondition: text is NUL-terminated, as telarGuiFindValidatedFallbackFont requires")]] {
    return telarGuiFindValidatedFallbackFont(text, match, nullptr, nullptr);
  }
}
