module telar.gui.ui.app.panes.terminal;

import std;
import telar.gui.qt;
import telar.gui.qt.platform;
import telar.gui.ui.kit.motion;
import telar.gui.ui.kit.scene;
import telar.gui.application;
import telar.base.ds;
import telar.gui.foundation.core;
import telar.wire.vocabulary;

namespace telar::gui::qt {
  using Qt::StringLiterals::operator""_s;

  namespace {

    // A view released this long after it came to rest gives back the rows it kept beyond its screen.
    constexpr std::chrono::milliseconds row_release_delay{1500};
    // Moves of the runtime's view no farther than this many rows ease in, as a wheel notch does;
    // farther ones glide.
    constexpr double eased_rows = 3;

    QString stateName(CommandBlockState state) {
      switch (state) {
      case CommandBlockState::running:
        return u"running"_s;
      case CommandBlockState::succeeded:
        return u"succeeded"_s;
      case CommandBlockState::failed:
        return u"failed"_s;
      case CommandBlockState::session:
        return u"session"_s;
      case CommandBlockState::background:
        return u"background"_s;
      case CommandBlockState::interrupted:
        break;
      }

      return u"interrupted"_s;
    }

    // A command still going: one running, or an ssh whose session is open.
    bool going(CommandBlockState state) {
      return state == CommandBlockState::running || state == CommandBlockState::session;
    }

  }

  bool TerminalItem::mapsRows() const noexcept {
    const auto* current = pane();

    return current != nullptr && controller_ != nullptr && controller_->session().readsRows() && current->attached && current->scrollback_generation != 0 && !current->screen.modes().alternate_screen && current->screen.rows() != 0 && current->screen.columns() != 0;
  }

  bool TerminalItem::smoothScroll() const noexcept {
    return mapsRows() && controller_ != nullptr && controller_->configuration().scroll.smooth;
  }

  double TerminalItem::rowHeight() const noexcept {
    return font_.cell.height();
  }

