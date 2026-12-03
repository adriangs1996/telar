module;
#include <freetype/freetype.h>
#include <freetype/ftadvanc.h>
#include <freetype/ftimage.h>
#include <freetype/ftmm.h>
#include <freetype/ftoutln.h>
#include <freetype/ftsizes.h>
#include <freetype/ftsynth.h>
#include <freetype/fttypes.h>
#include <hb-ft.h>
#include <hb.h>

module telar.gui.foundation.fonts;

import std;

import telar.tbc;
import telar.base.text.utf8;
import telar.gui.foundation.terminal;
import telar.base.ds;

namespace telar::gui::inline foundation::inline fonts {
  namespace {

    constexpr std::size_t maximum_collection_faces = 256;
    constexpr double variation_unit = 65536;

    // An array FreeType or HarfBuzz hands over as a pointer and its length: the one place the two
    // meet a span.
    template <typename Value, typename Count>
    std::span<Value> libraryArray(Value* values, Count count) noexcept {
#pragma clang unsafe_buffer_usage begin
      return {values, static_cast<std::size_t>(count)};
#pragma clang unsafe_buffer_usage end
    }

    // A NUL-padded name field's text: up to its first NUL, or all of it.
    std::string_view fieldText(std::span<const char> field) noexcept {
      const auto end = std::ranges::find(field, '\0');

      return {field.data(), static_cast<std::size_t>(end - field.begin())};
    }

    struct VariationDeleter {
      FT_Library library = nullptr;

      void operator()(FT_MM_Var* master) const noexcept {
        [[tbc::unsafe("master is the description FT_Get_MM_Var allocated through library, which the unique_ptr frees once")]] {
          FT_Done_MM_Var(library, master);
        }
      }
    };

    // FreeType frees the master through the library it came from, region `a`.
    tbc::val_a<std::unique_ptr<FT_MM_Var, VariationDeleter>> variationMaster(tbc::val_a<FT_Library> library, FT_Face face) {
      FT_MM_Var* master = nullptr;
      [[tbc::unsafe("face is a live face of library, and FT_Get_MM_Var writes only master, a description it allocates")]] const auto failed = FT_Get_MM_Var(face, &master) != 0;
      if (failed) {
        throw std::runtime_error{"FontVariationUnavailable"};
      }

      std::unique_ptr<FT_MM_Var, VariationDeleter> result{master, {.library = library}};

      if (master->num_axis > telar_font_max_axes) {
        throw std::runtime_error{"FontVariationTooLarge"};
      }

      return result;
    }

    // Terminal cells hold the text a grid shows, so they follow printable ASCII instead of
    // `hhea.advanceWidthMax`: a single wide glyph, such as U+0132 in Atkinson Hyperlegible Mono
    // or the icons of a Nerd Font, would otherwise widen every cell. Unscaled advances include
    // the active variation. Bitmap faces keep the size's own maximum.
    FT_Pos asciiAdvance(FT_Face face) {
      if (FT_IS_SCALABLE(face) == 0) {
        return 0;
      }

      constexpr FT_ULong first_printable = 0x21;
      constexpr FT_ULong last_printable = 0x7E;
      FT_Pos widest = 0;

      for (auto scalar = first_printable; scalar <= last_printable; ++scalar) {
        FT_Fixed advance = 0;

        [[tbc::unsafe("face is the caller's live face: FT_Get_Char_Index only reads it, and FT_Get_Advance writes only advance")]] {
          const auto index = FT_Get_Char_Index(face, scalar);
          if (index != 0 && FT_Get_Advance(face, index, FT_LOAD_NO_SCALE, &advance) == 0) {
            widest = std::max(widest, advance);
          }
        }
      }

      return widest;
    }

  }

