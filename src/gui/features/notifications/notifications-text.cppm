module;

// A notice's message wrapped to the lines a card shows, the last one shortened to fit.
export module telar.gui.features.notifications:text;

import std;
import telar.tbc;

import telar.base.memory.containers;
import telar.gui.foundation.core;
import telar.gui.foundation.text;
import telar.base.ds;

// Interface: presentation/notification_text.cppm
export {
  namespace telar::gui::features::notifications {

    class NotificationText {
    public:
      static constexpr std::size_t maximum_lines = 3;

      [[nodiscard]] std::size_t count() const noexcept;

      [[nodiscard]] std::string_view line(std::size_t index) const;

      // The lines view the wrapped text, region `a`, but for a shortened last line, which the text owns.
      // Stays here: generic over the caller's measure, which the wrapping calls through a function pointer.
      template <LabelMeasure Measure>
      [[tbc::generic]] void wrap(tbc::val_a<std::string_view> text, float width, Measure& measure) {
        auto call = [&measure](std::string_view part) -> float {
          return measure(part);
        };

        const auto forward = [](void* target, std::string_view part) -> float {
          [[tbc::unsafe("target is call's address, which wrapMeasured hands back unchanged while it runs")]] {
            return (*static_cast<decltype(call)*>(target))(part);
          }
        };

        wrapMeasured(text, width, {.target = &call, .call = forward});
      }

    private:
      static constexpr std::string_view whitespace = " \t\r\n";

      // The caller's measure behind a function pointer.
      struct Measured {
        void* target = nullptr;
        float (*call)(void*, std::string_view) = nullptr;

        float operator()(std::string_view text) const;
      };

      void wrapMeasured(tbc::val_a<std::string_view> text, float width, Measured measure);

      [[nodiscard]] static std::string_view trimStart(std::string_view text) noexcept;

      [[nodiscard]] static std::size_t wrapEnd(std::string_view paragraph, float width, Measured& measure);

      void fitTail(tbc::val_a<std::string_view> paragraph, bool following_paragraph, float width, Measured& measure);

      tbc::val_a<ds::Array<std::string_view, maximum_lines>> lines_{};
      runtime::FixedText<TextFit::maximum_bytes> tail_;
      std::size_t count_ = 0;
      bool owned_tail_ = false;
    };

  }
}
