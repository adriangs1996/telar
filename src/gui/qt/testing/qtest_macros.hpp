// The Qt macros a test uses, without one Qt header: a test that imports telar.gui.qt and
// telar.gui.qt.testing includes this file, not <QtTest/QTest>, whose text costs every test and its
// telar-moc run a second of parsing. Every name a macro expands to is exported by those two
// modules. The definitions copy Qt 6's qtestcase.h, qtest.h and qstring.h, built with exceptions.
#pragma once

#define QTEST_FAIL_ACTION \
  do { \
    QTest::Internal::maybeThrowOnFail(); \
    return; \
  } while (false)

#define QTEST_SKIP_ACTION \
  do { \
    QTest::Internal::maybeThrowOnSkip(); \
    return; \
  } while (false)

#define qPrintable(string) QtPrivate::asString(string).toLocal8Bit().constData()

// Qt's own expansion calls an internal function no module can export; operator""_s builds the same
// QString over the literal's static data.
#define QByteArrayLiteral(str) (::Qt::StringLiterals::operator""_ba(str, sizeof(str) - 1))
#define QStringLiteral(str) (::Qt::StringLiterals::operator""_s(u"" str, sizeof(u"" str) / sizeof(char16_t) - 1))

#define SIGNAL(a) "2" #a
#define Q_ARG(Type, data) QtPrivate::Invoke::argument<Type>(#Type, data)
#define qInfo telar::qt::info
#define qFatal telar::qt::fatal

