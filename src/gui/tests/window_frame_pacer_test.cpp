#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif
#include <QCoreApplication>
#include <QEvent>
#include <QObject>
#include <QWindow>
#include <QtCore/qtmetamacros.h>
#include <QtTest/qtestcase.h>
#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <stdexcept>

import telar.gui.features.window;
import telar.base.ds;
import telar.gui.ui.kit.timing;
import telar.gui.tests.gui_wait;
import telar.gui.foundation.core;
import telar.gui.qt;

namespace {

  using telar::gui::features::window::FramePacer;
  using telar::gui::qt::WindowFramePacer;
  using telar::gui::test::waitForGuiCondition;

  constexpr int wait_ms = 2000;
  constexpr std::uint64_t started_ns = FramePacer::nanoseconds_per_second;
  constexpr std::uint64_t next_input_ns = started_ns + 1;
  constexpr std::uint64_t idle_input_ns = started_ns + (2 * FramePacer::maximum_interval_ns);

  struct ControlledClock {
    static inline std::uint64_t now_ns = started_ns;

    static std::uint64_t nowNanoseconds() noexcept {
      return now_ns;
    }
  };

  class ControlledWindow final : public QObject {
  public:
    [[nodiscard]] bool isVisible() const noexcept {
      return visible_;
    }

    [[nodiscard]] bool isExposed() const noexcept {
      return visible_;
    }

    [[nodiscard]] QWindow::Visibility visibility() const noexcept {
      return visible_ ? QWindow::Windowed : QWindow::Hidden;
    }

    [[nodiscard]] int received() const noexcept {
      return received_;
    }

    void hide() noexcept {
      visible_ = false;
    }

    void request() {
      QEvent event{QEvent::UpdateRequest};

      QCoreApplication::sendEvent(this, &event);
    }

    bool event(QEvent* event) override {
      if (event->type() == QEvent::UpdateRequest) {
        ++received_;

        return true;
      }

      return QObject::event(event);
    }

  private:
    bool visible_ = true;
    int received_ = 0;
  };

  using TestFramePacer = WindowFramePacer<ControlledClock, ControlledWindow>;

  class FrameFixture final : public QObject {
  public:
    FrameFixture() {
      pacing_.emplace(window_);
      pacing_.getMut().configure(FramePacer::default_interval_ns, telar::gui::Configuration::minimum_fps);
      pacing_.getMut().record(panes_, ControlledClock::now_ns);
      window_.installEventFilter(this);
    }

    void request() {
      window_.request();
    }

    void hide() {
      window_.hide();
    }

    TestFramePacer& framePacer() {
      if (!pacing_) {
        throw std::logic_error{"The frame pacer has already been released"};
      }

      return pacing_.getMut();
    }

    FramePacer::Pane& pane() noexcept {
      return panes_.atMut(0);
    }

    [[nodiscard]] std::span<const FramePacer::Pane> panes() const noexcept {
      return panes_;
    }

    [[nodiscard]] int admitted() const noexcept {
      return window_.received();
    }

    void releasePacer() {
      pacing_.reset();
    }

    bool eventFilter(QObject* watched, QEvent* event) override {
      if (event->type() != QEvent::UpdateRequest) {
        return QObject::eventFilter(watched, event);
      }

      if (pacing_) {
        if (pacing_.getMut().defer(panes_)) {
          return true;
        }

        pacing_.getMut().record(panes_, ControlledClock::now_ns);
      }

      return false;
    }

  private:
    ControlledWindow window_;
    telar::ds::Option<TestFramePacer> pacing_;
    telar::ds::Array<FramePacer::Pane, 1> panes_{FramePacer::Pane{.pane_id = 1, .frame_id = 1, .attached = true, .attachment_generation = 1}};
  };

  class [[qt::object]] WindowFramePacerTest final : public QObject {
  public:
    static const QMetaObject staticMetaObject;
    const QMetaObject* metaObject() const override;
    void* qt_metacast(const char* name) override;
    int qt_metacall(QMetaObject::Call call, int id, void** args) override;
    static void qt_static_metacall(QObject* object, QMetaObject::Call call, int id, void** args);

  private:
  private:
    [[qt::slot]] static void init() {
      ControlledClock::now_ns = started_ns;
    }

    [[qt::slot]] static void pendingFrameArrivesWithoutAnotherUpdate() {
      FrameFixture window;

      window.request();
      QVERIFY(window.framePacer().pending());
      QCOMPARE(window.admitted(), 0);

      ControlledClock::now_ns += FramePacer::maximum_interval_ns;
      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
      QVERIFY(!window.framePacer().pending());
    }

