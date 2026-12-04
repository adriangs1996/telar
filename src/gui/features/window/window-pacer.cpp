module telar.gui.features.window;

import std;
import telar.gui.foundation.core;
import telar.base.ds;

namespace telar::gui::features::window {

  std::uint64_t FramePacer::resolveInterval(std::uint64_t display_interval_ns, ds::Option<std::uint16_t> maximum_fps) noexcept {
    const auto cap_interval_ns = maximum_fps ? nanoseconds_per_second / std::max<std::uint16_t>(*maximum_fps, 1) : 0;

    return std::clamp(std::max(display_interval_ns, cap_interval_ns), minimum_interval_ns, maximum_interval_ns);
  }

  std::uint64_t FramePacer::configure(std::uint64_t display_interval_ns, ds::Option<std::uint16_t> maximum_fps) noexcept {
    interval_ns_ = resolveInterval(display_interval_ns, maximum_fps);

    return interval_ns_;
  }

  std::uint64_t FramePacer::interval() const noexcept {
    return interval_ns_;
  }

  void FramePacer::noteInput(Pane pane, std::uint64_t now_ns) noexcept {
    if (!pane.attached || pane.pane_id == 0) {
      return;
    }

    ds::Option<std::size_t> vacant;
    std::size_t oldest = 0;
    auto oldest_started_ns = std::numeric_limits<std::uint64_t>::max();

    for (std::size_t index = 0; index < inputs_.size(); ++index) {
      const auto& previous = inputs_[index];
      if (!previous) {
        if (!vacant) {
          vacant = index;
        }

        continue;
      }

      if (previous->pane.pane_id == pane.pane_id) {
        if (!previous->rejects(pane, now_ns)) {
          inputs_.atMut(index) = InputGrace{.pane = pane, .started_ns = now_ns};
        }

        return;
      }

      if (previous->started_ns < oldest_started_ns) {
        oldest = index;
        oldest_started_ns = previous->started_ns;
      }
    }

    inputs_.atMut(vacant.valueOr(oldest)) = InputGrace{.pane = pane, .started_ns = now_ns};
  }

  bool FramePacer::idle(std::uint64_t now_ns) const noexcept {
    constexpr std::uint64_t idle_intervals = 2;

    return !last_preparation_ns_ || (now_ns >= *last_preparation_ns_ && now_ns - *last_preparation_ns_ >= interval_ns_ * idle_intervals);
  }

  bool FramePacer::canAdvanceInput(Pane pane, std::uint64_t now_ns) const noexcept {
    if (!idle(now_ns)) {
      return false;
    }

    return std::ranges::any_of(inputs_, [&](const auto& grace) {
      return grace && grace->active(now_ns) && grace->includes(pane);
    });
  }

  ds::Option<std::uint64_t> FramePacer::waitUntil(std::span<const Pane> panes, std::uint64_t now_ns) const noexcept {
    if (ordinaryAvailable(now_ns)) {
      return ds::none;
    }

    for (const auto& grace : inputs_) {
      if (grace && grace->active(now_ns) && std::ranges::any_of(panes, [&](Pane pane) {
            return grace->includes(pane);
          })) {
        return ds::none;
      }
    }

    return after(anchor_ns_.valueOr(now_ns), interval_ns_);
  }

  void FramePacer::record(std::span<const Pane> panes, std::uint64_t now_ns) noexcept {
    const auto due_ns = anchor_ns_ ? ds::Option{after(*anchor_ns_, interval_ns_)} : ds::none;
    const bool scheduled = due_ns && *due_ns <= now_ns && now_ns - *due_ns < interval_ns_;
    const bool ordinary_available = ordinaryAvailable(now_ns);

    for (auto& grace : inputs_.viewMut()) {
      if (!grace || now_ns < grace->started_ns || (!ordinary_available && !grace->active(now_ns))) {
        continue;
      }

      const auto matched = std::ranges::find_if(panes, [&](Pane pane) {
        return grace->includes(pane);
      });
      if (matched == panes.end()) {
        continue;
      }

      if (!ordinary_available && !scheduled && grace->frames_left != 0) {
        --grace.getMut().frames_left;
      }

      grace.getMut().pane = *matched;
    }

    anchor_ns_ = scheduled ? *due_ns : now_ns;
    last_preparation_ns_ = now_ns;
  }

  bool FramePacer::InputGrace::includes(Pane candidate) const noexcept {
    return candidate.attached && candidate.pane_id == pane.pane_id && candidate.attachment_generation == pane.attachment_generation && candidate.frame_id >= pane.frame_id && candidate.graphics_revision >= pane.graphics_revision && (candidate.frame_id > pane.frame_id || candidate.graphics_revision > pane.graphics_revision);
  }

  bool FramePacer::InputGrace::rejects(Pane candidate, std::uint64_t now_ns) const noexcept {
    return pane.attachment_generation > candidate.attachment_generation || now_ns < started_ns || (pane.attachment_generation == candidate.attachment_generation && (pane.frame_id > candidate.frame_id || pane.graphics_revision > candidate.graphics_revision));
  }

  bool FramePacer::InputGrace::active(std::uint64_t now_ns) const noexcept {
    return now_ns >= started_ns && now_ns - started_ns < input_grace_ns && frames_left != 0;
  }

  std::uint64_t FramePacer::after(std::uint64_t now_ns, std::uint64_t interval_ns) noexcept {
    return now_ns + std::min(std::numeric_limits<std::uint64_t>::max() - now_ns, interval_ns);
  }

  bool FramePacer::ordinaryAvailable(std::uint64_t now_ns) const noexcept {
    return !anchor_ns_ || (now_ns >= *anchor_ns_ && now_ns - *anchor_ns_ >= interval_ns_);
  }

}
