module;
#include <QAbstractItemModelTester>
#include <QtTest/QSignalSpy>
#include <QtTest/QTest>

export module telar.gui.qt.testing;

export {
  using ::QAbstractItemModelTester;
  using ::QSignalSpy;
  // A data row of QTest::newRow takes its columns with QTestData's operator<<.
  using ::operator<<;

  // What the macros of qtest_macros.hpp expand to.
  namespace QtPrivate {
    using ::QtPrivate::asString;
  }

  namespace Qt {
    using ::Qt::AA_Use96Dpi;
  }

  namespace QTest {
    using ::QTest::addColumn;
    using ::QTest::Click;
    using ::QTest::currentTestFailed;
    using ::QTest::currentTestFunction;
    using ::QTest::currentTestResolved;
    using ::QTest::defaultTryTimeout;
    using ::QTest::failOnWarning;
    using ::QTest::KeyAction;
    using ::QTest::newRow;
    using ::QTest::Press;
    using ::QTest::qCaught;
    using ::QTest::qCompare;
    using ::QTest::qData;
    using ::QTest::qExec;
    using ::QTest::qFail;
    using ::QTest::qFindTestData;
    using ::QTest::qSkip;
    using ::QTest::qVerify;
    using ::QTest::qWait;
    using ::QTest::qWaitFor;
    using ::QTest::qWaitForWindowActive;
    using ::QTest::qWaitForWindowExposed;
    using ::QTest::Release;
    using ::QTest::runningTest;
    using ::QTest::setMainSourcePath;
    using ::QTest::Shortcut;

    namespace Internal {
      using ::QTest::Internal::callInitMain;
      using ::QTest::Internal::formatTryTimeoutDebugMessage;
      using ::QTest::Internal::maybeThrowOnFail;
      using ::QTest::Internal::maybeThrowOnSkip;
    }
  }
}

export namespace telar::qt::test {

  void keyClick(QWindow* window, Qt::Key key, Qt::KeyboardModifiers modifier = Qt::NoModifier, int delay = -1);
  void keyClick(QWindow* window, char key, Qt::KeyboardModifiers modifier = Qt::NoModifier, int delay = -1);
  void keyPress(QWindow* window, Qt::Key key, Qt::KeyboardModifiers modifier = Qt::NoModifier, int delay = -1);
  void keyRelease(QWindow* window, Qt::Key key, Qt::KeyboardModifiers modifier = Qt::NoModifier, int delay = -1);
  void mouseClick(QWindow* window, Qt::MouseButton button, Qt::KeyboardModifiers state = Qt::NoModifier, QPoint pos = QPoint(), int delay = -1);
  void mousePress(QWindow* window, Qt::MouseButton button, Qt::KeyboardModifiers state = Qt::NoModifier, QPoint pos = QPoint(), int delay = -1);
  void mouseRelease(QWindow* window, Qt::MouseButton button, Qt::KeyboardModifiers state = Qt::NoModifier, QPoint pos = QPoint(), int delay = -1);
  void mouseMove(QWindow* window, QPoint pos = QPoint(), int delay = -1);
  void mouseDClick(QWindow* window, Qt::MouseButton button, Qt::KeyboardModifiers state = Qt::NoModifier, QPoint pos = QPoint(), int delay = -1);

}