  Face::Face(std::span<const std::uint8_t> bytes, const FontMatch& match) {
    if (bytes.empty() || bytes.size() > telar_font_max_bytes || bytes.size() > static_cast<std::size_t>(std::numeric_limits<FT_Long>::max())) {
      throw std::invalid_argument{"InvalidFontData"};
    }

    FT_Library library = nullptr;
    [[tbc::unsafe("FT_Init_FreeType writes only library, a new library it allocates")]] const auto failed = FT_Init_FreeType(&library) != 0;
    if (failed) {
      throw std::runtime_error{"FreeTypeInitFailed"};
    }

    library_.reset(library);
    selectFace(bytes, match);
    [[tbc::unsafe("face_ is the live face selectFace opened, whose charmaps FreeType owns")]] const auto unmapped = FT_Select_Charmap(face_.get(), FT_ENCODING_UNICODE) != 0;
    if (unmapped) {
      throw std::runtime_error{"UnicodeCharmapUnavailable"};
    }

    applyVariation(match.variation);
    ascii_advance_ = asciiAdvance(face_.get());
  }

  void Face::initializeShaping() {
    if (shaping_buffer_) {
      return;
    }

    // The font takes its own reference to face_, which it drops when destroyed, before face_ is.
    [[tbc::unsafe("face_ is a live face, which hb_ft_font_create_referenced references; hb_font_get_empty returns HarfBuzz's static empty font; hb_buffer_allocation_successful reads the buffer only once it is checked not null")]] {
      decltype(shaping_font_) font{hb_ft_font_create_referenced(face_.get())};
      if (!font || font.get() == hb_font_get_empty()) {
        throw std::runtime_error{"ShapingFontInitFailed"};
      }

      decltype(shaping_buffer_) buffer{hb_buffer_create()};
      if (!buffer || hb_buffer_allocation_successful(buffer.get()) == 0) {
        throw std::runtime_error{"ShapingBufferInitFailed"};
      }

      shaping_font_ = std::move(font);
      shaping_buffer_ = std::move(buffer);
    }
  }

  Face::~Face() = default;

  bool Face::monochrome() const noexcept {
    return FT_IS_SCALABLE(face_.get()) != 0 && FT_HAS_COLOR(face_.get()) == 0;
  }

  [[tbc::unsafe("unique_ptr passes the library FT_Init_FreeType made, once; its faces and sizes, declared after it, are gone by then")]] void Face::LibraryDeleter::operator()(FT_Library library) const noexcept {
    FT_Done_FreeType(library);
  }

  [[tbc::unsafe("unique_ptr passes the face FT_New_Memory_Face opened, once, while library_, declared before it, still lives")]] void Face::FaceDeleter::operator()(FT_Face face) const noexcept {
    FT_Done_Face(face);
  }

  [[tbc::unsafe("unique_ptr passes the font hb_ft_font_create_referenced made, once, and it drops its own reference to the face")]] void Face::ShapingFontDeleter::operator()(hb_font_t* font) const noexcept {
    hb_font_destroy(font);
  }

  [[tbc::unsafe("unique_ptr passes the buffer hb_buffer_create made, once")]] void Face::ShapingBufferDeleter::operator()(hb_buffer_t* buffer) const noexcept {
    hb_buffer_destroy(buffer);
  }

  [[tbc::unsafe("unique_ptr passes the size FT_New_Size made, once, while face_, declared before sizes_, still lives")]] void Face::SizeDeleter::operator()(FT_Size size) const noexcept {
    FT_Done_Size(size);
  }

