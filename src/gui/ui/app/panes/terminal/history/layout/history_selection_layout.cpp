module telar.gui.ui.app.panes.terminal.history.layout;

import std;
import telar.gui.qt;
import telar.gui.ui.kit.scene;
import telar.gui.application;
import telar.base.ds;

namespace telar::gui::qt {
  using Qt::StringLiterals::operator""_s;

  HistorySelectionLayout::HistorySelectionLayout(QQuickItem* parent)
      : QQuickItem(parent) {
    bindClock();
  }

  HistorySelectionLayout::~HistorySelectionLayout() {
    QObject::disconnect(frame_connection_);
    if (!clock_.isNull()) {
      clock_->detach(*this);
    }
  }

  QVariantMap HistorySelectionLayout::selection() const {
    return selection_;
  }

  qreal HistorySelectionLayout::selectedOpen() const noexcept {
    return static_cast<qreal>(expansion_.open);
  }

  int HistorySelectionLayout::leavingIndex() const noexcept {
    return expansion_.leaving ? static_cast<int>(expansion_.leaving->index) : -1;
  }

  QString HistorySelectionLayout::leavingKey() const {
    return leaving_key_;
  }

  qreal HistorySelectionLayout::leavingOpen() const noexcept {
    return static_cast<qreal>(expansion_.leaving_open);
  }

  void HistorySelectionLayout::setSelection(const QVariantMap& selection) {
    if (selection_ == selection) {
      return;
    }

    selection_ = selection;
    generation_.reset();
    selected_.reset();
    bool generation_valid = false;
    bool id_valid = false;
    const auto generation = selection.value(u"generation"_s).toString().toULongLong(&generation_valid);
    const auto id = selection.value(u"id"_s).toString().toULongLong(&id_valid);
    const auto index = selection.value(u"index"_s, -1).toInt();
    if (selection.value(u"active"_s).toBool() && generation_valid && id_valid && index >= 0) {
      generation_ = generation;
      selected_ = application::history::HistoryPosition{.index = static_cast<std::size_t>(index), .id = id};
    }

    dirty_ = true;
    synchronize();
    selectionChanged();
  }

  bool HistorySelectionLayout::eligible() const noexcept {
    return isVisible();
  }

  ds::Option<std::uint64_t> HistorySelectionLayout::deadline([[maybe_unused]] std::uint64_t now_ns) const noexcept {
    return frame_requested_ ? ds::none : next_sample_ns_;
  }

  // Queue a frame without advancing the transition: its initial zero-open sample
  // must reach layout and target registration before a later frame expands it.
  void HistorySelectionLayout::sample(std::uint64_t now_ns) {
    if (!frame_requested_ && (dirty_ || (next_sample_ns_ && now_ns >= *next_sample_ns_))) {
      frame_requested_ = true;
      if (auto* view = window()) {
        view->update();
      }
    }
  }

  void HistorySelectionLayout::prepareFrame() {
    if (clock_.isNull() || !eligible() || (!dirty_ && !frame_requested_ && !next_sample_ns_)) {
      return;
    }

    const auto timestamp = clock_->now();
    const auto expansion = motion_.sample(generation_, selected_, timestamp);
    const bool changed = std::not_equal_to<>{}(expansion_.open, expansion.open) || expansion_.leaving != expansion.leaving || std::not_equal_to<>{}(expansion_.leaving_open, expansion.leaving_open);

    expansion_ = expansion;
    leaving_key_ = expansion.leaving ? QString::number(expansion.leaving->id) : QString{};
    next_sample_ns_ = motion_.deadline(timestamp, clock_->frameInterval());
    dirty_ = false;
    frame_requested_ = false;
    clock_->requestSynchronization();
    if (changed) {
      frameChanged();
    }
  }

  void HistorySelectionLayout::synchronize() {
    if (!clock_.isNull()) {
      clock_->requestSynchronization();
    }
  }

  void HistorySelectionLayout::bindClock() {
    QObject::disconnect(frame_connection_);
    if (!clock_.isNull()) {
      clock_->detach(*this);
    }

    auto* const scene_window = window();

    clock_ = scene_window == nullptr ? nullptr : &WindowAnimationClock::forWindow(*scene_window);
    if (!clock_.isNull()) {
      clock_->attach(*this);
      frame_connection_ = connect(scene_window, &QQuickWindow::afterAnimating, this, &HistorySelectionLayout::prepareFrame);
    }

    dirty_ = true;
    synchronize();
  }

  void HistorySelectionLayout::itemChange(ItemChange change, const ItemChangeData& data) {
    QQuickItem::itemChange(change, data);
    if (change == ItemSceneChange) {
      bindClock();
    } else if (change == ItemVisibleHasChanged) {
      if (!isVisible()) {
        motion_ = {};
        next_sample_ns_.reset();
        frame_requested_ = false;
      }

      dirty_ = true;
      synchronize();
    }
  }

}
