export module telar.gui.ui.kit.fonts:font_asset;

import std;
import telar.tbc;
import :font_source;
import telar.gui.foundation.fonts;
import telar.gui.foundation.core;

export namespace telar::gui::qt {

  class FontAsset {
  public:
    // Shares the bytes the font was read into, which no one writes after, so it copies nothing:
    // a font of up to 64 MiB is adopted on the window's thread.
    [[tbc::hot_path]] inline explicit FontAsset(const FontData& data)
        : bytes_(data.bytes),
          match_(data.match) {}

    ~FontAsset() = default;
    FontAsset(const FontAsset&) = delete;
    FontAsset& operator=(const FontAsset&) = delete;
    FontAsset(FontAsset&&) = delete;
    FontAsset& operator=(FontAsset&&) = delete;

    [[tbc::hot_path]] [[nodiscard]] inline std::span<const std::uint8_t> bytes() const noexcept {
      return byteSpan(bytes_);
    }

    [[tbc::hot_path]] [[nodiscard]] inline const fonts::FontMatch& match() const noexcept {
      return match_;
    }

  private:
    const QByteArray bytes_;
    fonts::FontMatch match_;
  };

}