  void Face::selectFace(std::span<const std::uint8_t> bytes, const FontMatch& match) {
    FT_Face initial = nullptr;
    const auto length = static_cast<FT_Long>(bytes.size());
    [[tbc::unsafe("FreeType reads length bytes at bytes, which live in region a as face_ does, and writes only initial")]] const auto failed = FT_New_Memory_Face(library_.get(), bytes.data(), length, std::max(0, match.face_index), &initial) != 0;
    if (failed) {
      throw std::runtime_error{"FontInitFailed"};
    }

    face_.reset(initial);
    const auto postscript = std::span{match.postscript};
    const auto name_length = static_cast<std::size_t>(std::ranges::find(postscript, '\0') - postscript.begin());
    if (name_length == postscript.size()) {
      throw std::invalid_argument{"InvalidFontPostscriptName"};
    }

    const std::string_view requested{postscript.data(), name_length};
    if (match.face_index >= 0 || requested.empty()) {
      return;
    }

    const auto count = face_->num_faces;
    if (count < 1 || std::cmp_greater(count, maximum_collection_faces)) {
      throw std::runtime_error{"FontCollectionTooLarge"};
    }

    for (FT_Long index = 0; index < count; ++index) {
      if (index != 0) {
        FT_Face candidate = nullptr;
        [[tbc::unsafe("FreeType reads length bytes at bytes, which live in region a as face_ does, and writes only candidate")]] const auto candidate_failed = FT_New_Memory_Face(library_.get(), bytes.data(), length, index, &candidate) != 0;
        if (candidate_failed) {
          throw std::runtime_error{"FontInitFailed"};
        }

        face_.reset(candidate);
      }

      [[tbc::unsafe("face_ is a live face; the name FreeType returns lives with it and is compared before face_ changes")]] const auto* name = FT_Get_Postscript_Name(face_.get());
      if (name != nullptr && requested == name) {
        return;
      }
    }

    throw std::runtime_error{"FontFaceNotFound"};
  }

  void Face::applyVariation(const FontVariation& variation) {
    if (variation.count == 0) {
      return;
    }

    if (variation.count > telar_font_max_axes) {
      throw std::invalid_argument{"FontVariationTooLarge"};
    }

    const auto master = variationMaster(library_.get(), face_.get());
    const auto axes = libraryArray(master->axis, master->num_axis);
    const auto tags = std::span{variation.tags};
    const auto values = std::span{variation.values};
    ds::Array<FT_Fixed, telar_font_max_axes> coordinates{};

    for (std::size_t index = 0; index < axes.size(); ++index) {
      coordinates.atMut(index) = axes[index].def;
    }

    for (std::size_t index = 0; index < variation.count; ++index) {
      const auto found = std::ranges::find_if(axes, [&](const FT_Var_Axis& axis) {
        return axis.tag == tags[index];
      });
      if (found == axes.end()) {
        throw std::invalid_argument{"FontVariationAxisMissing"};
      }

      const auto fixed = static_cast<double>(values[index]) * variation_unit;
      if (!std::isfinite(fixed) || fixed < static_cast<double>(found->minimum) || fixed > static_cast<double>(found->maximum)) {
        throw std::invalid_argument{"FontVariationOutOfRange"};
      }

      coordinates.atMut(static_cast<std::size_t>(found - axes.begin())) = static_cast<FT_Fixed>(std::round(fixed));
    }

    [[tbc::unsafe("FreeType reads num_axis coordinates, which variationMaster bounds by telar_font_max_axes, the array's size")]] const auto failed = FT_Set_Var_Design_Coordinates(face_.get(), master->num_axis, coordinates.dataMut()) != 0;
    if (failed) {
      throw std::runtime_error{"FontVariationFailed"};
    }
  }

  FontVariation Face::variation() const {
    if (FT_HAS_MULTIPLE_MASTERS(face_.get()) == 0) {
      return {};
    }

    const auto master = variationMaster(library_.get(), face_.get());
    ds::Array<FT_Fixed, telar_font_max_axes> coordinates{};
    [[tbc::unsafe("FreeType writes num_axis coordinates, which variationMaster bounds by telar_font_max_axes, the array's size")]] const auto failed = FT_Get_Var_Design_Coordinates(face_.get(), master->num_axis, coordinates.dataMut()) != 0;
    if (failed) {
      throw std::runtime_error{"FontVariationFailed"};
    }

    FontVariation result{};
    const auto axes = libraryArray(master->axis, master->num_axis);

    result.count = master->num_axis;
    for (std::size_t index = 0; index < master->num_axis; ++index) {
      std::span{result.tags}[index] = static_cast<std::uint32_t>(axes[index].tag);
      std::span{result.values}[index] = static_cast<float>(static_cast<double>(coordinates[index]) / variation_unit);
    }

    return result;
  }