  std::uint64_t TerminalItem::scrollNow() const {
    if (auto* const scene_window = window(); scene_window != nullptr) {
      return WindowAnimationClock::forWindow(*scene_window).now();
    }

    return static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count());
  }

  double TerminalItem::scrollLimit() const {
    const auto* current = pane();
    if (current == nullptr) {
      return 0;
    }

    const auto& screen = current->screen;
    const auto shown = current->folds.shownRows(screen.scroll().total_rows);
    const auto rows = static_cast<std::uint64_t>(screen.rows());

    return static_cast<double>(shown > rows ? shown - rows : 0) * rowHeight();
  }

  // The runtime's view for a view whose top is shown row `top`: from that row, or from the bottom
  // once the rows drawn reach the live screen, so its changing rows come in the screen's frames.
  std::uint32_t TerminalItem::runtimeOffset(std::uint64_t top) const {
    const auto* current = pane();
    const auto& screen = current->screen;
    const auto total = static_cast<std::uint64_t>(screen.scroll().total_rows);
    const auto rows = static_cast<std::uint64_t>(screen.rows());
    const auto bottom = total > rows ? total - rows : 0;
    const auto& folds = current->folds;
    const auto row = folds.row(top);

    if (!folds.empty()) {
      const auto shown = folds.shownRows(total);
      const auto last = folds.row(std::min<std::uint64_t>(top + rows, shown == 0 ? 0 : shown - 1));
      if (last >= bottom) {
        return static_cast<std::uint32_t>(bottom);
      }
    }

    return static_cast<std::uint32_t>(std::min(row, bottom));
  }

  void TerminalItem::bindScrollClock() {
    QObject::disconnect(scroll_frame_connection_);
    if (window() == nullptr) {
      return;
    }

    // Each frame's sample before its polish pass, as the window's other animations take theirs.
    scroll_frame_connection_ = connect(window(), &QQuickWindow::afterAnimating, this, [this] {
      if (animating() && isVisible()) {
        scroll_frame_requested_ = true;
        polish();
      }
    });
  }

  void TerminalItem::startScrollFrames() {
    scroll_release_.stop();
    scroll_frame_requested_ = true;
    polish();
    if (auto* const scene_window = window(); scene_window != nullptr) {
      scene_window->update();
    }
  }

  void TerminalItem::advanceScroll() {
    scroll_frame_requested_ = false;
    if (!mapsRows()) {
      motion_.stop();
      fold_motion_.reset();
      return;
    }

    advanceFoldMotion();
    const auto moving = motion_.advance(scrollTime());

    applyScroll(driven_);
    if (moving || fold_motion_) {
      if (auto* const scene_window = window(); scene_window != nullptr) {
        scene_window->update();
      }
    } else {
      scroll_release_.start(row_release_delay);
    }
  }

  // Takes what changed in the pane: rows the scrollback dropped above the view, folds opened or
  // closed, and a runtime view moved by someone else (a command selected, copy mode, typing,
  // output followed), which the view glides to.
  void TerminalItem::synchronizeScroll() {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr) {
      return;
    }

    const auto cell = rowHeight();
    if (!mapsRows() || cell <= 0) {
      motion_.stop();
      expected_offset_.reset();
      view_rows_.clear();
      application::terminal::input::showTop(controller_->sessionMut(), pane_id_, ds::none);
      top_row_ = current->screen.scroll().offset;
      if (std::not_equal_to<>{}(std::exchange(shift_, 0), 0)) {
        scrollChanged();
      }

      return;
    }

    motion_.tune({.wheel_ms = static_cast<double>(controller_->configuration().scroll.wheel_ms)});
    // At the end, the view follows the output; a fold that moves the end does not drag it along,
    // while a document that comes or grows at the end is output like any other.
    bool following = !motion_.moving() && motion_.position() >= motion_.limit() - (cell / 2);
    if (following) {
      left_end_rows_.reset();
    }

    followDroppedRows(following);
    following = !anchorFolds() && following;
    motion_.setLimit(scrollLimit());
    followRuntimeView(following);

    // Copy mode reads whole rows: the view settles on the row at its top.
    const auto& copy = controller_->copy().state();
    if (copy && copy->pane_id == pane_id_ && !motion_.moving() && shift_ > 0) {
      motion_.glide(static_cast<double>(top_row_) * cell, scrollTime(), static_cast<double>(current->screen.rows()) * cell);
      driven_ = false;
    }

    applyScroll(driven_);
    if (motion_.moving()) {
      startScrollFrames();
    }
  }

  ScrollTime TerminalItem::scrollTime() const {
    return {.nanoseconds = static_cast<std::int64_t>(scrollNow())};
  }

  // Rows the scrollback dropped above the view: it moves up as far to keep showing its rows.
  void TerminalItem::followDroppedRows(bool following) {
    if (controller_ == nullptr) {
      return;
    }

    const auto dropped = controller_->sessionMut().takeDroppedRows(pane_id_);
    if (dropped == 0) {
      return;
    }

    if (expected_offset_) {
      expected_offset_ = static_cast<std::uint32_t>(*expected_offset_ > dropped ? *expected_offset_ - dropped : 0);
    }

    if (!following) {
      motion_.place(std::max(0.0, motion_.position() - (static_cast<double>(dropped) * rowHeight())));
    }
  }

  // A fold opened or closed: the row at the top stays there, or, folded away, its command's
  // separator takes the top.
  bool TerminalItem::anchorFolds() {
    const auto* current = pane();
    if (current == nullptr || current->fold_revision == fold_revision_) {
      return false;
    }

    fold_revision_ = current->fold_revision;
    // One fold opened or closed, its first row the same before and after, moves what is below
    // its separator; several at once, or one that only grew, simply show their rows.
    // Only folds move; documents drawn in place of their rows simply show them.
    ds::Vec<application::FoldMap<>::Span, Memory> spans{adapter_};

    for (const auto& span : current->folds.spans()) {
      if (span.shown == 0) {
        spans.push(span);
      }
    }

    ds::Option<application::FoldMap<>::Span> changed;
    bool closed = false;
    std::size_t changes = 0;
    const auto has = [](std::span<const application::FoldMap<>::Span> list, std::uint32_t first) {
      return std::ranges::any_of(list, [first](const application::FoldMap<>::Span& span) {
        return span.first == first;
      });
    };

    for (const auto& span : shown_folds_) {
      if (!has(spans.view(), span.first)) {
        changed = span;
        ++changes;
      }
    }

    for (const auto& span : spans) {
      if (!has(shown_folds_.view(), span.first)) {
        changed = span;
        closed = true;
        ++changes;
      }
    }

    shown_folds_ = std::move(spans);
    // The row at the top as the view last drew it under the old folds; the rows laid out since
    // may already count the new ones.
    if (!top_anchor_) {
      return changes != 0;
    }

    const auto cell = rowHeight();
    const auto& folds = current->folds;
    const auto anchor = *top_anchor_;
    const auto part = motion_.position() - (static_cast<double>(top_row_) * cell);
    auto target = (static_cast<double>(folds.display(anchor)) * cell) + part;

    if (folds.hides(anchor)) {
      const auto blocks = current->blocks.view();
      const auto found = std::ranges::find_if(blocks.rbegin(), blocks.rend(), [anchor](const CommandBlock& block) {
        return block.row <= anchor;
      });
      if (found != blocks.rend()) {
        target = static_cast<double>(folds.display(GuiSession::separatorRow(*current, static_cast<std::size_t>(blocks.rend() - found - 1)))) * cell;
      }
    }

    motion_.setLimit(scrollLimit());
    motion_.place(target);
    driven_ = true;
    if (changes == 1 && changed) {
      startFoldMotion(*changed, closed);
    } else {
      fold_motion_.reset();
      placeFoldMotion();
    }

    return changes != 0;
  }

  const application::FoldMap<>& TerminalItem::viewFolds() const noexcept {
    // Every caller holds the pane; without one there are no folds of its own to show.
    const auto* current = pane();
    if (fold_motion_ || current == nullptr) {
      return transit_folds_;
    }

    return current->folds;
  }

  // The output under a separator in view folds or unfolds as a body that shrinks or grows: its
  // rows go under, or come out from, the edge that moves, and the rows below follow the edge. Only
  // the part in view moves, so a long output takes no longer than a short one.
  void TerminalItem::startFoldMotion(application::FoldMap<>::Span span, bool closed) {
    const auto* current = pane();
    const auto cell = rowHeight();
    if (current == nullptr || span.first == 0 || span.count == 0 || cell <= 0) {
      return;
    }

    const auto top = static_cast<std::uint64_t>(std::floor(motion_.position() / cell));
    const auto separator = current->folds.display(span.first - 1);
    const auto rows = static_cast<std::uint64_t>(current->screen.rows());
    if (separator < top || separator >= top + rows) {
      return;
    }

    const auto room = top + rows - separator;
    const auto moving_rows = std::min<std::uint64_t>(span.count, room);
    constexpr double shortest_ms = 150;
    constexpr double longest_ms = 280;
    constexpr double ms_per_row = 4;

    fold_motion_ = FoldMotion{
        .first = span.first,
        .count = span.count,
        .closing = closed,
        .height = static_cast<double>(moving_rows) * cell,
        .duration_ms = std::clamp(shortest_ms + (static_cast<double>(moving_rows) * ms_per_row), shortest_ms, longest_ms),
        .start = scrollTime(),
    };

    advanceFoldMotion();
    startScrollFrames();
  }

  void TerminalItem::advanceFoldMotion() {
    if (!fold_motion_) {
      return;
    }

    const auto* current = pane();
    const auto cell = rowHeight();
    const auto progress = std::clamp(scrollTime().millisecondsSince(fold_motion_->start) / fold_motion_->duration_ms, 0.0, 1.0);
    if (current == nullptr || progress >= 1 || cell <= 0) {
      fold_motion_.reset();
      placeFoldMotion();
      layoutRows();
      refreshBlocks();
      markMatches();
      update();
      return;
    }

    // Eased both ways: the body starts and stops moving gently.
    const auto eased = progress < 0.5 ? 4 * progress * progress * progress : 1 - (std::pow((-2 * progress) + 2, 3) / 2);
    const auto shown = fold_motion_->height * (fold_motion_->closing ? 1 - eased : eased);
    constexpr double whole = 1e-6;
    const auto rows = std::min<std::size_t>(fold_motion_->count, static_cast<std::size_t>(std::ceil((shown / cell) - whole)));

    // The pane's folds, this one hiding only what is past the edge.
    ds::Vec<application::FoldMap<>::Span, Memory> spans{adapter_};

    for (const auto& span : current->folds.spans()) {
      if (span.first != fold_motion_->first) {
        spans.push(span);
      }
    }

    const auto count = fold_motion_->closing ? [&] {
      const auto found = std::ranges::find(current->folds.spans(), fold_motion_->first, &application::FoldMap<>::Span::first);

      return found == current->folds.spans().end() ? fold_motion_->count : found->count;
    }()
                                             : fold_motion_->count;
    if (count > rows) {
      spans.push({.first = fold_motion_->first + static_cast<std::uint32_t>(rows), .count = count - static_cast<std::uint32_t>(rows)});
    }

    transit_folds_.assign(spans.view());
    fold_shown_ = rows;

    fold_height_ = shown;
    layoutRows();
    requestViewRows(true);
    refreshBlocks();
    markMatches();
    update();
  }

  // Where the moving fold's rows are drawn, from the view's top: the rows below on the edge, the
  // output row it crosses fading under it.
  void TerminalItem::placeFoldMotion() {
    int from = -1;
    qreal offset = 0;
    const auto cell = rowHeight();
    if (fold_motion_ && cell > 0) {
      const auto rows = static_cast<std::int64_t>(fold_shown_);
      const auto separator = static_cast<std::int64_t>(transit_folds_.display(fold_motion_->first - 1)) - static_cast<std::int64_t>(top_row_);

      from = static_cast<int>(separator + 1 + rows);
      offset = static_cast<qreal>(fold_height_ - (static_cast<double>(rows) * cell));
      fold_fade_row_ = rows == 0 ? -1 : from - 1;
      fold_fade_ = rows == 0 ? 1.0F : static_cast<float>(std::clamp((fold_height_ - (static_cast<double>(rows - 1) * cell)) / cell, 0.0, 1.0));
    } else {
      fold_fade_row_ = -1;
    }

    if (from != fold_from_ || std::not_equal_to<>{}(offset, fold_offset_)) {
      fold_from_ = from;
      fold_offset_ = offset;
      scrollChanged();
    }
  }

  // The client asked the runtime for a view this view did not: it catches up. A frame showing an
  // older view while the runtime turns to a newer one is not a move.
  void TerminalItem::followRuntimeView(bool following) {
    const auto* current = pane();
    if (current == nullptr) {
      return;
    }

    const auto& screen = current->screen;
    const auto& scroll = screen.scroll();

    if (expected_offset_ && viewport_requests_ == current->viewport_requests) {
      if (following && !motion_.moving()) {
        // Output grew under a view that follows it.
        motion_.place(motion_.limit());
      }

      return;
    }

    const auto cell = rowHeight();
    const auto rows = static_cast<std::uint64_t>(screen.rows());
    const auto total = static_cast<std::uint64_t>(scroll.total_rows);
    const auto bottom = total > rows ? total - rows : 0;
    const auto viewport = static_cast<double>(rows) * cell;
    const auto target = static_cast<double>(current->folds.display(scroll.offset)) * cell;
    const auto now = scrollTime();
    const bool end = scroll.offset >= bottom;
    if (!expected_offset_ || (end && following)) {
      motion_.place(end ? motion_.limit() : target);
    } else if (end) {
      motion_.glideToEnd(now, viewport);
    } else if (std::abs(target - motion_.position()) <= eased_rows * cell) {
      motion_.wheel(target - motion_.destination(), now);
    } else {
      motion_.glide(target, now, viewport);
    }

    driven_ = false;
    expected_offset_ = scroll.offset;
    viewport_requests_ = current->viewport_requests;
  }

  void TerminalItem::applyScroll(bool driven) {
    const auto* current = pane();
    const auto cell = rowHeight();
    if (current == nullptr || controller_ == nullptr || cell <= 0 || !mapsRows()) {
      return;
    }

    const auto position = motion_.position();
    constexpr double row_tolerance = 1e-6;
    auto top = static_cast<std::uint64_t>(std::floor((position / cell) + row_tolerance));
    const auto* const scene_window = window();
    const auto scale = scene_window == nullptr ? 1.0 : scene_window->effectiveDevicePixelRatio();
    // Whole physical pixels keep the glyphs sharp while they move.
    auto shift = std::round((position - (static_cast<double>(top) * cell)) * scale) / scale;
    constexpr double half_pixel = 0.5;
    if (shift >= cell - (half_pixel / scale)) {
      ++top;
      shift = 0;
    }

    shift = std::max(0.0, shift);
    const bool crossed = top != top_row_;
    const bool shifted = std::not_equal_to<>{}(shift, shift_);

    top_row_ = top;
    placeFoldMotion();
    // The session moves the view from where it is drawn, not from the runtime's view.
    application::terminal::input::showTop(controller_->sessionMut(), pane_id_, top);
    if (std::not_equal_to<>{}(shift, shift_)) {
      shift_ = shift;
      scrollChanged();
    }

    // The user's motion leads the runtime's view, at most once a frame; copy mode owns it while it reads.
    const auto& copy = controller_->copy().state();
    const bool copying = copy && copy->pane_id == pane_id_;
    // At rest, the runtime's view is where the view draws from, whoever moved it: a command
    // selected whose rows folds bring nearer the live end leaves the live screen drawn, which the
    // runtime's view then covers.
    if ((driven || !motion_.moving()) && !copying) {
      const auto desired = runtimeOffset(top);
      if (!expected_offset_ || *expected_offset_ != desired) {
        expected_offset_ = desired;
        controller_->sessionMut().scrollToRow(pane_id_, desired);
        expected_offset_ = current->screen.scroll().offset;
        viewport_requests_ = current->viewport_requests;
      }
    }

    layoutRows();
    top_anchor_ = !view_rows_.empty() && view_rows_.front().exists ? ds::Option{view_rows_.front().row} : ds::none;
    requestViewRows(motion_.moving());
    // A new top row moves the separators; within a row only the shift, the pinned separator and
    // the rail's view change.
    if (crossed) {
      update();
      refreshBlocks();
      markMatches();
    } else if (shifted) {
      update();
      refreshScrollViews(false);
    }
  }

  // The rows drawn from the top shown row down, a row more than the screen for the one partly
  // shown at the bottom: from the screen where it holds them, else from the rows kept apart.
  void TerminalItem::layoutRows() {
    const auto* current = pane();
    if (current == nullptr || !mapsRows()) {
      view_rows_.clear();
      return;
    }

    const auto& screen = current->screen;
    const auto rows = static_cast<std::size_t>(screen.rows());
    const auto total = static_cast<std::uint64_t>(screen.scroll().total_rows);
    const auto& folds = viewFolds();
    const auto shown = folds.shownRows(total);
    const auto first = static_cast<std::uint64_t>(screen.cellsOffset());

    view_rows_.resize(rows + 1);
    for (std::size_t index = 0; index < view_rows_.size(); ++index) {
      auto& view = view_rows_.atMut(index);
      const auto display = top_row_ + index;

      view.exists = display < shown;
      view.row = view.exists ? folds.row(display) : 0;
      view.exists = view.exists && view.row < total;
      view.screen_row = view.exists && view.row >= first && view.row < first + rows ? static_cast<std::int32_t>(view.row - first) : -1;
    }
  }

  // Asks the runtime for the rows drawn that the screen does not hold, and while the view moves
  // for `overscan` views of rows around them.
  void TerminalItem::requestViewRows(bool moving) {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr || !mapsRows()) {
      return;
    }

    const auto& screen = current->screen;
    const auto rows = static_cast<std::uint64_t>(screen.rows());
    const auto& folds = viewFolds();
    const auto shown = folds.shownRows(screen.scroll().total_rows);
    if (shown == 0) {
      return;
    }

    const auto margin = moving ? static_cast<std::uint64_t>(std::ceil(controller_->configuration().scroll.overscan * static_cast<float>(rows))) : 0;
    const auto first = top_row_ > margin ? top_row_ - margin : 0;
    const auto last = std::min(shown - 1, top_row_ + rows + margin);
    auto& session = controller_->sessionMut();
    const auto trimmed = current->scrollback_trimmed;
    // Contiguous runs of rows, which folds break apart.
    auto run_first = folds.row(first);
    auto run_last = run_first;

    for (auto display = first + 1; display <= last; ++display) {
      const auto row = folds.row(display);
      if (row != run_last + 1) {
        session.requestRows(pane_id_, trimmed + run_first, trimmed + run_last);
        run_first = row;
      }

      run_last = row;
    }

    session.requestRows(pane_id_, trimmed + run_first, trimmed + run_last);
  }

  ds::Option<std::size_t> TerminalItem::screenRowAt(double drawn) const noexcept {
    const auto* current = pane();
    if (current == nullptr || current->screen.rows() == 0 || !std::isfinite(drawn)) {
      return ds::none;
    }

    const auto index = static_cast<std::int64_t>(std::floor(drawn));

    if (view_rows_.empty()) {
      return static_cast<std::size_t>(std::clamp<std::int64_t>(index, 0, current->screen.rows() - 1));
    }

    if (index < 0 || std::cmp_greater_equal(index, view_rows_.size()) || view_rows_[static_cast<std::size_t>(index)].screen_row < 0) {
      return ds::none;
    }

    return static_cast<std::size_t>(view_rows_[static_cast<std::size_t>(index)].screen_row);
  }

  bool TerminalItem::scrollWheel(const QWheelEvent& event) {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr || !smoothScroll()) {
      return false;
    }

    // A program that reads the wheel gets it; copy mode moves its own view.
    const auto& mouse = current->screen.mouse();
    if (mouse.sgr && (mouse.tracking == MouseTracking::normal || mouse.tracking == MouseTracking::button || mouse.tracking == MouseTracking::any)) {
      return false;
    }

    if (controller_->copy().state()) {
      return false;
    }

    const auto cell = rowHeight();
    if (cell <= 0) {
      return false;
    }

    const auto now = scrollTime();
    const auto precise = !event.pixelDelta().isNull() && event.source() == Qt::MouseEventSynthesizedBySystem;

    // Where the live end is as the view leaves it, before output moves it on.
    if (!left_end_rows_ && motion_.destination() >= motion_.limit() - (cell / 2)) {
      left_end_rows_ = current->scrollback_trimmed + current->screen.scroll().total_rows;
    }

    if (precise) {
      scrollGesture(event, cell, now);
    } else {
      constexpr double wheel_unit = 120;
      const auto notches = -static_cast<double>(event.angleDelta().y()) / wheel_unit;

      motion_.wheel(notches * WheelAccumulator::rows_per_line * cell, now);
      // Notches down that reach where the live end was glide to the end as it moves: output
      // that arrives while they ease would leave them short of it.
      if (notches > 0 && motion_.destination() >= leftEnd() - (cell / 2)) {
        motion_.glideToEnd(now, static_cast<double>(current->screen.rows()) * cell);
      }
    }

    driven_ = true;
    applyScroll(true);
    if (motion_.moving()) {
      startScrollFrames();
    }

    return true;
  }

  void TerminalItem::scrollGesture(const QWheelEvent& event, double cell, ScrollTime now) {
    const auto phase = event.phase();
    if (phase == Qt::ScrollBegin) {
      // A finger on the trackpad stops a fling.
      motion_.stop();
    } else if (phase == Qt::ScrollEnd) {
      // macOS continues the gesture with its own momentum; elsewhere the view flings on.
      if constexpr (platform::native_scroll_events) {
        motion_.settle();
      } else {
        motion_.release(now);
      }
    } else {
      motion_.follow(-event.pixelDelta().y(), now);
    }

    // A gesture that ends where the live end was takes the view back to it.
    if (!motion_.moving() && motion_.position() >= leftEnd() - (cell / 2)) {
      motion_.place(motion_.limit());
    }
  }

  std::uint64_t TerminalItem::rowsSinceLeftEnd() const {
    const auto* current = pane();
    const auto left = left_end_rows_ ? left_end_rows_ : away_rows_;
    if (current == nullptr || !left) {
      return 0;
    }

    const auto stable_total = current->scrollback_trimmed + current->screen.scroll().total_rows;

    return stable_total > *left ? stable_total - *left : 0;
  }

  double TerminalItem::leftEnd() const {
    return std::max(0.0, motion_.limit() - (static_cast<double>(rowsSinceLeftEnd()) * rowHeight()));
  }

  void TerminalItem::scrollToEnd() {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr) {
      return;
    }

    if (controller_->prompt().selectedBlock(pane_id_)) {
      controller_->selectBlock(pane_id_, ds::none);
      return;
    }

    controller_->scrollToRow(pane_id_, std::numeric_limits<std::uint32_t>::max());
    // The runtime may be at its end already, under a view that is not: the view goes there itself.
    const auto cell = rowHeight();
    if (mapsRows() && cell > 0) {
      motion_.setLimit(scrollLimit());
      motion_.glideToEnd(scrollTime(), static_cast<double>(current->screen.rows()) * cell);
      driven_ = false;
      startScrollFrames();
    }

    refresh();
  }

  void TerminalItem::scrollToFraction(qreal fraction, bool glide) {
    const auto* current = pane();
    const auto cell = rowHeight();
    if (current == nullptr || !mapsRows() || cell <= 0 || !std::isfinite(fraction)) {
      return;
    }

    const auto rows = static_cast<double>(current->screen.rows());
    const auto shown = static_cast<double>(current->folds.shownRows(current->screen.scroll().total_rows));
    const auto target = ((std::clamp(fraction, 0.0, 1.0) * shown) - (rows / 2)) * cell;

    if (glide) {
      motion_.glide(target, scrollTime(), rows * cell);
    } else {
      motion_.place(target);
    }

    driven_ = true;
    applyScroll(true);
    if (motion_.moving()) {
      startScrollFrames();
    }
  }

  void TerminalItem::toggleFold(int index) {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr || index < 0 || std::cmp_greater_equal(index, current->blocks.size())) {
      return;
    }

    auto& session = controller_->sessionMut();

    const application::BlockAt block{.pane_id = pane_id_, .index = static_cast<std::size_t>(index)};

    session.fold(block, !session.folded(block));
    refresh();
  }

  // The pinned separator, the rail and the way back to the live end, from where the view is.
  void TerminalItem::refreshScrollViews(bool segments_changed) {
    const auto* current = pane();
    QVariantMap sticky;
    bool telar = false;
    qreal rail_rows = 1;
    qreal rail_top = 0;
    qreal rail_height = 1;
    Arrivals arrivals;

    if (current != nullptr && controller_ != nullptr) {
      const auto& screen = current->screen;
      const auto total = static_cast<std::uint64_t>(screen.scroll().total_rows);
      const auto shown = std::max<std::uint64_t>(1, mapsRows() ? current->folds.shownRows(total) : total);
      const auto rows = static_cast<std::uint64_t>(screen.rows());
      const auto cell = rowHeight();
      const auto top = mapsRows() ? top_row_ : static_cast<std::uint64_t>(screen.scroll().offset);
      const auto part = cell > 0 ? shift_ / cell : 0;

      telar = controller_->configuration().prompt.mode == PromptMode::telar && current->shell.shell != IntegratedShell::none && !screen.modes().alternate_screen;
      rail_rows = static_cast<qreal>(shown);
      rail_top = (static_cast<qreal>(top) + part) / rail_rows;
      rail_height = std::min<qreal>(1, static_cast<qreal>(rows) / rail_rows);

      if (telar && mapsRows() && controller_->configuration().scroll.sticky_headers) {
        sticky = pinnedBlock();
      }

      arrivals = arrivalsSince(top + rows >= shown, telar);
    }

    if (sticky != sticky_block_) {
      sticky_block_ = std::move(sticky);
      stickyChanged();
    }

    if (segments_changed) {
      rail_segments_.reconcile(telar ? railSegmentRecords() : QList<QVariantMap>{});
    }

    if (std::not_equal_to<>{}(rail_rows, rail_rows_) || std::not_equal_to<>{}(rail_top, rail_top_) || std::not_equal_to<>{}(rail_height, rail_height_)) {
      rail_rows_ = rail_rows;
      rail_top_ = rail_top;
      rail_height_ = rail_height;
      scrollChanged();
    }

    if (arrivals.rows != rows_arrived_ || arrivals.finished != finished_below_) {
      rows_arrived_ = arrivals.rows;
      finished_below_ = std::move(arrivals.finished);
      placeChanged();
    }
  }

  // Keep the row positions stable as the live end grows. The rail scales them by its row count.
  QList<QVariantMap> TerminalItem::railSegmentRecords() const {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr) {
      return {};
    }

    const auto& folds = current->folds;
    const auto& blocks = current->blocks;
    const auto selected = controller_->prompt().selectedBlock(pane_id_);
    const auto& session = controller_->session();
    QList<QVariantMap> segments;

    segments.reserve(static_cast<qsizetype>(blocks.size()));
    for (std::size_t index = 0; index < blocks.size(); ++index) {
      segments.append(QVariantMap{
          {u"key"_s, static_cast<qulonglong>(GuiSession::blockKey(*current, index))},
          {u"state"_s, stateName(blocks[index].state)},
          {u"first"_s, static_cast<qreal>(folds.display(blocks[index].row))},
          {u"end"_s, index + 1 < blocks.size() ? static_cast<qreal>(folds.display(blocks[index + 1].row)) : -1.0},
          {u"selected"_s, selected == index},
          {u"folded"_s, session.folded({.pane_id = pane_id_, .index = index})},
          {u"marks"_s, markLetters(*current, index)},
          {u"tip"_s, blockPlace(blocks[index]).value(u"tip"_s)},
      });
    }

    return segments;
  }

  int TerminalItem::railSegmentAt(qreal fraction) const {
    for (int index = 0; index < rail_segments_.rowCount(); ++index) {
      const auto record = rail_segments_.index(index).data(ListModel::record_role).toMap();
      const auto first = record.value(u"first"_s).toReal();
      const auto end = record.value(u"end"_s).toReal();
      const auto top = first / rail_rows_;
      const auto height = std::max<qreal>(0, (end < 0 ? rail_rows_ : end) - first) / rail_rows_;

      if (fraction >= top && fraction < top + height) {
        return index;
      }
    }

    return -1;
  }

  // The command whose output the top row shows while its separator is above the view.
  QVariantMap TerminalItem::pinnedBlock() const {
    const auto* current = pane();
    if (current == nullptr || controller_ == nullptr || view_rows_.empty() || !view_rows_.front().exists) {
      return {};
    }

    const auto row = view_rows_.front().row;
    const auto& blocks = current->blocks;
    // The last command whose separator is above the top row, or on it and partly scrolled past.
    ds::Option<std::size_t> found;

    for (std::size_t index = blocks.size(); index-- > 0;) {
      const auto separator = GuiSession::separatorRow(*current, index);
      if (separator < row || (separator == row && shift_ > 0)) {
        found = index;
        break;
      }
    }

    if (!found) {
      return {};
    }

    const auto index = *found;
    const auto& block = blocks[index];
    const auto [output_first, output_end] = GuiSession::blockRows(*current, index);

    // Output no command printed is no command's to pin.
    if (block.state == CommandBlockState::background) {
      return {};
    }

    if (index + 1 == blocks.size() && row >= output_end) {
      return {};
    }

    // The next command's separator pushes this one up as it reaches the top.
    const auto cell = rowHeight();
    qreal push = 0;

    if (index + 1 < blocks.size()) {
      const auto separator = viewFolds().display(GuiSession::separatorRow(*current, index + 1));
      const auto below = ((static_cast<double>(separator) - static_cast<double>(top_row_)) * cell) - shift_;

      push = static_cast<qreal>(std::min(0.0, below - cell));
    }

    const auto selected = controller_->prompt().selectedBlock(pane_id_);

    QVariantMap pinned{
        {u"index"_s, static_cast<int>(index)},
        {u"key"_s, static_cast<qulonglong>(GuiSession::blockKey(*current, index))},
        {u"command"_s, QString::fromUtf8(block.command.data(), static_cast<qsizetype>(block.command.size()))},
        {u"lines"_s, static_cast<int>(block.lines)},
        {u"state"_s, stateName(block.state)},
        {u"status"_s, block.status},
        {u"duration"_s, static_cast<qulonglong>(block.duration_ms)},
        {u"selected"_s, selected == index},
        {u"folded"_s, controller_->session().folded({.pane_id = pane_id_, .index = index})},
        {u"foldable"_s, output_end > output_first},
        {u"rows"_s, static_cast<int>(output_end - output_first)},
        {u"push"_s, push},
        {u"remote"_s, block.nest == CommandBlockNest::inside},
        {u"host"_s, index >= liveSession(*current) ? QString::fromUtf8(current->shell.host.data(), static_cast<qsizetype>(current->shell.host.size())) : QString{}},
        {u"marks"_s, markLetters(*current, index)},
    };

    pinned.insert(blockPlace(block));
    return pinned;
  }

  // What arrived since the view left the live end: rows of output, and how the commands that
  // finished ended. Nothing at the end, which forgets where the view left.
  TerminalItem::Arrivals TerminalItem::arrivalsSince(bool at_end, bool telar) {
    const auto* current = pane();

    if (at_end || current == nullptr) {
      away_rows_.reset();
      away_running_.clear();
      return {};
    }

    const auto& blocks = current->blocks;
    const auto stable_total = current->scrollback_trimmed + current->screen.scroll().total_rows;

    if (!away_rows_) {
      away_rows_ = stable_total;
      away_running_.clear();
      for (std::size_t index = 0; index < blocks.size(); ++index) {
        if (going(blocks[index].state)) {
          away_running_.push(GuiSession::blockKey(*current, index));
        }
      }
    }

    Arrivals arrivals;

    arrivals.rows = static_cast<int>(std::min<std::uint64_t>(stable_total > *away_rows_ ? stable_total - *away_rows_ : 0, std::numeric_limits<int>::max()));
    for (std::size_t index = 0; telar && index < blocks.size(); ++index) {
      const auto key = GuiSession::blockKey(*current, index);
      const bool was_running = std::ranges::find(away_running_, key) != away_running_.end();
      if (!going(blocks[index].state) && (was_running || key >= *away_rows_)) {
        arrivals.finished.push_back(stateName(blocks[index].state));
      }
    }

    return arrivals;
  }

  // The scrollback search's matches: on the rows drawn, the one the cursor is on marked, and
  // as shares of the rows shown for the rail.
  void TerminalItem::markMatches() {
    match_marks_.clear();
    QVariantList rail;
    const auto* current = pane();
    const auto& copy = controller_ == nullptr ? ds::Option<application::terminal::copy_mode::CopyState>{} : controller_->copy().state();
    if (controller_ != nullptr && current != nullptr && copy && copy->pane_id == pane_id_) {
      const auto matches = application::terminal::copy_mode::view(controller_->session()).matches();
      const auto& screen = current->screen;
      const auto total = static_cast<std::uint64_t>(screen.scroll().total_rows);
      const bool mapped = !view_rows_.empty();
      const auto shown = std::max<std::uint64_t>(1, mapped ? current->folds.shownRows(total) : total);
      const auto first = static_cast<std::uint64_t>(screen.cellsOffset());

      for (std::size_t index = 0; index < matches.size(); ++index) {
        const auto& match = matches[index];

        rail.push_back(static_cast<qreal>(mapped ? current->folds.display(match.y) : match.y) / static_cast<qreal>(shown));
        if (const auto row = drawnRowOf(match.y, first)) {
          match_marks_.push({.row = *row, .column = match.x, .length = match.len, .current = index == copy->match_index});
        }
      }
    }

    markFilterMatches();
    if (rail != rail_matches_) {
      rail_matches_ = std::move(rail);
      matchesChanged();
    }
  }

  void TerminalItem::markFilterMatches() {
    const auto* current = pane();
    if (controller_ == nullptr || current == nullptr) {
      return;
    }

    const auto block = application::terminal::filter::block(controller_->session(), pane_id_);
    if (!block) {
      return;
    }

    const auto [first, end] = GuiSession::blockRows(*current, *block);
    const auto& screen = current->screen;
    constexpr std::size_t row_marks = 32;
    ds::Array<application::terminal::filter::Mark, row_marks> marks{};
    auto& session = controller_->sessionMut();
    const auto mark = [&](std::size_t drawn, std::span<const CellValue> cells) {
      const auto count = application::terminal::filter::highlight(session, pane_id_, cells, marks.viewMut());

      for (const auto& found : marks.view().first(count)) {
        match_marks_.push({.row = drawn, .column = found.column, .length = found.length});
      }
    };

    // The rows a mapped view draws come from the screen or the rows kept apart from it.
    if (!view_rows_.empty()) {
      for (std::size_t drawn = 0; drawn < view_rows_.size(); ++drawn) {
        const auto& view = view_rows_[drawn];
        if (!view.exists || view.row < first || view.row >= end) {
          continue;
        }

        if (view.screen_row >= 0 && std::cmp_less(view.screen_row, screen.rows())) {
          mark(drawn, screen.row(static_cast<std::size_t>(view.screen_row)));
        } else if (const auto kept = current->rows.find(current->scrollback_trimmed + view.row)) {
          mark(drawn, kept->cells);
        }
      }

      return;
    }

    const auto offset = static_cast<std::uint64_t>(screen.cellsOffset());

    for (std::size_t row = 0; row < screen.rows(); ++row) {
      if (offset + row >= first && offset + row < end) {
        mark(row, screen.row(row));
      }
    }
  }

  // Where row `row`, counted from the top of the scrollback, is drawn: among the view's rows, or
  // from the screen's first row `first` while the view draws the screen's own.
  ds::Option<std::size_t> TerminalItem::drawnRowOf(std::uint64_t row, std::uint64_t first) const {
    if (!view_rows_.empty()) {
      const auto rows = view_rows_.view();
      const auto found = std::ranges::find_if(rows, [row](const ViewRow& view) {
        return view.exists && view.row == row;
      });

      return found == rows.end() ? ds::none : ds::Option{static_cast<std::size_t>(found - rows.begin())};
    }

    const auto* current = pane();
    if (current == nullptr || row < first || row >= first + current->screen.rows()) {
      return ds::none;
    }

    return static_cast<std::size_t>(row - first);
  }

}