    [[qt::slot]] static void visiblePaneOutputUsesItsInputGrace() {
      FrameFixture window;

      window.request();
      ControlledClock::now_ns = next_input_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      ++window.pane().frame_id;
      window.framePacer().reconsider(window.panes());

      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
      QCOMPARE(ControlledClock::now_ns, next_input_ns);
      QVERIFY(!window.framePacer().pending());
    }

    [[qt::slot]] static void outputRequestsAFrameBeforeThePlatformUpdate() {
      FrameFixture window;

      ControlledClock::now_ns = idle_input_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      ++window.pane().frame_id;
      window.framePacer().requestInputFrame(window.pane());
      window.framePacer().requestInputFrame(window.pane());
      QCOMPARE(window.admitted(), 0);

      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
      QVERIFY(!window.framePacer().pending());

      constexpr int observation_ms = 50;

      QVERIFY(!waitForGuiCondition([&] {
        return window.admitted() != 1;
      },
          observation_ms));
    }

    [[qt::slot]] static void inputDuringContinuousRenderingKeepsPlatformDelivery() {
      FrameFixture window;

      ControlledClock::now_ns = next_input_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      ++window.pane().frame_id;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());
      QCOMPARE(window.admitted(), 0);

      window.request();
      QCOMPARE(window.admitted(), 1);
    }