  Face::OwnedSize Face::createSize(std::uint16_t pixel_height) {
    FT_Size handle = nullptr;
    [[tbc::unsafe("face_ is a live face, and FT_New_Size writes only handle, a size it allocates as the face's child")]] const auto failed = FT_New_Size(face_.get(), &handle) != 0;
    if (failed) {
      throw std::runtime_error{"FontSizeFailed"};
    }

    OwnedSize candidate{handle};
    auto* previous = face_->size;

    [[tbc::unsafe("handle, which candidate owns, and previous, the size face_ had active, are live sizes of face_")]] {
      if (FT_Activate_Size(handle) != 0 || FT_Set_Pixel_Sizes(face_.get(), 0, pixel_height) != 0) {
        if (FT_Activate_Size(previous) != 0) {
          active_height_ = 0;
        }

        throw std::runtime_error{"FontSizeFailed"};
      }
    }

    return candidate;
  }

  void Face::selectSize(std::uint16_t pixel_height) {
    if (pixel_height == 0) {
      throw std::invalid_argument{"InvalidPixelHeight"};
    }

    if (pixel_height == active_height_) {
      return;
    }

    const auto sizes = sizes_.view();
    auto slot = static_cast<std::size_t>(std::ranges::find(sizes, pixel_height, &SizeEntry::height) - sizes.begin());
    if (slot == sizes_.size()) {
      auto candidate = createSize(pixel_height);

      slot = next_size_slot_;
      sizes_.atMut(slot) = {.height = pixel_height, .handle = std::move(candidate)};
      next_size_slot_ = (next_size_slot_ + 1) % sizes_.size();
    }

    [[tbc::unsafe("the slot's handle is a live size of face_ that sizes_ owns")]] const auto failed = FT_Activate_Size(sizes_[slot].handle.get()) != 0;
    if (failed) {
      throw std::runtime_error{"FontSizeFailed"};
    }

    active_height_ = pixel_height;
    if (shaping_font_) {
      [[tbc::unsafe("shaping_font_ is a live font over face_, which rereads the size just activated")]] {
        hb_ft_font_changed(shaping_font_.get());
      }
    }
  }

  FontMetrics Face::metrics(std::uint16_t pixel_height) {
    selectSize(pixel_height);
    const auto& metrics = face_->size->metrics;
    // Scaled like FreeType scales `max_advance`, so a face whose widest glyph is ASCII keeps its width.
    [[tbc::unsafe("FT_MulFix multiplies two integers and touches no memory")]] const auto cell = ascii_advance_ != 0 ? FT_MulFix(ascii_advance_, metrics.x_scale) : metrics.max_advance;
    const auto advance = std::max(1, FontMetrics::roundFixed(cell));
    if (std::cmp_greater(advance, std::numeric_limits<std::uint16_t>::max())) {
      throw std::out_of_range{"FontMetricOutOfRange"};
    }

    const glyphs::BoxStroke stroke{.units_per_em = face_->units_per_EM, .underline_thickness = face_->underline_thickness};

    return {.ascender = FontMetrics::roundFixed(metrics.ascender), .line_height = static_cast<std::uint32_t>(std::max(1, FontMetrics::roundFixed(metrics.height))), .maximum_advance = static_cast<std::uint16_t>(advance), .box_stroke = stroke.pixels(pixel_height)};
  }

