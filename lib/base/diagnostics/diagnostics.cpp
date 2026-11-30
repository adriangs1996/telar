module telar.base.diagnostics;

import std;

namespace telar {

  TimedScope::TimedScope(Timing& timing) noexcept
      : TimedScope(&timing) {}

  TimedScope::TimedScope(Timing* timing) noexcept
      : timing_(timing),
        started_(timing == nullptr ? Clock::time_point{} : Clock::now()) {}

  TimedScope::~TimedScope() {
    if (timing_ != nullptr) {
      timing_->observe(static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - started_).count()));
    }
  }

}

namespace telar::runtime {

  namespace {

    // The first of the rows recorded longest ago.
    template <typename Row>
    std::size_t oldest(std::span<const Row> rows) noexcept {
      std::size_t slot = 0;

      for (std::size_t index = 1; index < rows.size(); ++index) {
        if (rows[index].last_ms < rows[slot].last_ms) {
          slot = index;
        }
      }

      return slot;
    }

  }

  std::int64_t wallMilliseconds() noexcept {
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count();
  }

  LimitReach LimitLedger::Row::reach() const noexcept {
    return {.name = name.view(), .noun = noun.view(), .value = value, .requested = requested, .route = route.view()};
  }

  LimitLedger::Recorded LimitLedger::record(const LimitReach& reach, std::uint32_t hits) {
    std::size_t slot = 0;

    while (slot < count_ && rows_[slot].name.view() != reach.name) {
      ++slot;
    }

    if (slot == count_) {
      if (count_ < capacity) {
        ++count_;
      } else {
        // Every row is taken: the one recorded longest ago makes room.
        slot = oldest(rows_.view().first(count_));

        evicted_ = saturatedAdd(evicted_, 1);
      }

      rows_.atMut(slot) = {};
      rows_.atMut(slot).name.assign(reach.name);
    }

    auto* const row = &rows_.atMut(slot);

    row->noun.assign(reach.noun);
    row->route.assign(reach.route);
    row->value = reach.value;
    if (reach.requested) {
      row->requested = reach.requested;
    }

    row->hits = saturatedAdd(row->hits, hits);
    row->last_ms = wallMilliseconds();
    const auto now = std::chrono::steady_clock::now();
    const bool show = !row->shown || now - *row->shown >= std::chrono::minutes{1};
    if (show) {
      row->shown = now;
    }

    return {.row = *row, .show = show, .slot = slot};
  }

  std::span<const LimitLedger::Row> LimitLedger::rows() const noexcept {
    return std::span{rows_}.first(count_);
  }

  std::uint64_t LimitLedger::evicted() const noexcept {
    return evicted_;
  }

}