    [[qt::slot]] static void localInputAdvancesOnlyAfterIdle() {
      FrameFixture window;

      ControlledClock::now_ns = next_input_ns;
      window.framePacer().requestInputFrame(telar::ds::none);
      QVERIFY(!window.framePacer().pending());

      ControlledClock::now_ns = idle_input_ns;
      window.framePacer().requestInputFrame(telar::ds::none);
      window.framePacer().requestInputFrame(telar::ds::none);
      QVERIFY(window.framePacer().pending());
      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));

      window.framePacer().requestInputFrame(telar::ds::none);
      QVERIFY(!window.framePacer().pending());
    }

    [[qt::slot]] static void graphicsOnlyInputRequestsOneFrameAfterIdle() {
      FrameFixture window;

      ControlledClock::now_ns = idle_input_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      ++window.pane().graphics_revision;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(window.framePacer().pending());
      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));

      ControlledClock::now_ns += 2 * FramePacer::maximum_interval_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());
      QCOMPARE(window.admitted(), 1);
    }

    [[qt::slot]] static void graphicsGraceRequiresFreshAttachedOutputAndDoesNotRefreshItsDeadline() {
      FramePacer pacing;
      FramePacer::Pane pane{.pane_id = 1, .frame_id = 4, .attached = true, .attachment_generation = 2, .graphics_revision = 3};

      pacing.noteInput(pane, started_ns);
      QVERIFY(!pacing.canAdvanceInput(pane, next_input_ns));
      ++pane.graphics_revision;
      QVERIFY(pacing.canAdvanceInput(pane, next_input_ns));

      auto stale = pane;

      --stale.frame_id;
      QVERIFY(!pacing.canAdvanceInput(stale, next_input_ns));
      stale = pane;
      stale.graphics_revision -= 2;
      ++stale.frame_id;
      QVERIFY(!pacing.canAdvanceInput(stale, next_input_ns));
      pacing.noteInput(stale, next_input_ns);
      QVERIFY(!pacing.canAdvanceInput(pane, started_ns + FramePacer::input_grace_ns));

      auto detached = pane;

      detached.attached = false;
      QVERIFY(!pacing.canAdvanceInput(detached, next_input_ns));
      ++pane.attachment_generation;
      QVERIFY(!pacing.canAdvanceInput(pane, next_input_ns));
    }

    [[qt::slot]] static void graphicsGraceConsumesTheExistingFrameBudget() {
      FramePacer pacing;

      pacing.configure(FramePacer::maximum_interval_ns, telar::ds::none);
      telar::ds::Array panes{FramePacer::Pane{.pane_id = 1, .frame_id = 1, .attached = true, .attachment_generation = 1}};

      pacing.record(panes, started_ns);
      pacing.noteInput(panes.front(), next_input_ns);
      for (std::uint32_t index = 0; index < FramePacer::input_frame_budget; ++index) {
        ++panes.atMut(0).graphics_revision;
        QVERIFY(!pacing.waitUntil(panes, next_input_ns));
        pacing.record(panes, next_input_ns);
        QVERIFY(pacing.waitUntil(panes, next_input_ns));
      }

      ++panes.atMut(0).graphics_revision;
      QVERIFY(pacing.waitUntil(panes, next_input_ns));
    }

    [[qt::slot]] static void earlyInputDeliveryRequiresTwoIdleIntervals() {
      FrameFixture window;

      ControlledClock::now_ns = idle_input_ns - 1;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      ++window.pane().frame_id;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());

      ++ControlledClock::now_ns;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
      QVERIFY(!window.framePacer().pending());
    }

    [[qt::slot]] static void backgroundOutputDoesNotAdvancePlatformDelivery() {
      FrameFixture window;

      ++window.pane().frame_id;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());

      ControlledClock::now_ns += FramePacer::maximum_interval_ns;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());
      QCOMPARE(window.admitted(), 0);

      window.request();
      QCOMPARE(window.admitted(), 1);
    }

    [[qt::slot]] static void onlyANewFrameFromTheInputAttachmentCanAdvanceDelivery() {
      FrameFixture window;

      ControlledClock::now_ns = idle_input_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());

      auto other = window.pane();

      ++other.pane_id;
      ++other.frame_id;
      window.framePacer().requestInputFrame(other);
      QVERIFY(!window.framePacer().pending());

      other = window.pane();
      ++other.attachment_generation;
      ++other.frame_id;
      window.framePacer().requestInputFrame(other);
      QVERIFY(!window.framePacer().pending());

      other = window.pane();
      ++other.frame_id;
      other.attached = false;
      window.framePacer().requestInputFrame(other);
      QVERIFY(!window.framePacer().pending());

      ++window.pane().frame_id;
      ControlledClock::now_ns += FramePacer::input_grace_ns;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());
      QCOMPARE(window.admitted(), 0);
    }

    [[qt::slot]] static void hidingBeforeOutputDeliveryCancelsTheRequest() {
      FrameFixture window;

      ControlledClock::now_ns = idle_input_ns;
      window.framePacer().noteInput(window.pane(), ControlledClock::now_ns);
      ++window.pane().frame_id;
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(window.framePacer().pending());
      window.hide();

      QVERIFY(waitForGuiCondition([&] {
        return !window.framePacer().pending();
      },
          wait_ms));
      QCOMPARE(window.admitted(), 0);
      window.framePacer().requestInputFrame(window.pane());
      QVERIFY(!window.framePacer().pending());
    }

    [[qt::slot]] static void anotherPaneCannotReleaseThePendingFrame() {
      FrameFixture window;

      window.request();
      ControlledClock::now_ns = next_input_ns;
      auto other = window.pane();

      ++other.pane_id;
      window.framePacer().noteInput(other, ControlledClock::now_ns);
      ++window.pane().frame_id;
      window.framePacer().reconsider(window.panes());

      constexpr int observation_ms = 50;

      QVERIFY(!waitForGuiCondition([&] {
        return window.admitted() != 0;
      },
          observation_ms));
      QVERIFY(window.framePacer().pending());
      ControlledClock::now_ns += FramePacer::maximum_interval_ns;
      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
    }

    [[qt::slot]] static void fasterCadenceReconsidersTheExistingRequest() {
      FrameFixture window;

      window.request();
      ControlledClock::now_ns += FramePacer::minimum_interval_ns;
      window.framePacer().configure(FramePacer::minimum_interval_ns, telar::gui::Configuration::maximum_fps);

      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
      QVERIFY(!window.framePacer().pending());
    }

    [[qt::slot]] static void hidingCancelsTheDeferredRequest() {
      FrameFixture window;

      window.request();
      window.hide();
      window.request();
      QVERIFY(!window.framePacer().pending());
      const auto admitted = window.admitted();

      ControlledClock::now_ns += FramePacer::maximum_interval_ns;
      constexpr int observation_ms = 50;

      QVERIFY(!waitForGuiCondition([&] {
        return window.admitted() != admitted;
      },
          observation_ms));
    }

    [[qt::slot]] static void destroyingTheAdapterReturnsTheHeldRequest() {
      FrameFixture window;

      window.request();
      QVERIFY(window.framePacer().pending());
      window.releasePacer();

      QVERIFY(waitForGuiCondition([&] {
        return window.admitted() == 1;
      },
          wait_ms));
    }

    [[qt::slot]] static void destroyingTheWindowCancelsThePendingTimer() {
      auto window = std::make_unique<ControlledWindow>();
      TestFramePacer pacing{*window};
      const telar::ds::Array panes{FramePacer::Pane{.pane_id = 1, .frame_id = 1, .attached = true, .attachment_generation = 1}};

      pacing.record(panes, ControlledClock::now_ns);
      QVERIFY(pacing.defer(panes));
      window.reset();
      QVERIFY(!pacing.pending());
    }
  };

}

int main(int argc, char** argv) {
  const QCoreApplication application{argc, argv};
  WindowFramePacerTest test;

  return QTest::qExec(&test, argc, argv);
}

#ifndef TELAR_MOC_RUN
#include "window_frame_pacer_test.moc"
#endif