  const LigatureCoverage& Face::ligatures() {
    if (!ligatures_) {
      initializeShaping();
      ligatures_.emplace(face_.get(), shaping_font_.get());
    }

    return *ligatures_;
  }

  ShapedRunView Face::shape(std::string_view text, std::uint16_t pixel_height) {
    if (text.size() > static_cast<std::size_t>(std::numeric_limits<int>::max())) {
      throw std::length_error{"ShapingTextTooLarge"};
    }

    validateUtf8(text);
    selectSize(pixel_height);
    initializeShaping();
    auto* buffer = shaping_buffer_.get();

    [[tbc::unsafe("buffer is the live buffer initializeShaping made, and HarfBuzz copies text.size() bytes of text, a size checked to fit an int")]] {
      hb_buffer_reset(buffer);
      hb_buffer_add_utf8(buffer, text.data(), static_cast<int>(text.size()), 0, static_cast<int>(text.size()));
      if (hb_buffer_allocation_successful(buffer) == 0) {
        throw std::runtime_error{"ShapingFailed"};
      }
    }

    [[tbc::unsafe("shaping_font_ and buffer are live; the glyph arrays HarfBuzz returns hold the counts it writes and live in buffer until its next reset, and the view returned borrows this Face, so no reset comes while it lives")]] {
      hb_buffer_guess_segment_properties(buffer);
      hb_shape(shaping_font_.get(), buffer, nullptr, 0);
      unsigned int glyph_count = 0;
      unsigned int position_count = 0;
      const auto* glyphs = hb_buffer_get_glyph_infos(buffer, &glyph_count);
      const auto* positions = hb_buffer_get_glyph_positions(buffer, &position_count);
      if (hb_buffer_allocation_successful(buffer) == 0 || glyph_count != position_count || (glyph_count != 0 && (glyphs == nullptr || positions == nullptr))) {
        throw std::runtime_error{"ShapingFailed"};
      }

      return {libraryArray(glyphs, glyph_count), libraryArray(positions, position_count), hb_buffer_get_direction(buffer) == HB_DIRECTION_RTL};
    }
  }

  GlyphBitmapView Face::rasterize(GlyphRasterRequest request) {
    selectSize(request.pixel_height);
    constexpr ds::Array<FT_Int32, 3> load_flags{FT_LOAD_DEFAULT, FT_LOAD_TARGET_LIGHT, FT_LOAD_FORCE_AUTOHINT};
    [[tbc::unsafe("face_ is a live face, and FT_Load_Glyph fills its own glyph slot")]] const auto failed = FT_Load_Glyph(face_.get(), request.index, load_flags.at(static_cast<std::size_t>(request.hinting))) != 0;
    if (failed) {
      throw std::runtime_error{"GlyphLoadFailed"};
    }

    auto* slot = face_->glyph;
    if (slot == nullptr) {
      throw std::runtime_error{"GlyphSlotMissing"};
    }

    // slot is face_'s glyph slot, holding the glyph just loaded; FreeType edits it in place.
    [[tbc::unsafe("slot is the live glyph slot of face_ that FT_Load_Glyph filled, and each call edits only its glyph")]] {
      if (request.style.bold) {
        FT_GlyphSlot_Embolden(slot);
      }

      if (request.style.italic) {
        FT_GlyphSlot_Oblique(slot);
      }
    }

    if (request.thicken_strength != 0 && slot->format == FT_GLYPH_FORMAT_OUTLINE) {
      // A bounded half-pixel dilation changes ink, not advances or the terminal grid.
      constexpr FT_Pos maximum_thickening = 32;
      constexpr unsigned maximum_strength = std::numeric_limits<std::uint8_t>::max();
      const auto strength = (((request.thicken_strength * maximum_thickening) + (maximum_strength / 2)) / maximum_strength);

      [[tbc::unsafe("the slot holds an outline, as its format says, which FreeType edits in place")]] {
        if (FT_Outline_EmboldenXY(&slot->outline, strength, strength) != 0) {
          throw std::runtime_error{"GlyphThickeningFailed"};
        }

        FT_Outline_Translate(&slot->outline, -strength / 2, -strength / 2);
      }
    }

    [[tbc::unsafe("slot is the live glyph slot of face_, and FT_Render_Glyph replaces its bitmap with one the slot owns")]] const auto unrendered = FT_Render_Glyph(slot, FT_RENDER_MODE_NORMAL) != 0;
    if (unrendered) {
      throw std::runtime_error{"GlyphRenderFailed"};
    }

    const auto& bitmap = slot->bitmap;
    if (bitmap.width == 0 || bitmap.rows == 0) {
      return {.coverage = {}, .stride = 0, .width = bitmap.width, .height = bitmap.rows, .left = slot->bitmap_left, .top = slot->bitmap_top};
    }

    if (bitmap.pixel_mode != FT_PIXEL_MODE_GRAY || bitmap.buffer == nullptr) {
      throw std::runtime_error{"UnsupportedGlyphBitmap"};
    }

    const auto stride = static_cast<std::size_t>(std::abs(static_cast<std::int64_t>(bitmap.pitch)));
    if (bitmap.width > stride || (bitmap.rows != 0 && stride > std::numeric_limits<std::size_t>::max() / bitmap.rows)) {
      throw std::runtime_error{"InvalidGlyphBitmap"};
    }

    return {.coverage = {bitmap.buffer, stride * bitmap.rows}, .stride = stride, .width = bitmap.width, .height = bitmap.rows, .left = slot->bitmap_left, .top = slot->bitmap_top};
  }