#define QVERIFY(statement) \
  do { \
    if (!QTest::qVerify(static_cast<bool>(statement), #statement, "", __FILE__, __LINE__)) \
      QTEST_FAIL_ACTION; \
  } while (false)

#define QFAIL(message) \
  do { \
    QTest::qFail(static_cast<const char*>(message), __FILE__, __LINE__); \
    QTEST_FAIL_ACTION; \
  } while (false)

#define QVERIFY2(statement, description) \
  do { \
    if (statement) { \
      if (!QTest::qVerify(true, #statement, static_cast<const char*>(description), __FILE__, __LINE__)) \
        QTEST_FAIL_ACTION; \
    } else { \
      if (!QTest::qVerify(false, #statement, static_cast<const char*>(description), __FILE__, __LINE__)) \
        QTEST_FAIL_ACTION; \
    } \
  } while (false)

#define QCOMPARE(actual, expected) \
  do { \
    if (!QTest::qCompare(actual, expected, #actual, #expected, __FILE__, __LINE__)) \
      QTEST_FAIL_ACTION; \
  } while (false)

#define QVERIFY_THROWS_EXCEPTION(exceptiontype, ...) \
  do { \
    bool qverify_throws_exception_did_not_throw = false; \
    try { \
      __VA_ARGS__; \
      QTest::qFail("Expected exception of type " #exceptiontype " to be thrown" \
                   " but no exception caught", \
          __FILE__, __LINE__); \
      qverify_throws_exception_did_not_throw = true; \
    } catch (const exceptiontype&) { \
    } catch (...) { \
      QTest::qCaught(#exceptiontype, __FILE__, __LINE__); \
      QTEST_FAIL_ACTION; \
    } \
    if (qverify_throws_exception_did_not_throw) \
      QTEST_FAIL_ACTION; \
  } while (false)

// Not wrapped in do-while: qt_test_i is read after the loop.
#define QTRY_LOOP_IMPL(expr, timeoutValue, step) \
  if (!(expr)) { \
    QTest::qWait(0); \
  } \
  std::chrono::milliseconds timeoutValueMs(timeoutValue); \
  std::chrono::milliseconds stepMs(step); \
  auto qt_test_i = std::chrono::milliseconds(0); \
  for (; qt_test_i < timeoutValueMs && !(QTest::runningTest() && QTest::currentTestResolved()) && !(expr); \
       qt_test_i += stepMs) { \
    QTest::qWait(stepMs); \
  }

#define QTRY_TIMEOUT_DEBUG_IMPL(expr, timeoutValue, step) \
  if (!(QTest::runningTest() && QTest::currentTestResolved()) && !(expr)) { \
    QTRY_LOOP_IMPL(expr, 2 * (timeoutValue), step) \
    if ((expr)) { \
      QFAIL(qPrintable(QTest::Internal::formatTryTimeoutDebugMessage( \
          u8"" #expr, timeoutValue, timeoutValue + qt_test_i))); \
    } \
  }

#define QTRY_IMPL(expr, timeoutAsGiven) \
  const auto qt_test_timeoutAsMs = [&] { \
    using namespace std::chrono_literals; \
    return std::chrono::milliseconds{timeoutAsGiven}; \
  }(); \
  const auto qt_test_step = qt_test_timeoutAsMs < std::chrono::milliseconds(350) \
      ? qt_test_timeoutAsMs / 7 + std::chrono::milliseconds(1) \
      : std::chrono::milliseconds(50); \
  { QTRY_LOOP_IMPL(expr, qt_test_timeoutAsMs, qt_test_step) } \
  QTRY_TIMEOUT_DEBUG_IMPL(expr, qt_test_timeoutAsMs, qt_test_step)

#define QTRY_VERIFY_WITH_TIMEOUT(expr, timeout) \
  do { \
    QTRY_IMPL(expr, timeout) \
    QVERIFY(expr); \
  } while (false)

#define QTRY_VERIFY(expr) QTRY_VERIFY_WITH_TIMEOUT(expr, QTest::defaultTryTimeout.load(std::memory_order_relaxed))

#define QTRY_VERIFY2_WITH_TIMEOUT(expr, messageExpression, timeout) \
  do { \
    QTRY_IMPL(expr, timeout) \
    QVERIFY2(expr, messageExpression); \
  } while (false)

#define QTRY_VERIFY2(expr, messageExpression) \
  QTRY_VERIFY2_WITH_TIMEOUT(expr, messageExpression, QTest::defaultTryTimeout.load(std::memory_order_relaxed))

#define QTRY_COMPARE_WITH_TIMEOUT(expr, expected, timeout) \
  do { \
    QTRY_IMPL((expr) == (expected), timeout) \
    QCOMPARE(expr, expected); \
  } while (false)

#define QTRY_COMPARE(expr, expected) \
  QTRY_COMPARE_WITH_TIMEOUT(expr, expected, QTest::defaultTryTimeout.load(std::memory_order_relaxed))

#define QSKIP(statement, ...) \
  do { \
    QTest::qSkip(static_cast<const char*>(statement), __FILE__, __LINE__); \
    QTEST_SKIP_ACTION; \
  } while (false)

#define QFETCH(Type, name) \
  Type name = *static_cast<Type*>(QTest::qData(#name, ::qMetaTypeId<typename std::remove_cv<Type>::type>()))

#ifdef QT_TESTCASE_BUILDDIR
#define QTEST_SET_MAIN_SOURCE_PATH QTest::setMainSourcePath(__FILE__, QT_TESTCASE_BUILDDIR);
#define QFINDTESTDATA(basepath) QTest::qFindTestData(basepath, __FILE__, __LINE__, QT_TESTCASE_BUILDDIR, QT_TESTCASE_SOURCEDIR)
#else
#define QTEST_SET_MAIN_SOURCE_PATH QTest::setMainSourcePath(__FILE__);
#define QFINDTESTDATA(basepath) QTest::qFindTestData(basepath, __FILE__, __LINE__)
#endif

#define QTEST_MAIN_WRAPPER(TestObject, Application) \
  int main(int argc, char* argv[]) { \
    QTest::Internal::callInitMain<TestObject>(); \
    Application app(argc, argv); \
    app.setAttribute(Qt::AA_Use96Dpi, true); \
    TestObject tc; \
    QTEST_SET_MAIN_SOURCE_PATH \
    return QTest::qExec(&tc, argc, argv); \
  }

#define QTEST_MAIN(TestObject) QTEST_MAIN_WRAPPER(TestObject, QGuiApplication)
#define QTEST_GUILESS_MAIN(TestObject) QTEST_MAIN_WRAPPER(TestObject, QCoreApplication)