  bool Face::covers(char32_t scalar) const noexcept {
    [[tbc::unsafe("face_ is a live face, which FT_Get_Char_Index only reads")]] {
      return FT_Get_Char_Index(face_.get(), static_cast<FT_ULong>(scalar)) != 0;
    }
  }

  std::string_view Face::family() const noexcept {
    return face_->family_name != nullptr ? face_->family_name : "";
  }

  std::string_view Face::style() const noexcept {
    return face_->style_name != nullptr ? face_->style_name : "";
  }

  bool Face::fixedPitch() const noexcept {
    return FT_IS_FIXED_WIDTH(face_.get()) != 0;
  }

  ShapedRunView::ShapedRunView(std::span<const hb_glyph_info_t> glyphs, std::span<const hb_glyph_position_t> positions, bool right_to_left) noexcept
      : glyphs_(glyphs),
        positions_(positions),
        right_to_left_(right_to_left) {}

  std::size_t ShapedRunView::size() const noexcept {
    return glyphs_.size();
  }

  bool ShapedRunView::rightToLeft() const noexcept {
    return right_to_left_;
  }

  ShapedGlyph ShapedRunView::glyph(std::size_t index) const noexcept {
    const auto& info = glyphs_[index];
    const auto& position = positions_[index];

    return {.index = info.codepoint, .cluster = info.cluster, .x_advance = position.x_advance, .y_advance = position.y_advance, .x_offset = position.x_offset, .y_offset = position.y_offset};
  }

  std::int32_t ShapedRunView::advance() const {
    std::int64_t advance = 0;

    for (const auto& position : positions_) {
      advance += position.x_advance;
    }

    return FontMetrics::roundFixed(advance);
  }

  std::span<const std::uint8_t> GlyphBitmapView::row(std::size_t index) const noexcept {
    return coverage.subspan(index * stride, width);
  }

  bool sameFontMatch(const FontMatch& left, const FontMatch& right) noexcept {
    return left.face_index == right.face_index && fieldText(left.path) == fieldText(right.path) && fieldText(left.postscript) == fieldText(right.postscript) && left.variation.count == right.variation.count && std::ranges::equal(left.variation.tags, right.variation.tags) && std::ranges::equal(left.variation.values, right.variation.values);
  }

}
