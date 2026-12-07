#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif
#include "qtest_macros.hpp"
#include "platform/window.hpp"
#include "platform/window_activation.hpp"
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <ghostty/vt/unicode.h>

import telar.gui.tests.json_fixture;
import telar.gui.foundation.core;
import telar.gui.foundation.terminal;
import telar.gui.application;
import telar.gui.features.components;
import telar.gui.features.terminal.graphics;
import telar.gui.features.workbench;
import telar.base.text.json;
import telar.base.text.utf8;
import telar.plugins;
import telar.gui.features.notifications;
import telar.wire.history;
import telar.gui.features.window;
import telar.base.ds;
import telar.wire.vocabulary;
import telar.wire.clients;
import telar.wire.runtime;
import telar.base.memory.allocators;
import telar.gui.ui.app;
import telar.gui.ui.app.chrome.mode_bar;
import telar.gui.ui.app.overlays.notifications;
import telar.gui.ui.app.panes.nvim;
import telar.gui.ui.app.panes;
import telar.gui.ui.app.panes.terminal;
import telar.gui.ui.design.controls;
import telar.gui.ui.kit.fonts;
import telar.gui.ui.kit.input;
import telar.gui.ui.kit.machines;
import telar.gui.ui.kit.models;
import telar.gui.ui.kit.scene;
import telar.gui.tests.agent_report_fixture;
import telar.gui.tests.appearance_fixture;
import telar.gui.tests.clipboard_fixture;
import telar.gui.tests.frame_fixture;
import telar.gui.tests.frame_pacing_fixture;
import telar.gui.tests.gui_wait;
import telar.gui.tests.history_card_wait_trace;
import telar.gui.tests.history_presentation_fixture;
import telar.gui.tests.qml_fixture;
import telar.gui.tests.screen_fixture;
import telar.gui.tests.terminal_cursor_fixture;
import telar.gui.foundation.actions;
import telar.gui.foundation.system;
import telar.gui.foundation.text;
import telar.gui.qt;
import telar.gui.ui.app.chrome.components;
import telar.gui.ui.app.overlays.machine_wizard;
import telar.gui.ui.app.panes.attachments;
import telar.gui.ui.app.panes.terminal.history;
import telar.gui.ui.kit.store;
import std;
import telar.gui.qt.testing;

namespace telar::gui::test {

  struct ComponentActions {
    struct Action {
      BindingAction action;
      NamedActionDescription destination;
      std::shared_ptr<const qt::ComponentSlotState::Panel> rendered;
    };

    [[nodiscard]] static ds::Option<Action> retain(const qt::ApplicationController& application) {
      const auto& rendered = application.components_.surfaces_.panel.panel;
      if (!rendered || rendered->content.nodes().empty()) {
        return ds::none;
      }

      const auto& content = rendered->content;
      const auto action = content.action(content.nodes().front());
      if (!action) {
        return ds::none;
      }

      const auto destination = application.configuration_source_.namedAction(*action, &rendered->actions);

      return destination ? ds::Option{Action{.action = *action, .destination = *destination, .rendered = rendered}} : ds::none;
    }

    static bool run(qt::ApplicationController& application, const Action& action) {
      return application.commands()->runBinding(action.action, &action.rendered->actions);
    }

    [[nodiscard]] static bool luaIdle(const qt::ApplicationController& application) {
      return application.configuration_source_.luaIdle();
    }

    [[nodiscard]] static bool pluginIdle(const qt::ApplicationController& application) {
      return application.plugins_.idle();
    }
  };

}

namespace {

  using telar::gui::test::requiredJsonField;
  using telar::gui::test::screenGrid;
  using telar::gui::test::screenText;
  using telar::gui::test::ScreenTextLayout;

  using namespace telar::gui;

  using namespace telar::gui::features::notifications;

  using namespace telar::gui::features::window;

  using namespace telar::gui::features::terminal::graphics;
  using namespace telar::gui::qt;

  bool visibleWindowText(const QString& text) {
    for (const auto* candidate : QGuiApplication::allWindows()) {
      const auto* window = qobject_cast<const QQuickWindow*>(candidate);
      if (window == nullptr || !window->isVisible()) {
        continue;
      }

      for (const auto* item : test::visualItems(*window->contentItem(), QString{})) {
        if (item->isVisible() && item->property("text").toString() == text) {
          return true;
        }
      }
    }

    return false;
  }

  QQuickItem* historyCardHint(const QQuickWindow& window, int selected, const QString& action) {
    for (auto* row : test::visualItems(*window.contentItem(), QStringLiteral("historyResult"))) {
      if (row->property("index").toInt() != selected) {
        continue;
      }

      for (auto* hint : test::visualItems(*row, QStringLiteral("historyHint"))) {
        const auto* card = hint->parentItem();

        while (card != nullptr && card->objectName() != QStringLiteral("historyRow")) {
          card = card->parentItem();
        }

        if (card != nullptr && card->property("open").toReal() == 1 && hint->isVisible() && hint->property("label").toMap().value(QStringLiteral("action")).toString() == action) {
          return hint;
        }
      }
    }

    return nullptr;
  }

  QQuickItem* historyFooterHint(const QQuickWindow& window, const QString& action) {
    auto* footer = window.findChild<QQuickItem*>(QStringLiteral("historyFooter"));
    if (footer == nullptr) {
      return nullptr;
    }

    for (auto* hint : test::visualItems(*footer, QStringLiteral("historyHint"))) {
      if (hint->isVisible() && hint->property("label").toMap().value(QStringLiteral("action")).toString() == action) {
        return hint;
      }
    }

    return nullptr;
  }

  constexpr int runtime_wait_ms = 10'000;
  constexpr int frame_settle_ms = 100;
  constexpr int chrome_font_pixels = 13;
  constexpr qreal divider_drag_pixels = 60;
  constexpr std::size_t response_capacity = 4096;

  struct TabRestorePoint {
    int count = 0;
    std::uint64_t pane_id = 0;
  };

  // A mouse button pressed over a history card, and where it is to be released.
  struct HeldCardPress {
    Qt::MouseButton button = Qt::LeftButton;
    QPoint position;
    bool held = false;
  };

  enum class ChildMouseEncoding : std::uint8_t {
    sgr,
    legacy,
  };

  enum class TerminalSuppression : std::uint8_t {
    hidden,
    no_contents,
  };

  constexpr auto binding_configuration = R"(
return {api_version = 2, client = {
  prefix = 'ctrl+a', input = {sequence_timeout_ms = 20},
  keybindings = {
    telar.bind({'s'}, function(context) return require('helper')(context) end),
    telar.bind_global({'g', 'g'}, telar.action.toggle_workspace_list()),
    telar.bind_expr_global({'alt+p'}, function()
      return telar.input.paste("printf 'GUI_BINDING_PASTE\\n'")
    end),
    telar.bind_expr_global({'alt+k'}, function()
      return telar.input.keys({'G','U','I','_','B','I','N','D','I','N','G','_','K','E','Y','S'})
    end),
    telar.bind_expr_global({'alt+v'}, function() return telar.input.consume() end)
  }
}}
)";

  QString modeTitle(const NativeModeLayout& mode) {
    return mode.title();
  }

  void writeTestFile(const QString& path, const char* source) {
    QFile file{path};
    if (!file.open(QIODevice::WriteOnly | QIODevice::Truncate) || file.write(source) < 0) {
      throw std::runtime_error{"Cannot write GUI integration fixture"};
    }
  }

  // The command a history submission test imports; it prints GUI_HISTORY_RENDER_DONE_<tag> when run.
  QString renderedHistoryCommand(const QString& tag) {
    return QStringLiteral("printf 'GUI_HISTORY_RENDER_%s_%1\\n' DONE").arg(tag);
  }

  // A file's bytes, or none while nothing has written it yet.
  QByteArray readTestFile(const QString& path) {
    QFile file{path};

    return file.open(QIODevice::ReadOnly) ? file.readAll() : QByteArray{};
  }

  telar::ds::Option<std::uint32_t> logicalRowStart(const Screen<telar::Memory>& screen, std::size_t requested_line) {
    const auto grid = screenGrid(screen);
    std::size_t line = 0;

    for (std::uint32_t row = 0; row < screen.rows(); ++row) {
      if (line == requested_line) {
        return row;
      }

      const auto end = (static_cast<std::size_t>(row) + 1) * screen.columns();
      if (end == 0 || !grid.next(end - 1)) {
        ++line;
      }
    }

    return telar::ds::none;
  }

  QString shellLiteral(QString text) {
    text.replace(QLatin1Char('\''), QLatin1StringView("'\\''"));

    return QLatin1Char('\'') + text + QLatin1Char('\'');
  }

  TerminalItem* terminalIn(QQuickItem* root) {
    QList<QQuickItem*> pending{root};

    while (!pending.isEmpty()) {
      auto* item = pending.takeLast();
      if (item == nullptr) {
        continue;
      }

      if (auto* terminal = qobject_cast<TerminalItem*>(item)) {
        return terminal;
      }

      const auto children = item->childItems();

      for (auto* child : children | std::views::reverse) {
        pending.append(child);
      }
    }

    return nullptr;
  }

  TerminalItem* focusedTerminalBeside(QQuickWindow& window, const TerminalItem& current) {
    TerminalItem* focused = nullptr;
    const bool ready = QTest::qWaitFor([&window, &current, &focused] {
      focused = qobject_cast<TerminalItem*>(window.activeFocusItem());

      return focused != nullptr && focused != &current;
    },
        runtime_wait_ms);

    return ready ? focused : nullptr;
  }

  QString windowObservation(const QQuickWindow& window) {
    QString result;
    QDebug stream{&result};
    const auto* terminal = qobject_cast<TerminalItem*>(window.activeFocusItem());

    stream.nospace() << "state=" << window.windowState() << " visibility=" << window.visibility() << " active=" << window.isActive() << " size=" << window.size() << " focused=" << window.activeFocusItem() << " focusedPane=" << (terminal == nullptr ? 0 : terminal->paneIdentity());

    return result;
  }

  QPoint cellCenter(const TerminalItem& terminal, CellPosition cell) {
    const auto size = terminal.cellSize();

    return terminal.mapToScene({(cell.x * size.width()) + (size.width() / 2), (cell.y * size.height()) + (size.height() / 2)}).toPoint();
  }

  void sendMouse(QQuickWindow& window, QEvent::Type phase, Qt::MouseButton button, Qt::MouseButtons held, QPoint position) {
    QMouseEvent event{phase, QPointF{position}, QPointF{window.mapToGlobal(position)}, button, held, Qt::NoModifier};

    QCoreApplication::sendEvent(&window, &event);
  }

#ifdef TELAR_GUI_CUSTOM_LINK_HOST
  class RecordedLinks {
  public:
    explicit RecordedLinks(QString path)
        : path_(std::move(path)),
          previous_(qgetenv("TELAR_GUI_TEST_LINK_RECORD")) {
      if (!qputenv("TELAR_GUI_TEST_LINK_RECORD", path_.toUtf8())) {
        throw std::runtime_error{"Cannot configure the external link recorder"};
      }
    }

    ~RecordedLinks() {
      if (previous_.isNull()) {
        static_cast<void>(qunsetenv("TELAR_GUI_TEST_LINK_RECORD"));
      } else {
        static_cast<void>(qputenv("TELAR_GUI_TEST_LINK_RECORD", previous_));
      }
    }

    RecordedLinks(const RecordedLinks&) = delete;
    RecordedLinks& operator=(const RecordedLinks&) = delete;
    RecordedLinks(RecordedLinks&&) = delete;
    RecordedLinks& operator=(RecordedLinks&&) = delete;

    [[nodiscard]] QStringList targets() const {
      QFile file{path_};
      if (!file.open(QIODevice::ReadOnly)) {
        return {};
      }

      return QString::fromUtf8(file.readAll()).split(QLatin1Char('\n'), Qt::SkipEmptyParts);
    }

  private:
    QString path_;
    QByteArray previous_;
  };
#endif

  struct CommandOutcome {
    std::uint64_t request_id = 0;
    telar::ClientCommandStatus status = telar::ClientCommandStatus::request;
    QString text;
    std::int64_t value = 0;
  };

  class CommandPeer final : public QObject {
  public:
    explicit CommandPeer(ApplicationAllocator& memory)
        : connection_(memory) {
      connect(&connection_, &RuntimeConnection::connected, this, [this] {
        connection_.send(telar::QueryClients{.request_id = 1});
      });

      connect(&connection_, &RuntimeConnection::payloadReceived, this, [this](QByteArrayView payload) {
        consume(telar::byteView({payload.data(), static_cast<std::size_t>(payload.size())}));
      });

      connect(&connection_, &RuntimeConnection::errorChanged, this, [this] {
        error_ = connection_.error();
      });
    }

    void open(const QString& endpoint) {
      connection_.open(endpoint);
    }

    void request(telar::ClientAction action, std::uint64_t request_id, std::string_view text = {}, std::int64_t value = 0) {
      request(telar::ClientCommand{.request_id = request_id, .action = action, .value = value, .text = text});
    }

    void request(const telar::ClientCommand& message) {
      telar::RequestClientCommand command;

      static_cast<telar::ClientCommand&>(command) = message;
      command.route = route_;
      connection_.send(command);
    }

    void showNotification(const telar::ShowNotification& message) {
      connection_.send(message);
    }

    [[nodiscard]] bool ready() const noexcept {
      return route_.id != 0;
    }

    [[nodiscard]] const CommandOutcome& result() const noexcept {
      return result_;
    }

    [[nodiscard]] const QString& error() const noexcept {
      return error_;
    }

  private:
    void consume(std::span<const telar::Byte> payload) {
      try {
        telar::DecodeStorage storage{storage_.viewMut()};

        if (payload.front() == static_cast<telar::Byte>(telar::ServerTag::client_list)) {
          selectClient(telar::Codec::decode<telar::ClientList>(payload, storage));
        } else if (payload.front() == static_cast<telar::Byte>(telar::ServerTag::client_command_result)) {
          const auto reply = telar::Codec::decode<telar::ClientCommandResult>(payload, storage);

          result_ = {.request_id = reply.request_id, .status = reply.status, .text = toQString(reply.text), .value = reply.value};
        }
      } catch (const std::exception& error) {
        error_ = QString::fromUtf8(error.what());
      }
    }

    void selectClient(const telar::ClientList& clients) {
      for (const auto& entry : clients.entries) {
        if (entry.identity != 0) {
          route_ = {.id = entry.id, .generation = entry.generation};

          break;
        }
      }
    }

    RuntimeConnection connection_;
    telar::ClientRoute route_;
    CommandOutcome result_;
    QString error_;
    telar::ds::Array<telar::Byte, response_capacity> storage_{};
  };

  // When a fixture's command ran: four hours before the tests started, plus `offset` milliseconds,
  // so the history reads as a day's commands do and the fixtures keep their order.
  std::int64_t recentMs(std::int64_t offset) {
    constexpr std::int64_t before_ms = std::int64_t{4} * 60 * 60 * 1000;
    static const auto base = QDateTime::currentMSecsSinceEpoch() - before_ms;

    return base + offset;
  }

  enum class PluginCatalogRequest : std::uint8_t {
    unconfigured = 2,
    disabled_list,
    enabled_list,
    metadata,
    first_action,
    last_action,
    stale_generation,
    invalid_page,
    missing,
    failed_reload,
    retained_catalog,
    recover_reload,
    old_generation,
  };

  [[nodiscard]] constexpr std::uint64_t pluginCatalogRequestId(PluginCatalogRequest request) noexcept {
    return std::to_underlying(request);
  }

  constexpr auto plugin_catalog_configuration = "return {api_version=2,plugins={{path='missing-disabled',enabled=false},{path='example'}}}";

  class [[qt::object]] QuickTest final : public QObject {
  public:
    static const QMetaObject staticMetaObject;
    const QMetaObject* metaObject() const override;
    void* qt_metacast(const char* name) override;
    int qt_metacall(QMetaObject::Call call, int id, void** args) override;
    static void qt_static_metacall(QObject* object, QMetaObject::Call call, int id, void** args);

  private:
  private:
    [[qt::slot]] void initTestCase() {
      const auto executable = qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME");

      QVERIFY2(!executable.isEmpty() && QFileInfo::exists(executable), "Set TELAR_GUI_TEST_RUNTIME to a Telar runtime executable");
      QVERIFY(directory_.isValid());
      socket_ = directory_.filePath(QStringLiteral("runtime.sock"));
      runtime_.setProgram(executable);
      auto arguments = QProcess::splitCommand(qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME_ARGUMENTS"));
      if (arguments.isEmpty()) {
        arguments = {QStringLiteral("server"), QStringLiteral("--no-config"), QStringLiteral("--fresh")};
      }

      arguments.append({QStringLiteral("--socket"), socket_});
      runtime_.setArguments(arguments);
      auto environment = QProcessEnvironment::systemEnvironment();

      for (const auto& name : environment.keys()) {
        if (name.startsWith(QLatin1StringView("TELAR_"))) {
          environment.remove(name);
        }
      }

      environment.remove(QStringLiteral("ENV"));
      environment.remove(QStringLiteral("BASH_ENV"));
      environment.insert(QStringLiteral("TELAR_HISTORY"), directory_.filePath(QStringLiteral("history.db")));
      environment.insert(QStringLiteral("HISTFILE"), directory_.filePath(QStringLiteral("shell-history")));
      environment.insert(QStringLiteral("XDG_DATA_HOME"), directory_.filePath(QStringLiteral("data")));
      // What the runtime sends to the trash goes to the one of its account's home, on macOS: a
      // home of the test's own, so nothing of a run is left in the trash of whoever runs it.
      QVERIFY(QDir{}.mkpath(directory_.filePath(QStringLiteral("home"))));
      environment.insert(QStringLiteral("HOME"), directory_.filePath(QStringLiteral("home")));
      // An editor pane's Neovim reads the layer under telar's configuration directory: never
      // the one of whoever runs the tests.
      environment.insert(QStringLiteral("XDG_CONFIG_HOME"), directory_.filePath(QStringLiteral("config")));
      // First on the runtime's PATH, where it looks for an agent to start: a case puts a fake one
      // there. The agents read their settings under the test's HOME, never the runner's.
      QVERIFY(QDir{}.mkpath(directory_.filePath(QStringLiteral("bin"))));
      environment.insert(QStringLiteral("PATH"), directory_.filePath(QStringLiteral("bin")) + QLatin1Char(':') + environment.value(QStringLiteral("PATH")));
      environment.remove(QStringLiteral("CLAUDE_CONFIG_DIR"));
      environment.remove(QStringLiteral("PI_CODING_AGENT_DIR"));
      runtime_.setProcessEnvironment(environment);
      runtime_.start();
      QVERIFY(runtime_.waitForStarted());
      QTRY_VERIFY_WITH_TIMEOUT(QFileInfo::exists(socket_), runtime_wait_ms);
      bundledFonts();
      QFont chrome_font{QStringLiteral("IBM Plex Sans")};

      chrome_font.setPixelSize(chrome_font_pixels);
      QGuiApplication::setFont(chrome_font);
      openWindow();
      QVERIFY2(window_ != nullptr, qPrintable(errors_));
      const auto external_window_ready = qEnvironmentVariable("TELAR_GUI_TEST_WINDOW_READY");
      if (!external_window_ready.isEmpty()) {
        QTRY_VERIFY2_WITH_TIMEOUT(QFileInfo::exists(external_window_ready), "External native window setup did not complete", runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(test::windowManagerReady(*window_), runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      }

      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->screen.frameId() > 0, runtime_wait_ms);
      seedHistory();
    }

    [[qt::slot]] void nativeWindowClosesAndReopens() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto pane_id = firstPane()->id;
      const auto quit_on_close = QGuiApplication::quitOnLastWindowClosed();
      const QPointer<QQuickWindow> lifetime{window_};

      QGuiApplication::setQuitOnLastWindowClosed(false);
      const auto restore = qScopeGuard([&] {
        if (!lifetime.isNull() && (!lifetime->isVisible() || !lifetime->isActive())) {
          lifetime->show();
          test::activateWindow(*lifetime);
        }

        QGuiApplication::setQuitOnLastWindowClosed(quit_on_close);
      });

      QQmlComponent cancellation{engine_.get()};

      cancellation.setData("import QtQuick; Connections { function onClosing(close) { close.accepted = false } }", QUrl{});
      auto gate = std::unique_ptr<QObject>{cancellation.createWithInitialProperties({{QStringLiteral("target"), QVariant::fromValue(window_)}})};

      QVERIFY2(gate != nullptr, qPrintable(cancellation.errorString()));
      QVERIFY(!window_->close());
      QVERIFY(window_->isVisible());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      gate.reset();
      QVERIFY(window_->close());
      QVERIFY(!lifetime.isNull());
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isVisible() && !window_->isExposed(), runtime_wait_ms);
      window_->show();
      test::activateWindow(*window_);
      QTRY_VERIFY_WITH_TIMEOUT(window_->isVisible() && window_->isExposed(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(window_->isActive(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(test::windowManagerReady(*window_), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QCOMPARE(firstPane()->id, pane_id);
      QCOMPARE(errors_, QString{});
    }

    [[qt::slot]] void terminalInputAndRendering() {
      auto* terminal = terminalIn(window_->contentItem());
      if (terminal == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QVERIFY(terminal->width() > 0 && terminal->height() > 0);
      terminal->forceActiveFocus();

      const QString command = QStringLiteral("printf 'TELAR_QT_INPUT_OK\\n'");

      for (const auto character : command) {
        QKeyEvent event{QEvent::KeyPress, character.toUpper().unicode(), Qt::NoModifier, QString{character}};

        QCoreApplication::sendEvent(terminal, &event);
      }

      QKeyEvent enter{QEvent::KeyPress, Qt::Key_Return, Qt::NoModifier, QStringLiteral("\r")};

      QCoreApplication::sendEvent(terminal, &enter);
      const auto printed = [&] {
        const auto lines = screenText(firstPane()->screen).split(QLatin1Char('\n'));

        return std::ranges::any_of(lines, [](const auto& line) {
          return line.trimmed() == QLatin1StringView("TELAR_QT_INPUT_OK");
        });
      };

      QTRY_VERIFY2_WITH_TIMEOUT(printed(), qPrintable(screenText(firstPane()->screen)), runtime_wait_ms);

      const auto image = window_->grabWindow();

      QVERIFY(!image.isNull());
      QCOMPARE(client_->status()->error(), QString{});
    }

    // An editor in a tab of its own: the window draws what Neovim shows, grid by grid, and what
    // is typed into the view reaches Neovim as keys. With TELAR_EDITOR_SHOTS set to a directory,
    // the window as it shows each step is saved there.
    [[qt::slot]] void editorPaneDrawsNeovim() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto shots = qEnvironmentVariable("TELAR_EDITOR_SHOTS");
      // With TELAR_EDITOR_REFERENCES set to the directory of the reference pictures, each
      // surface is compared with the picture kept of it for the preset the case runs with,
      // TELAR_EDITOR_PRESET; TELAR_EDITOR_REFERENCES_UPDATE takes the pictures again instead.
      // The pictures are of one platform's fonts, so the comparison is asked for, not assumed.
      const auto references = qEnvironmentVariable("TELAR_EDITOR_REFERENCES");
      const auto preset = qEnvironmentVariable("TELAR_EDITOR_PRESET", QStringLiteral("zenburn"));
      const QTemporaryDir preset_directory;
      const auto preset_restored = qScopeGuard([&] {
        if (qEnvironmentVariableIsSet("TELAR_EDITOR_PRESET")) {
          client_->loadConfiguration({}, {}, {});
        }
      });

      loadEditorPreset(preset_directory);

      const auto shoot = [&](const QString& name) {
        if (shots.isEmpty() && references.isEmpty()) {
          return;
        }

        // What comes in or goes out has settled before the picture is taken.
        QTest::qWait(320);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        const auto image = window_->grabWindow();

        if (!shots.isEmpty()) {
          QVERIFY(image.save(QDir{shots}.filePath(name + QStringLiteral(".png"))));
        }

        // A slide is a moment of a motion: its picture is for a person to look at.
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));
        if (references.isEmpty() || views.empty() || name == QStringLiteral("editor-scrolling")) {
          return;
        }

        // The editor's own area: what is around it has names and times that change.
        matchEditorReference(image.copy(views.front()->mapRectToScene(views.front()->boundingRect()).toAlignedRect()), name);
      };
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // Every row of every grid the editor shows, one per line.
      const auto shown = [&] {
        QString text;
        const auto* view = editorView();
        const auto* editor = view == nullptr ? nullptr : view->editorState();

        if (editor != nullptr) {
          for (const auto& grid : editor->grids) {
            text += screenText(grid->screen) + QLatin1Char('\n');
          }
        }

        return text;
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY2_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, qPrintable(QStringLiteral("no editor tab: %1 %2").arg(client_->status()->error(), errors_)), runtime_wait_ms);
      opened = true;
      QTRY_VERIFY2_WITH_TIMEOUT(editorView() != nullptr, qPrintable(QStringLiteral("no editor view: %1 %2").arg(client_->status()->error(), errors_)), runtime_wait_ms);
      // The pane's view is made again as the tab settles: it is looked up each time.
      const auto describe = [&] {
        QString text = QStringLiteral("the editor drew nothing: %1 %2;").arg(client_->status()->error(), errors_);

        if (const auto* pane = firstPane()) {
          const auto* editor = client_->editors()->editor(pane->id);

          text += QStringLiteral(" pane %1 attached=%2 exited=%3 editor=%4 frame=%5 grids=%6;").arg(pane->id).arg(pane->attached).arg(pane->exited).arg(editor != nullptr).arg(editor == nullptr ? 0 : editor->frame).arg(editor == nullptr ? 0 : editor->grids.size());
        }

        text += QStringLiteral(" original=%1 rows=%2;").arg(client_->pane(original_id) != nullptr).arg(client_->panes()->rows()->rowCount());

        return text + QStringLiteral(" view=%1").arg(editorView() != nullptr);
      };

      QTRY_VERIFY2_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), qPrintable(describe()), runtime_wait_ms);

      auto* view = editorView();
      const auto* editor = view->editorState();

      QVERIFY(editor != nullptr && editor->grid(1) != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(view->grids()->rowCount() >= 1 && view->cellWidth() > 0, runtime_wait_ms);
      // The editor has the cells that fit its view, as a terminal has.
      QTRY_COMPARE_WITH_TIMEOUT(static_cast<int>(editor->grid(1)->screen.columns()), static_cast<int>(std::floor(view->width() / view->cellWidth())), runtime_wait_ms);

      // Typed into the view, key by key, as a person types.
      view->forceActiveFocus();
      QTRY_VERIFY_WITH_TIMEOUT(view->hasActiveFocus(), runtime_wait_ms);
      const auto press = [&](int key, const QString& text, Qt::KeyboardModifiers modifiers = Qt::NoModifier) {
        QKeyEvent event{QEvent::KeyPress, key, modifiers, text};

        QCoreApplication::sendEvent(view, &event);
      };

      // A run that was cut short leaves no swap file for the next one to be asked about.
      view->send(QStringLiteral("<Cmd>set noswapfile<CR>"));
      press(Qt::Key_I, QStringLiteral("i"));
      for (const auto character : QStringLiteral("TELAR <EDITOR> OK")) {
        press(character.toUpper().unicode(), QString{character}, character.isUpper() || character == QLatin1Char('<') || character == QLatin1Char('>') ? Qt::ShiftModifier : Qt::NoModifier);
      }

      press(Qt::Key_Escape, QString{});
      QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("TELAR <EDITOR> OK")), qPrintable(shown()), runtime_wait_ms);

      press(Qt::Key_Space, QStringLiteral(" "));
      QTRY_VERIFY_WITH_TIMEOUT(shown().contains(QStringLiteral("f  Find files")), runtime_wait_ms);
      press(Qt::Key_Escape, QString{});
      QTRY_VERIFY_WITH_TIMEOUT(!shown().contains(QStringLiteral("f  Find files")), runtime_wait_ms);

      // The cursor is a layer of its own: a step to the next cell is taken at once, a jump
      // along its row slides there, and both end on the cell Neovim's cursor is on.
      {
        const auto carets = test::visualItems(*window_->contentItem(), QStringLiteral("editorCaret"));

        QVERIFY(!carets.empty());
        auto* caret = carets.front();
        const auto on = [&] {
          const auto cell = view->cursorRect();

          return qFuzzyCompare(caret->x() + 1, cell.x() + 1) && qFuzzyCompare(caret->y() + 1, cell.y() + 1);
        };

        QTRY_VERIFY_WITH_TIMEOUT(on(), runtime_wait_ms);
        const auto stepped_from = view->cursorRect();

        view->send(QStringLiteral("h"));
        QTRY_VERIFY_WITH_TIMEOUT(view->cursorRect() != stepped_from, runtime_wait_ms);
        const auto jumped_from = view->cursorRect();
        bool between = false;
        QMetaObject::Connection watch = connect(view, &NvimItem::cursorChanged, this, [&] {
          between = between || !on();
        });

        view->send(QStringLiteral("0"));
        QTRY_VERIFY_WITH_TIMEOUT(view->cursorRect() != jumped_from, runtime_wait_ms);
        QObject::disconnect(watch);
        QVERIFY2(between, "a jump slides");
        QTRY_VERIFY_WITH_TIMEOUT(on(), runtime_wait_ms);
        view->send(QStringLiteral("$"));
        QTRY_VERIFY_WITH_TIMEOUT(view->cursorRect() == stepped_from && on(), runtime_wait_ms);
      }

      // The view is on the window, not only in the session: every item up to the window shows.
      QVERIFY(view->isVisible());
      QVERIFY(view->width() > 0 && view->height() > 0);
      // With TELAR_EDITOR_METRICS set to a file, how long a key takes from the view to the frame
      // that shows it, applied in this window: the runtime, Neovim and the way back. It is
      // taken before the steps that look at pictures, so that it can be taken in a window of
      // the desktop too, which those steps are not written for.
      if (const auto metrics = qEnvironmentVariable("TELAR_EDITOR_METRICS"); !metrics.isEmpty()) {
        // TELAR_EDITOR_METRICS_KEYS types more of them: past two thousand the window scrolls
        // at each new line, and the keys typed while it slides are timed with the rest.
        constexpr int usual_samples = 400;
        const int asked = qEnvironmentVariableIntValue("TELAR_EDITOR_METRICS_KEYS");
        const int samples = asked > 0 ? asked : usual_samples;
        QList<qint64> elapsed;

        // TELAR_EDITOR_METRICS_SURFACE=cmdline types in the command line, which the window
        // draws as a surface of its own, where the keys otherwise go to a buffer in insert mode.
        const bool in_cmdline = qEnvironmentVariable("TELAR_EDITOR_METRICS_SURFACE") == QStringLiteral("cmdline");

        if (in_cmdline) {
          press(Qt::Key_Colon, QStringLiteral(":"), Qt::ShiftModifier);
          QTRY_VERIFY_WITH_TIMEOUT(view->cmdline().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);
        } else {
          view->send(QStringLiteral("<Cmd>enew!<CR>i"));
          QTRY_COMPARE_WITH_TIMEOUT(view->mode(), QStringLiteral("insert"), runtime_wait_ms);
        }

        elapsed.reserve(samples);
        for (int index = 0; index < samples; ++index) {
          const auto before = view->editorState()->frame;
          const QChar letter{QLatin1Char(static_cast<char>('a' + (index % 26)))};
          QElapsedTimer timer;

          timer.start();
          press(letter.toUpper().unicode(), QString{letter});
          while (view->editorState()->frame == before && timer.elapsed() < runtime_wait_ms) {
            QCoreApplication::processEvents();
          }

          elapsed.append(timer.nsecsElapsed());
          // Every sixty keys a new line, so no row grows past the view; the command line is
          // emptied instead.
          if (index % 60 == 59) {
            if (in_cmdline) {
              view->send(QStringLiteral("<C-u>"));
            } else {
              press(Qt::Key_Return, QStringLiteral("\r"));
            }

            QTest::qWait(20);
          }
        }

        std::ranges::sort(elapsed);
        QFile report{metrics};

        QVERIFY(report.open(QIODevice::WriteOnly));
        report.write(QStringLiteral("{\"measure\":\"key to frame applied in the window\",\"samples\":%1,\"min_us\":%6,\"p10_us\":%7,\"p50_us\":%2,\"p90_us\":%3,\"p99_us\":%4,\"max_us\":%5}\n")
                .arg(samples)
                .arg(elapsed[samples / 2] / 1000)
                .arg(elapsed[samples * 9 / 10] / 1000)
                .arg(elapsed[samples * 99 / 100] / 1000)
                .arg(elapsed.back() / 1000)
                .arg(elapsed.front() / 1000)
                .arg(elapsed[samples / 10] / 1000)
                .toUtf8());
        press(Qt::Key_Escape, QString{});
        if (in_cmdline) {
          QTRY_VERIFY_WITH_TIMEOUT(!view->cmdline().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);
        } else {
          view->send(QStringLiteral("<Cmd>bwipeout!<CR>"));
        }

        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("TELAR <EDITOR> OK")), qPrintable(shown()), runtime_wait_ms);
        QTRY_COMPARE_WITH_TIMEOUT(view->mode(), QStringLiteral("normal"), runtime_wait_ms);
      }

      // What Neovim drew is on the picture of the window: the editor's text is not the pane's bare background.
      {
        const auto image = window_->grabWindow();
        const auto origin = view->mapToScene({0, 0}).toPoint();
        const QRect area{origin, QSize{static_cast<int>(view->cellWidth() * 20), static_cast<int>(view->cellHeight() * 3)}};
        QSet<QRgb> colors;

        for (int y = area.top(); y < area.bottom(); ++y) {
          for (int x = area.left(); x < area.right(); ++x) {
            colors.insert(image.pixel(x, y));
          }
        }

        QVERIFY2(colors.size() > 2, "the editor's cells are not drawn on the window");
      }
      QTRY_COMPARE_WITH_TIMEOUT(view->mode(), QStringLiteral("normal"), runtime_wait_ms);
      QVERIFY(!view->cursorRect().isEmpty());
      shoot(QStringLiteral("editor-typed"));

      // A run that takes pictures works in a directory anyone has, which the pane's header then
      // shows, and on a real file, with whatever highlights it.
      if (!shots.isEmpty() || !references.isEmpty()) {
        view->send(QStringLiteral(":silent cd /tmp<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(toQString(firstPane()->cwd).endsWith(QStringLiteral("/tmp")), runtime_wait_ms);
      }

      if (const auto file = qEnvironmentVariable("TELAR_EDITOR_SHOT_FILE"); !shots.isEmpty() && !file.isEmpty()) {
        view->send(QStringLiteral(":edit! %1<CR>").arg(file));
        QTRY_VERIFY_WITH_TIMEOUT(!shown().contains(QStringLiteral("TELAR <EDITOR> OK")), runtime_wait_ms);
        shoot(QStringLiteral("editor-file"));
      }

      // The command line is a surface of the window's own, with the caret where Neovim has it.
      press(Qt::Key_Colon, QStringLiteral(":"), Qt::ShiftModifier);
      QTRY_VERIFY_WITH_TIMEOUT(view->cmdline().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);
      QCOMPARE(view->cmdline().value(QStringLiteral("first")).toString(), QStringLiteral(":"));
      view->send(QStringLiteral("ec"));
      QTRY_COMPARE_WITH_TIMEOUT(view->cmdline().value(QStringLiteral("text")).toString(), QStringLiteral("ec"), runtime_wait_ms);
      QCOMPARE(view->cmdline().value(QStringLiteral("position")).toInt(), 2);
      shoot(QStringLiteral("editor-cmdline"));

      // Completing it opens Neovim's menu, which the window draws as a list of its own.
      press(Qt::Key_Tab, QStringLiteral("\t"));
      QTRY_VERIFY_WITH_TIMEOUT(view->popupMenu().value(QStringLiteral("visible")).toBool() && !view->popupMenu().value(QStringLiteral("items")).toList().isEmpty(), runtime_wait_ms);
      QVERIFY(view->popupMenu().value(QStringLiteral("onCmdline")).toBool());
      shoot(QStringLiteral("editor-completion"));
      press(Qt::Key_Escape, QString{});
      QTRY_VERIFY_WITH_TIMEOUT(!view->cmdline().value(QStringLiteral("visible")).toBool() && !view->popupMenu().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);

      // The line names what is written in it as a mode, hides the prefix that opened the mode,
      // and colors the text in its language, which Neovim sends uncolored.
      const auto mode = [&] {
        for (const auto* chip : test::visualItems(*window_->contentItem(), QStringLiteral("cmdlineMode"))) {
          if (chip->isVisible() && chip->opacity() > 0) {
            return chip->property("label").toString();
          }
        }

        return QString{};
      };
      const auto leave = [&] {
        press(Qt::Key_Escape, QString{});
        QTRY_VERIFY_WITH_TIMEOUT(!view->cmdline().value(QStringLiteral("visible")).toBool() && !view->popupMenu().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);
      };

      view->send(QStringLiteral(":lua vim.fn.has('nvim')"));
      QTRY_VERIFY2_WITH_TIMEOUT(mode() == QStringLiteral("Lua"), qPrintable(mode() + QLatin1Char('|') + view->cmdline().value(QStringLiteral("text")).toString() + QLatin1Char('|') + view->cmdline().value(QStringLiteral("first")).toString()), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(view->cmdline().value(QStringLiteral("runs")).toList().size() > 2, runtime_wait_ms);
      shoot(QStringLiteral("editor-cmdline-lua"));
      leave();

      view->send(QStringLiteral(":!git log --oneline -5"));
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("Shell"), runtime_wait_ms);
      shoot(QStringLiteral("editor-cmdline-shell"));
      leave();

      view->send(QStringLiteral("/TELAR"));
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("Search \u2193"), runtime_wait_ms);
      shoot(QStringLiteral("editor-cmdline-search"));
      leave();

      // A path being completed lists files and folders with their icons, inside the line.
      {
        const QTemporaryDir completed;
        QVERIFY(QDir{completed.path()}.mkpath(QStringLiteral("src/gui")));
        QVERIFY(QDir{completed.path()}.mkpath(QStringLiteral("scripts")));
        writeTestFile(QDir{completed.path()}.filePath(QStringLiteral("setup.lua")), "return {}\n");
        writeTestFile(QDir{completed.path()}.filePath(QStringLiteral("SECURITY.md")), "# Security\n");
        view->send(QStringLiteral("<Cmd>silent cd %1<CR>:edit s").arg(completed.path()));
        QTRY_COMPARE_WITH_TIMEOUT(view->cmdline().value(QStringLiteral("text")).toString(), QStringLiteral("edit s"), runtime_wait_ms);
        press(Qt::Key_Tab, QStringLiteral("\t"));
        press(Qt::Key_Tab, QStringLiteral("\t"));

        const auto icons = [&] {
          QStringList found;

          for (const auto& item : view->popupMenu().value(QStringLiteral("items")).toList()) {
            found.append(item.toMap().value(QStringLiteral("kind")).toString());
          }

          return found;
        };

        QTRY_VERIFY2_WITH_TIMEOUT(icons().contains(QStringLiteral("folder")) && icons().contains(QStringLiteral("file")) && !icons().contains(QString{}), qPrintable(icons().join(QLatin1Char(','))), runtime_wait_ms);
        shoot(QStringLiteral("editor-cmdline-files"));
        leave();
        view->send(QStringLiteral("<Cmd>silent cd -<CR>"));
      }

      // The command line's text comes with Neovim's highlights, as a prompt that colors what is
      // typed in it asks for.
      view->send(QStringLiteral(":call input({'prompt': 'Color ', 'highlight': {typed -> [[0, len(typed), 'ErrorMsg']]}})<CR>red"));
      const auto colored = [&] {
        const auto runs = view->cmdline().value(QStringLiteral("runs")).toList();

        return !runs.isEmpty() && runs.first().toMap().value(QStringLiteral("text")).toString() == QStringLiteral("red") && !runs.first().toMap().value(QStringLiteral("color")).toString().isEmpty();
      };

      QTRY_VERIFY2_WITH_TIMEOUT(colored(), qPrintable(view->cmdline().value(QStringLiteral("text")).toString()), runtime_wait_ms);
      press(Qt::Key_Escape, QString{});
      QTRY_VERIFY_WITH_TIMEOUT(!view->cmdline().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);

      // A completion that says what its items are shows each kind by its icon, as a language
      // server's completion does. It inserts nothing until one is chosen, as a configuration
      // for a language server sets, so the letters typed are what the line holds.
      view->send(QStringLiteral("<Cmd>set completeopt=menu,noinsert<CR>odr<Cmd>call complete(col('.') - 2, [{'word': 'draw', 'kind': 'Function'}, {'word': 'drawn', 'kind': 'Variable'}, {'word': 'Drawing', 'kind': 'Class'}])<CR>"));
      const auto kinds = [&] {
        QStringList icons;

        for (const auto& item : view->popupMenu().value(QStringLiteral("items")).toList()) {
          icons.append(item.toMap().value(QStringLiteral("icon")).toString());
        }

        return icons;
      };

      QTRY_VERIFY2_WITH_TIMEOUT(kinds().size() == 3, qPrintable(QStringLiteral("mode %1 menu %2 items %3 shown %4").arg(view->mode()).arg(view->popupMenu().value(QStringLiteral("visible")).toBool()).arg(view->popupMenu().value(QStringLiteral("items")).toList().size()).arg(shown().left(300))), runtime_wait_ms);
      QVERIFY2(!kinds().contains(QString{}) && kinds().removeDuplicates() == 0, qPrintable(kinds().join(QLatin1Char(' '))));
      // The letters typed are marked in each word, case aside.
      const auto marked = [&](int index) {
        QString letters;

        for (const auto& run : view->popupMenu().value(QStringLiteral("items")).toList().at(index).toMap().value(QStringLiteral("runs")).toList()) {
          if (run.toMap().value(QStringLiteral("matched")).toBool()) {
            letters += run.toMap().value(QStringLiteral("text")).toString();
          }
        }

        return letters;
      };

      QCOMPARE(marked(0), QStringLiteral("dr"));
      QCOMPARE(marked(2), QStringLiteral("Dr"));
      shoot(QStringLiteral("editor-completion-kinds"));
      press(Qt::Key_Escape, QString{});
      view->send(QStringLiteral("<Cmd>silent undo | set completeopt&<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(!view->popupMenu().value(QStringLiteral("visible")).toBool() && view->mode() == QStringLiteral("normal"), runtime_wait_ms);

      // What Neovim says arrives as a notice, and asks for no key to go away.
      view->send(QStringLiteral(":echomsg 'written by telar'<CR>"));
      const auto said = [&] {
        const auto items = view->messages().value(QStringLiteral("items")).toList();

        return std::ranges::any_of(items, [](const QVariant& item) {
          return item.toMap().value(QStringLiteral("text")).toString().contains(QStringLiteral("written by telar"));
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(said(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(view->mode(), QStringLiteral("normal"), runtime_wait_ms);
      shoot(QStringLiteral("editor-message"));

      // Each thing said goes where it is read: what is said is gone when the person says so.
      const auto forget = [&] {
        for (const auto& item : view->messages().value(QStringLiteral("items")).toList()) {
          view->dismissMessage(item.toMap().value(QStringLiteral("key")).toString());
        }

        QTRY_VERIFY_WITH_TIMEOUT(view->messages().value(QStringLiteral("items")).toList().isEmpty(), runtime_wait_ms);
      };
      const auto visibleItem = [&](const QString& name) -> QQuickItem* {
        for (auto* item : test::visualItems(*window_->contentItem(), name)) {
          if (item->isVisible()) {
            return item;
          }
        }

        return nullptr;
      };

      forget();
      // An error, its code apart from what it says.
      view->send(QStringLiteral(":Wq<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(view->messages().value(QStringLiteral("items")).toList(), [](const QVariant& item) {
        return item.toMap().value(QStringLiteral("kind")).toString() == QStringLiteral("error");
      }),
          runtime_wait_ms);
      shoot(QStringLiteral("editor-message-error"));
      forget();

      // A task's progress, a bar that fills in place.
      view->send(QStringLiteral("<Cmd>lua vim.api.nvim_echo({{'Indexing 412 of 958 files'}}, false, {kind = 'progress', percent = 43, title = 'clangd', status = 'running', source = 'telar'})<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(view->messages().value(QStringLiteral("items")).toList(), [](const QVariant& item) {
        return item.toMap().value(QStringLiteral("kind")).toString() == QStringLiteral("progress");
      }),
          runtime_wait_ms);
      shoot(QStringLiteral("editor-message-progress"));
      forget();

      // The notices given stay in the picker of notices, the newest first, to read and forget.
      view->pick(QStringLiteral("messages"));
      QTRY_VERIFY_WITH_TIMEOUT(view->picker().value(QStringLiteral("open")).toBool() && view->picker().value(QStringLiteral("rows")).toList().size() >= 3, runtime_wait_ms);

      const auto noticed = view->picker().value(QStringLiteral("rows")).toList();

      QCOMPARE(noticed.first().toMap().value(QStringLiteral("kind")).toString(), QStringLiteral("progress"));
      QTRY_VERIFY_WITH_TIMEOUT(visibleItem(QStringLiteral("editorNoticePreview")) != nullptr, runtime_wait_ms);
      shoot(QStringLiteral("editor-notices"));
      view->forgetMessages({noticed.first().toMap().value(QStringLiteral("key")).toString()});
      QTRY_COMPARE_WITH_TIMEOUT(view->picker().value(QStringLiteral("rows")).toList().size(), noticed.size() - 1, runtime_wait_ms);
      view->closePicker();
      QTRY_VERIFY_WITH_TIMEOUT(!view->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);

      // What Neovim says of what was just done is a line on the status line, never a notice.
      view->send(QStringLiteral(":echo 'said in passing'<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(visibleItem(QStringLiteral("editorEcho")) != nullptr && visibleItem(QStringLiteral("editorEcho"))->property("text").toString() == QStringLiteral("said in passing"), runtime_wait_ms);
      QVERIFY(visibleItem(QStringLiteral("editorMessages"))->property("shown").toList().isEmpty());
      forget();

      // The count of a search is on the status line, never a notice.
      view->send(QStringLiteral("<Cmd>call setline(1, ['obs one', 'obs two', 'obs three'])<CR>/obs<CR>n"));
      QTRY_VERIFY2_WITH_TIMEOUT(visibleItem(QStringLiteral("editorSearchCount")) != nullptr && visibleItem(QStringLiteral("editorSearchCount"))->property("label").toString().contains(QStringLiteral(" of ")), qPrintable(said() ? QStringLiteral("said") : QStringLiteral("nothing")), runtime_wait_ms);
      for (const auto& item : view->messages().value(QStringLiteral("items")).toList()) {
        QCOMPARE(item.toMap().value(QStringLiteral("kind")).toString(), QStringLiteral("search"));
      }

      shoot(QStringLiteral("editor-search-count"));
      forget();
      QTRY_VERIFY_WITH_TIMEOUT(visibleItem(QStringLiteral("editorSearchCount")) == nullptr, runtime_wait_ms);

      // What a command lists is a panel under it, to read and copy.
      view->send(QStringLiteral(":ls"));
      QTRY_COMPARE_WITH_TIMEOUT(view->cmdline().value(QStringLiteral("text")).toString(), QStringLiteral("ls"), runtime_wait_ms);
      view->send(QStringLiteral("<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(visibleItem(QStringLiteral("editorOutput")) != nullptr && !visibleItem(QStringLiteral("editorOutput"))->property("text").toString().isEmpty(), runtime_wait_ms);
      QCOMPARE(visibleItem(QStringLiteral("editorOutputPanel"))->property("title").toString(), QStringLiteral(":ls"));
      shoot(QStringLiteral("editor-output"));
      forget();
      QTRY_VERIFY_WITH_TIMEOUT(visibleItem(QStringLiteral("editorOutput")) == nullptr, runtime_wait_ms);
      view->send(QStringLiteral("<Cmd>silent undo<CR>"));

      // vim.ui.select is the window's dialog, whatever asked, and its answer reaches the caller.
      view->send(QStringLiteral(":lua vim.ui.select({'Rename symbol', 'Extract function', 'Inline variable'}, {prompt = 'Code actions', kind = 'refactor'}, function(choice) vim.g.telar_choice = choice end)<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QStringLiteral("select"), runtime_wait_ms);
      QCOMPARE(view->prompt().value(QStringLiteral("title")).toString(), QStringLiteral("Code actions"));
      // Who asks is said beside the title.
      QCOMPARE(view->prompt().value(QStringLiteral("origin")).toString(), QStringLiteral("refactor"));
      QCOMPARE(view->prompt().value(QStringLiteral("choices")).toStringList().size(), 3);
      shoot(QStringLiteral("editor-select"));
      view->answer(true, 1);
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QString{}, runtime_wait_ms);
      view->forceActiveFocus();
      view->send(QStringLiteral(":echomsg 'chose ' .. g:telar_choice<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(view->messages().value(QStringLiteral("items")).toList(), [](const QVariant& item) {
        return item.toMap().value(QStringLiteral("text")).toString().contains(QStringLiteral("chose Extract function"));
      }),
          runtime_wait_ms);

      // vim.ui.input opens by the word under the cursor, what Neovim proposes selected in the
      // field, and what is typed reaches the caller.
      view->send(QStringLiteral(":lua vim.ui.input({prompt = 'New name', default = 'request_id'}, function(text) vim.g.telar_named = text end)<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QStringLiteral("input"), runtime_wait_ms);
      QCOMPARE(view->prompt().value(QStringLiteral("initial")).toString(), QStringLiteral("request_id"));
      const auto asks = test::visualItems(*window_->contentItem(), QStringLiteral("editorPrompt"));

      QVERIFY(!asks.empty());
      QTRY_VERIFY_WITH_TIMEOUT(asks.front()->opacity() == 1.0, runtime_wait_ms);
      const auto cursor = view->cursorRect();
      const QRectF placed{asks.front()->x(), asks.front()->y(), asks.front()->width(), asks.front()->height()};

      QVERIFY2(placed.top() >= cursor.bottom() || placed.bottom() <= cursor.top(), "the prompt does not cover the word it asks about");
      QVERIFY2(std::abs(placed.top() - cursor.bottom()) < 3 * view->cellHeight() || std::abs(placed.bottom() - cursor.top()) < 3 * view->cellHeight(), "the prompt opens by the cursor");
      const auto fields = test::visualItems(*window_->contentItem(), QStringLiteral("editorInputField"));

      QVERIFY(!fields.empty());
      // What Neovim proposed is in the field, selected, and the field has the keys.
      QTRY_COMPARE_WITH_TIMEOUT(fields.front()->property("selectedText").toString(), QStringLiteral("request_id"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(fields.front()->hasActiveFocus(), runtime_wait_ms);
      shoot(QStringLiteral("editor-input"));
      view->answer(true, 0, QStringLiteral("renamed"));
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QString{}, runtime_wait_ms);
      view->forceActiveFocus();
      view->send(QStringLiteral(":echomsg 'named ' .. g:telar_named<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(view->messages().value(QStringLiteral("items")).toList(), [](const QVariant& item) {
        return item.toMap().value(QStringLiteral("text")).toString().contains(QStringLiteral("named renamed"));
      }),
          runtime_wait_ms);

      // `"+P` reads the window's clipboard: under the runtime's default `ask`, the editor asks the
      // person first by its cursor, and what was allowed is put.
      {
        const auto pasted = QStringLiteral("fn greet() -> &'static str {\n    \"from the window's clipboard\"\n}");

        QGuiApplication::clipboard()->setText(pasted);
        view->send(QStringLiteral("<Cmd>enew!<CR><Cmd>setfiletype rust<CR>\"+P"));
        QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("origin")).toString(), QStringLiteral("telar"), runtime_wait_ms);
        QCOMPARE(view->prompt().value(QStringLiteral("choices")).toStringList(), (QStringList{QStringLiteral("Allow"), QStringLiteral("Deny")}));
        shoot(QStringLiteral("editor-clipboard-ask"));
        view->answer(true, 0);
        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("\"from the window's clipboard\"")), qPrintable(shown()), runtime_wait_ms);
        QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QString{}, runtime_wait_ms);
        shoot(QStringLiteral("editor-clipboard-pasted"));
        view->send(QStringLiteral("<Cmd>bwipeout!<CR>"));
        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("TELAR <EDITOR> OK")), qPrintable(shown()), runtime_wait_ms);
      }

      // A list longer than the keys that pick it is the window's picker, which a query searches.
      view->send(QStringLiteral(":lua vim.ui.select({'alpha', 'bravo', 'charlie', 'delta', 'echo', 'foxtrot', 'golf', 'hotel', 'india', 'juliett', 'kilo', 'lima'}, {prompt = 'Words'}, function(choice) vim.g.telar_word = choice end)<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("choices")).toStringList().size(), 12, runtime_wait_ms);
      const auto searches = test::visualItems(*window_->contentItem(), QStringLiteral("editorSelectSearch"));

      QVERIFY(!searches.empty());
      QTRY_VERIFY_WITH_TIMEOUT(searches.front()->hasActiveFocus(), runtime_wait_ms);
      for (const char letter : std::string_view{"jlt"}) {
        telar::qt::test::keyClick(window_, letter);
      }

      QTRY_COMPARE_WITH_TIMEOUT(asks.front()->property("found").toList().size(), 1, runtime_wait_ms);
      shoot(QStringLiteral("editor-select-search"));
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QString{}, runtime_wait_ms);
      view->forceActiveFocus();
      view->send(QStringLiteral(":echomsg 'word ' .. g:telar_word<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(view->messages().value(QStringLiteral("items")).toList(), [](const QVariant& item) {
        return item.toMap().value(QStringLiteral("text")).toString().contains(QStringLiteral("word juliett"));
      }),
          runtime_wait_ms);

      // A float is one more grid, over the windows, which the window frames as it frames a dialog.
      view->send(QStringLiteral(":lua local b = vim.api.nvim_create_buf(false, true); vim.api.nvim_buf_set_lines(b, 0, -1, false, {'  g  go to definition', '  r  references', '  a  code action', '  f  format'}); vim.api.nvim_open_win(b, false, {relative = 'editor', row = 4, col = 12, width = 28, height = 4, style = 'minimal'})<CR>"));
      const auto floats = [&] {
        int count = 0;

        for (int row = 0; row < view->grids()->rowCount(); ++row) {
          count += view->grids()->index(row, 0).data(ListModel::record_role).toMap().value(QStringLiteral("kind")).toString() == QStringLiteral("float") ? 1 : 0;
        }

        return count;
      };

      QTRY_COMPARE_WITH_TIMEOUT(floats(), 1, runtime_wait_ms);
      shoot(QStringLiteral("editor-float"));

      // A split is a second window grid, placed beside the first.
      view->send(QStringLiteral(":only<CR>:vsplit<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(floats() == 0 && view->grids()->rowCount() >= 3, runtime_wait_ms);
      // Between the two windows, a line of the window's own over Neovim's separator.
      QTRY_COMPARE_WITH_TIMEOUT(view->separators().size(), 1, runtime_wait_ms);
      QVERIFY(view->separators().first().toMap().value(QStringLiteral("vertical")).toBool());
      shoot(QStringLiteral("editor-split"));

      // The status line of the whole editor is drawn natively over its row, flat: the cells on a
      // background of their own are a section of their own, an icon of the Nerd Fonts is drawn
      // as one, and the two sides keep the gap Neovim put between them.
      view->send(QStringLiteral("<Cmd>lua vim.o.statusline = '%#Visual# NORMAL %#StatusLine# ' .. vim.fn.nr2char(0xe0a0) .. ' main %=%#PmenuSel# %l:%c '; vim.o.laststatus = 3<CR>"));
      const auto status = [&] {
        return view->statusLine();
      };
      const auto piece = [&](const QString& side, int index) {
        return status().value(side).toList().value(index).toMap();
      };
      const auto token = [&](int index) {
        return status().value(QStringLiteral("tokens")).toList().value(index).toMap();
      };

      // Neovim may say where the line is a frame before it draws it there, and the line telar's
      // configuration gives opens with the mode too: this one is drawn once it says its branch.
      const auto branched = [&] {
        return std::ranges::any_of(status().value(QStringLiteral("tokens")).toList(), [](const QVariant& word) {
          return word.toMap().value(QStringLiteral("text")).toString() == QStringLiteral("main");
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(status().value(QStringLiteral("visible")).toBool() && token(0).value(QStringLiteral("text")).toString() == QStringLiteral("NORMAL") && branched() && status().value(QStringLiteral("right")).toList().size() == 1, runtime_wait_ms);
      // The row it is drawn over is the one Neovim drew it on.
      QString drawn;

      for (const auto& cell : view->editorState()->grid(1)->screen.row(static_cast<std::size_t>(status().value(QStringLiteral("row")).toInt()))) {
        drawn += toQString(cell.utf8());
      }

      QVERIFY2(drawn.contains(QStringLiteral(" main ")), qPrintable(drawn));
      QCOMPARE(status().value(QStringLiteral("left")).toList().size(), 2);
      QCOMPARE(piece(QStringLiteral("left"), 0).value(QStringLiteral("count")).toInt(), 1);
      QVERIFY(token(piece(QStringLiteral("left"), 1).value(QStringLiteral("first")).toInt()).value(QStringLiteral("icon")).toBool());
      QVERIFY(QRegularExpression{QStringLiteral("^\\d+:\\d+$")}.match(token(piece(QStringLiteral("right"), 0).value(QStringLiteral("first")).toInt()).value(QStringLiteral("text")).toString()).hasMatch());
      shoot(QStringLiteral("editor-status"));

      // A line that opens with the name of the mode writes it in the theme's color for the mode,
      // and one that opens with something else names no mode.
      const auto lines = test::visualItems(*window_->contentItem(), QStringLiteral("editorStatusLine"));

      QCOMPARE(lines.size(), std::size_t{1});
      QTRY_COMPARE_WITH_TIMEOUT(lines.front()->property("modeToken").toInt(), 0, runtime_wait_ms);
      view->send(QStringLiteral("<Cmd>lua vim.o.statusline = ' main %= NORMAL %l:%c '<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(lines.front()->property("modeToken").toInt(), -1, runtime_wait_ms);
      view->send(QStringLiteral("<Cmd>set laststatus& statusline&<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(!status().value(QStringLiteral("visible")).toBool(), runtime_wait_ms);

      // Neovim's tab pages are a strip of the window's own once there is more than one.
      // The buffer of the first has changes whatever the run showed in it.
      view->send(QStringLiteral("<Cmd>lua vim.diagnostic.set(vim.api.nvim_create_namespace('telar-test'), 0, {{lnum = 0, col = 0, message = 'a warning', severity = vim.diagnostic.severity.WARN}}, {virtual_text = false, signs = false, underline = false})<CR>"));
      view->send(QStringLiteral("<Cmd>setlocal modified | tabnew<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(view->tabline().value(QStringLiteral("tabs")).toList().size(), 2, runtime_wait_ms);
      // The first shows changes that were never written, and says so; the new one has nothing to write.
      const auto unwritten = [&](int tab) {
        return view->tabline().value(QStringLiteral("tabs")).toList().value(tab).toMap().value(QStringLiteral("modified")).toBool();
      };

      QTRY_VERIFY_WITH_TIMEOUT(unwritten(0) && !unwritten(1), runtime_wait_ms);
      // And how many warnings and errors each has.
      const auto diagnosed = [&](int tab) {
        return view->tabline().value(QStringLiteral("tabs")).toList().value(tab).toMap().value(QStringLiteral("diagnostics")).toInt();
      };

      QTRY_VERIFY_WITH_TIMEOUT(diagnosed(0) == 1 && diagnosed(1) == 0, runtime_wait_ms);
      shoot(QStringLiteral("editor-tabs"));

      // The picker lists what the runtime finds under the editor's directory, and opens what is
      // chosen. Its list, its query and its keys are the window's; the preview is a float of
      // Neovim's own, in the room the picker leaves for it.
      {
        const auto rows = [&] {
          return view->picker().value(QStringLiteral("rows")).toList();
        };
        const auto names = [&] {
          QStringList found;

          for (const auto& row : rows()) {
            found.append(row.toMap().value(QStringLiteral("name")).toString());
          }

          return found;
        };

        const auto floats = [&] {
          int count = 0;

          for (const auto& grid : view->editorState()->grids) {
            count += grid->placement == application::nvim::NvimPlacement::floating ? 1 : 0;
          }

          return count;
        };
        const auto before = floats();

        const auto said = [&] {
          QStringList texts;

          for (const auto& item : view->messages().value(QStringLiteral("items")).toList()) {
            texts.append(item.toMap().value(QStringLiteral("text")).toString());
          }

          return texts.join(QStringLiteral(" | "));
        };

        // A directory of its own, so the search reads three files wherever the test runs. A
        // run that takes pictures lists a real source file there.
        const auto source_file = qEnvironmentVariable("TELAR_EDITOR_SHOT_FILE");
        const auto body = shots.isEmpty() || source_file.isEmpty() ? QStringLiteral("['void draw();']") : QStringLiteral("readfile('%1')").arg(source_file);

        view->send(QStringLiteral("<Cmd>call mkdir('telar-picker', 'p') | cd telar-picker | call writefile(['// first', '// the needle is here'] + %1, 'frames.cpp') | call writefile(['// screen'], 'screen.cpp') | call writefile(['// redraw'], 'redraw.cpp')<CR>").arg(body));
        QTRY_VERIFY2_WITH_TIMEOUT(toQString(firstPane()->cwd).endsWith(QStringLiteral("/telar-picker")), qPrintable(toQString(firstPane()->cwd) + QLatin1Char('\n') + shown() + QLatin1String(" messages: ") + said()), runtime_wait_ms);
        // A repository where one file is committed and changed since, one is committed as it is
        // and one was never added: the picker says what git holds of each.
        const bool versioned = !QStandardPaths::findExecutable(QStringLiteral("git")).isEmpty();

        if (versioned) {
          view->send(QStringLiteral("<Cmd>call system('export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 && git init -q && git add screen.cpp redraw.cpp && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm first') | call writefile(['// screen', '// changed'], 'screen.cpp')<CR>"));
        }

        // Two of the files open in the editor, the one edited last of them screen.cpp.
        view->send(QStringLiteral("<Cmd>edit redraw.cpp | edit screen.cpp<CR>"));
        view->send(QStringLiteral("<Cmd>Telar files<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(view->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
        QCOMPARE(view->picker().value(QStringLiteral("source")).toString(), QStringLiteral("files"));
        // Without a query, what the directory holds: the files open first, the one being
        // edited last of them, each group titled.
        const auto sections = [&] {
          QStringList found;

          for (const auto& row : rows()) {
            found.append(row.toMap().value(QStringLiteral("section")).toString());
          }

          return found;
        };

        QTRY_VERIFY2_WITH_TIMEOUT(names() == (QStringList{QStringLiteral("redraw.cpp"), QStringLiteral("screen.cpp"), QStringLiteral("frames.cpp")}), qPrintable(names().join(QLatin1Char(' '))), runtime_wait_ms);
        QCOMPARE(sections(), (QStringList{QStringLiteral("Open"), QStringLiteral("Open"), QStringLiteral("Files")}));
        if (versioned) {
          const auto mark = [&](const QString& name) {
            for (const auto& row : rows()) {
              if (row.toMap().value(QStringLiteral("name")).toString() == name) {
                return row.toMap().value(QStringLiteral("badge")).toString();
              }
            }

            return QStringLiteral("absent");
          };

          // An open file is marked as the one being edited, not by git.
          QTRY_COMPARE_WITH_TIMEOUT(mark(QStringLiteral("frames.cpp")), QStringLiteral("U"), runtime_wait_ms);
          QCOMPARE(mark(QStringLiteral("screen.cpp")), QStringLiteral("current"));
          QCOMPARE(mark(QStringLiteral("redraw.cpp")), QString{});
        }

        shoot(QStringLiteral("editor-picker-browse"));

        view->searchPicker(QStringLiteral("fram"));
        QTRY_COMPARE_WITH_TIMEOUT(names(), QStringList{QStringLiteral("frames.cpp")}, runtime_wait_ms);
        // The preview is a float of the editor over the cells the picker leaves it, and none
        // of it lies past them.
        QTRY_COMPARE_WITH_TIMEOUT(floats(), before + 1, runtime_wait_ms);
        const auto pickers = test::visualItems(*window_->contentItem(), QStringLiteral("editorPicker"));

        QVERIFY(!pickers.empty());
        const auto room = pickers.front()->property("previewArea").toRectF();

        int inside = 0;

        // A float that reaches into the preview's room is the preview, whole inside it.
        for (const auto& grid : view->editorState()->grids) {
          if (grid->placement == application::nvim::NvimPlacement::floating) {
            const QRectF cells{grid->column * view->cellWidth(), grid->row * view->cellHeight(), grid->width * view->cellWidth(), grid->height * view->cellHeight()};

            if (!room.intersects(cells)) {
              continue;
            }

            QVERIFY2(room.contains(cells), qPrintable(QStringLiteral("preview %1,%2 %3x%4 past %5,%6 %7x%8").arg(cells.x()).arg(cells.y()).arg(cells.width()).arg(cells.height()).arg(room.x()).arg(room.y()).arg(room.width()).arg(room.height())));
            // The float holds the whole cells of the room, which the pane draws it at the corner
            // of: it fills the room but for less than a cell on each side.
            QVERIFY2(cells.x() - room.x() < view->cellWidth() && cells.y() - room.y() < view->cellHeight(), qPrintable(QStringLiteral("preview at %1,%2, room at %3,%4").arg(cells.x()).arg(cells.y()).arg(room.x()).arg(room.y())));
            QVERIFY2(room.right() - cells.right() < 2 * view->cellWidth() && room.bottom() - cells.bottom() < 2 * view->cellHeight(), qPrintable(QStringLiteral("preview %1x%2 in room %3x%4").arg(cells.width()).arg(cells.height()).arg(room.width()).arg(room.height())));
            ++inside;
          }
        }

        QCOMPARE(inside, 1);
        if (!shots.isEmpty()) {
          QTest::qWait(250);
        }

        shoot(QStringLiteral("editor-picker"));
        if (!QStandardPaths::findExecutable(QStringLiteral("rg")).isEmpty()) {
          view->pick(QStringLiteral("text"));
          QTRY_COMPARE_WITH_TIMEOUT(view->picker().value(QStringLiteral("source")).toString(), QStringLiteral("text"), runtime_wait_ms);
          view->searchPicker(QStringLiteral("needle is"));
          QTRY_VERIFY_WITH_TIMEOUT(rows().size() == 1 && rows().first().toMap().value(QStringLiteral("line")).toInt() == 2, runtime_wait_ms);
          QCOMPARE(rows().first().toMap().value(QStringLiteral("text")).toString(), QStringLiteral("// the needle is here"));
          // What the query matched is marked in the line, and only that.
          QStringList matched;

          for (const auto& run : rows().first().toMap().value(QStringLiteral("textRuns")).toList()) {
            if (run.toMap().value(QStringLiteral("bold")).toBool()) {
              matched.append(run.toMap().value(QStringLiteral("text")).toString());
            }
          }

          QCOMPARE(matched, QStringList{QStringLiteral("needle is")});
          shoot(QStringLiteral("editor-picker-text"));
        }

        view->acceptPicker(0);
        QTRY_VERIFY_WITH_TIMEOUT(!view->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("the needle is here")), qPrintable(shown()), runtime_wait_ms);
        QTRY_COMPARE_WITH_TIMEOUT(floats(), before, runtime_wait_ms);
        view->send(QStringLiteral("<Cmd>bwipeout! | silent! bwipeout! redraw.cpp screen.cpp | cd ..<CR>"));
      }

      // A run that takes pictures of a repository of the person's, TELAR_EDITOR_SHOT_ROOT, shows
      // the picker on it: with nothing typed, then searching TELAR_EDITOR_SHOT_QUERY.
      if (const auto shot_root = qEnvironmentVariable("TELAR_EDITOR_SHOT_ROOT"); !shots.isEmpty() && !shot_root.isEmpty()) {
        const auto rows = [&] {
          return view->picker().value(QStringLiteral("rows")).toList();
        };

        view->send(QStringLiteral("<Cmd>silent cd %1 | silent! edit %2<CR>").arg(shot_root, qEnvironmentVariable("TELAR_EDITOR_SHOT_OPEN")));
        view->send(QStringLiteral("<Cmd>Telar files<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(view->picker().value(QStringLiteral("open")).toBool() && rows().size() > 3, runtime_wait_ms);
        QTest::qWait(400);
        shoot(QStringLiteral("editor-picker-repo-browse"));
        view->searchPicker(qEnvironmentVariable("TELAR_EDITOR_SHOT_QUERY", QStringLiteral("runtime")));
        QTRY_VERIFY_WITH_TIMEOUT(!view->picker().value(QStringLiteral("loading")).toBool() && rows().size() > 3, runtime_wait_ms);
        QTest::qWait(400);
        shoot(QStringLiteral("editor-picker-repo-search"));
        view->closePicker();
        QTRY_VERIFY_WITH_TIMEOUT(!view->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
        view->send(QStringLiteral("<Cmd>silent! %bwipeout! | silent cd -<CR>"));
      }

      // A scroll slides the rows to their places: the grid clips itself while they travel, and
      // comes to rest with the rows Neovim has.
      {
        const auto sliding = [&] {
          QList<QQuickItem*> pending{view};

          while (!pending.isEmpty()) {
            auto* item = pending.takeLast();
            if (QByteArrayView{item->metaObject()->className()}.endsWith("NvimGridItem") && item->clip()) {
              return true;
            }

            pending.append(item->childItems());
          }

          return false;
        };

        view->send(QStringLiteral("<Cmd>call setline(1, map(range(1, 300), 'printf(\"row %d\", v:val)'))<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(shown().contains(QStringLiteral("row 12")), runtime_wait_ms);
        // Whatever the window's size, the buffer is longer than it.
        QVERIFY(!sliding() && !shown().contains(QStringLiteral("row 300")));
        const auto moves = [&] {
          QString text;

          for (const auto& grid : view->editorState()->grids) {
            text += QStringLiteral("grid %1 %2x%3 placement %4 moved %5 kept %6; ").arg(grid->id).arg(grid->screen.columns()).arg(grid->screen.rows()).arg(static_cast<int>(grid->placement)).arg(grid->departed.moved).arg(grid->departed.count);
          }

          return text + shown().left(200);
        };
        // A scroll the window is sent as a move of the rows it has slides; one it is sent whole,
        // because it had not applied the frame before, arrives at once. A window that keeps up
        // is sent moves: scrolling down and back up, one of them slides.
        constexpr int slide_wait_ms = 1500;
        constexpr int attempts = 8;
        bool slid = false;

        for (int attempt = 0; attempt < attempts && !slid; ++attempt) {
          view->send(attempt % 2 == 0 ? QStringLiteral("<C-d>") : QStringLiteral("<C-u>"));
          slid = QTest::qWaitFor(sliding, slide_wait_ms);
          if (slid) {
            shoot(QStringLiteral("editor-scrolling"));
          }

          QTRY_VERIFY_WITH_TIMEOUT(!sliding(), runtime_wait_ms);
        }

        QVERIFY2(slid, qPrintable(moves()));
        view->send(QStringLiteral("gg<C-d>"));
        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("row 40")) && !sliding(), qPrintable(shown()), runtime_wait_ms);
        view->send(QStringLiteral("<Cmd>bwipeout!<CR>"));
      }

#ifdef TELAR_GUI_CUSTOM_LINK_HOST
      // A link opened in the editor opens where this window is: `gx` on a URL reaches the
      // window's opener, which a build with a link host of its own records in place of the
      // host's browser.
      {
        const RecordedLinks recorder{directory_.filePath(QStringLiteral("editor links.txt"))};

        view->send(QStringLiteral("<Cmd>enew! | call setline(1, 'see https://example.test/docs for more') | call cursor(1, 8)<CR>"));
        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("example.test")), qPrintable(shown()), runtime_wait_ms);
        view->send(QStringLiteral("gx"));
        QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{QStringLiteral("https://example.test/docs")}), runtime_wait_ms);
        view->send(QStringLiteral("<Cmd>bwipeout!<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(!shown().contains(QStringLiteral("example.test")), runtime_wait_ms);
      }
#endif

      // The colorscheme is the window's theme: another preset reaches Neovim at once, and what
      // Neovim colors itself, the line of the cursor here, is drawn in the new colors. A run
      // that takes pictures takes one with the other preset.
      {
        const auto pixelOfRow = [&](int row) {
          const auto point = view->mapToScene({view->width() / 2, (row + 0.5) * view->cellHeight()}).toPoint();

          return window_->grabWindow().pixel(point);
        };

        view->send(QStringLiteral("<Cmd>enew! | setlocal cursorline | call setline(1, ['const value = 1', '', '']) | call cursor(1, 1)<CR>"));
        QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("const value")), qPrintable(shown()), runtime_wait_ms);
        QTRY_VERIFY2_WITH_TIMEOUT(pixelOfRow(0) != pixelOfRow(2), "the cursor's line has a color of Neovim's own", runtime_wait_ms);

        const auto line = pixelOfRow(0);
        const QTemporaryDir directory;
        const auto path = directory.filePath(QStringLiteral("config.lua"));

        // The other preset: the one the case does not run with.
        writeTestFile(path, preset == QStringLiteral("vesper") ? "return {api_version=2,theme='zenburn'}" : "return {api_version=2,theme='vesper'}");
        const auto restored = qScopeGuard([&] {
          client_->loadConfiguration(qEnvironmentVariableIsSet("TELAR_EDITOR_PRESET") ? preset_directory.filePath(QStringLiteral("config.lua")) : QString{}, {}, {});
        });

        client_->loadConfiguration(path, {}, {});
        QCOMPARE(client_->status()->error(), QString{});
        QTRY_VERIFY2_WITH_TIMEOUT(pixelOfRow(0) != line && pixelOfRow(0) != pixelOfRow(2), "the other preset did not reach the editor's own colors", runtime_wait_ms);
        // The picture is of a real file, when the run was given one.
        if (const auto file = qEnvironmentVariable("TELAR_EDITOR_SHOT_FILE"); !shots.isEmpty() && !file.isEmpty()) {
          view->send(QStringLiteral("<Cmd>edit! %1<CR>").arg(file));
          QTRY_VERIFY_WITH_TIMEOUT(!shown().contains(QStringLiteral("const value")), runtime_wait_ms);
        }

        shoot(QStringLiteral("editor-preset"));
        view->send(QStringLiteral("<Cmd>bwipeout!<CR>"));
      }

      QCOMPARE(client_->status()->error(), QString{});
      QCOMPARE(errors_, QString{});
    }

    // The theme picker dresses the window in each theme it focuses and puts the window's theme back
    // on escape. Choosing one saves it for every window and runs the configured command with its
    // name; a window follows the saved choice when another one changes it, and the configuration's
    // slot forgets it. With TELAR_THEME_PICKER_SHOT naming a directory, each step is saved there.
    [[qt::slot]] void themePickerPreviewsChoosesAndReverts() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const QTemporaryDir directory;
      QVERIFY(directory.isValid());
      const auto cleanup = qScopeGuard([this] {
        client_->themes()->cancel();
        client_->loadConfiguration({}, {}, {});
      });
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto choice = directory.filePath(QStringLiteral("state/telar/theme"));
      const auto applied = directory.filePath(QStringLiteral("applied"));
      writeTestFile(path, qPrintable(QStringLiteral(R"(
      return {api_version=2,theme='zenburn',
        themes={['osaka-jade']={base='vesper',colors={accent='#a8c98c'},terminal={background='#111c18',foreground='#d1d1cf'}}},
        client={theme_picker={on_select={'/bin/sh','-c','printf %s "$1" > "$2"','theme','{}','%1'}}}}
    )")
                                  .arg(applied)));
      client_->loadConfiguration(path, {}, {}, {}, choice);
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto configured = client_->configuration().theme;
      const auto osaka = themeRgb(ThemeRgb{17, 28, 24});
      const auto shot = qEnvironmentVariable("TELAR_THEME_PICKER_SHOT");
      int shots = 0;
      const auto save = [&](const QString& name) {
        if (!shot.isEmpty()) {
          // The slices settle in 180 ms.
          constexpr int settle_ms = 400;

          QTest::qWait(settle_ms);
          QVERIFY(window_->grabWindow().save(QDir{shot}.filePath(QStringLiteral("%1-%2.png").arg(++shots, 2, 10, QLatin1Char('0')).arg(name))));
        }
      };
      // Saved at the size of a laptop's window, with a pane that shows the terminal's colors.
      const auto original_size = window_->size();
      const auto restore = qScopeGuard([&] {
        window_->resize(original_size);
      });

      if (!shot.isEmpty()) {
        constexpr int shot_width = 1440;
        constexpr int shot_height = 900;
        const auto sample = directory.filePath(QStringLiteral("sample.sh"));

        window_->showNormal();
        window_->resize(shot_width, shot_height);
        QTRY_COMPARE(window_->size(), QSize(shot_width, shot_height));
        writeTestFile(sample, R"(c() { printf '\033[%sm%s\033[0m' "$1" "$2"; }
p() { c 34 '~/src/telar'; printf ' '; c 35 'main'; printf ' '; c 32 '>'; printf ' %s\n' "$1"; }
clear
p 'git log --oneline -3'
c 33 '17bb5c5e2'; printf ' Release 0.0.3\n'
c 33 'f3b763b10'; printf ' Pass clang-tidy on the merged fixes\n'
c 33 'cf0e335f3'; printf ' Pass the lifetime checks\n'
p 'just domain-test runtime.terminal'
printf ' '; c 92 PASS; printf ' runtime.terminal.grid.resize     '; c 90 '12 ms'; printf '\n'
printf ' '; c 92 PASS; printf ' runtime.terminal.osc.palette     '; c 90 ' 4 ms'; printf '\n'
printf ' '; c 91 FAIL; printf ' runtime.terminal.osc.title       '; c 90 ' 7 ms'; printf '\n'
printf '   '; c 31 'expected "build" got ""'; printf '\n'
p 'ls src'
c 94 cli; printf '  '; c 94 gateway; printf '  '; c 94 gui; printf '  '; c 94 runtime; printf '  '; c 96 CMakeLists.txt; printf '\n'
for i in 0 1 2 3 4 5 6 7; do printf '\033[4%sm    ' "$i"; done; printf '\033[0m\n'
for i in 0 1 2 3 4 5 6 7; do printf '\033[10%sm    ' "$i"; done; printf '\033[0m\n'
)");
        QVERIFY(client_->terminals()->input(firstPane()->id, QStringLiteral("sh '%1'\r").arg(sample).toUtf8()));
        QTRY_VERIFY_WITH_TIMEOUT(screenText(firstPane()->screen).contains(QStringLiteral("CMakeLists.txt")), runtime_wait_ms);
      }

      auto* picker = client_->themes();
      const auto type = [this](const char* text) {
        for (const auto* character = text; *character != '\0'; ++character) {
          telar::qt::test::keyClick(window_, *character);
        }
      };
      const auto focusedName = [&] {
        return picker->themes().at(picker->focus()).toMap().value(QStringLiteral("name")).toString();
      };

      save(QStringLiteral("window"));
      client_->commands()->execute(window_actions::Action::theme_picker);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::themes);
      QVERIFY(picker->isOpen());
      QCOMPARE(picker->focus(), 0);
      QCOMPARE(picker->themes().size(), qsizetype{21});
      auto* overlay = test::visualItems(*window_->contentItem(), QStringLiteral("themePickerOverlay")).value(0);
      QVERIFY(overlay != nullptr);
      QTRY_VERIFY(overlay->isVisible() && overlay->hasActiveFocus());
      save(QStringLiteral("picker"));

      // Each focused theme dresses the window at once; escape puts its own theme back.
      type("tok");
      QCOMPARE(focusedName(), QStringLiteral("tokyo-night"));
      QTRY_VERIFY(client_->configuration().theme != configured);
      save(QStringLiteral("preview-tokyo-night"));
      telar::qt::test::keyClick(window_, Qt::Key_Right);
      QCOMPARE(focusedName(), QStringLiteral("transylvania"));
      save(QStringLiteral("preview-transylvania"));
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::none);
      QVERIFY(client_->configuration().theme == configured);
      QVERIFY(!QFileInfo::exists(choice));

      // Choosing a theme keeps it, saves it for every window and runs on_select with its name.
      client_->commands()->execute(window_actions::Action::theme_picker);
      type("osa");
      QCOMPARE(focusedName(), QStringLiteral("osaka-jade"));
      save(QStringLiteral("preview-osaka-jade"));
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::none);
      QVERIFY(client_->configuration().theme.background == osaka);
      QCOMPARE(QFile::permissions(choice), QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ReadUser | QFileDevice::WriteUser);
      QVERIFY(readTestFile(choice).startsWith("osaka-jade\n"));
      QTRY_COMPARE_WITH_TIMEOUT(readTestFile(applied), QByteArray{"osaka-jade"}, runtime_wait_ms);
      save(QStringLiteral("chosen-osaka-jade"));

      // Another window forgot the choice: this one follows it.
      QVERIFY(QFile::remove(choice));
      QTRY_VERIFY_WITH_TIMEOUT(client_->configuration().theme == configured, runtime_wait_ms);

      // The configuration's slot forgets a choice.
      client_->commands()->execute(window_actions::Action::theme_picker);
      type("osa");
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY(QFileInfo::exists(choice));
      client_->commands()->execute(window_actions::Action::theme_picker);
      QCOMPARE(focusedName(), QStringLiteral("osaka-jade"));
      telar::qt::test::keyClick(window_, Qt::Key_Home);
      QCOMPARE(picker->focus(), 0);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QVERIFY(!QFileInfo::exists(choice));
      QVERIFY(client_->configuration().theme == configured);
      QCOMPARE(client_->status()->error(), QString{});
    }

    // The monitor lists every process its runtime reads, says which ones telar runs, and shows the
    // detail of the one selected; with TELAR_MONITOR_SHOT set, the window as it shows them is saved
    // there, and its tree and owner listings beside it.
    [[qt::slot]] void monitorListsTheRuntimeProcesses() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* monitor = client_->monitor();
      const auto shot = qEnvironmentVariable("TELAR_MONITOR_SHOT");
      const auto save = [&](const QString& suffix) {
        if (!shot.isEmpty()) {
          // The table measures itself after the frame that resized it.
          constexpr int settle_ms = 200;

          QTest::qWait(settle_ms);
          QVERIFY(window_->grabWindow().save(suffix.isEmpty() ? shot : QString{shot}.replace(QStringLiteral(".png"), suffix + QStringLiteral(".png"))));
        }
      };
      const auto record = [&](int row) {
        return monitor->rows()->index(row, 0).data(ListModel::record_role).toMap();
      };

      client_->commands()->execute(window_actions::Action::monitor);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::monitor);
      QVERIFY(monitor->available());
      QTRY_VERIFY_WITH_TIMEOUT(monitor->rows()->rowCount() > 1 && record(0).value(QStringLiteral("kind")) == QStringLiteral("process"), runtime_wait_ms);
      QVERIFY(monitor->view().value(QStringLiteral("all")).toInt() > 1);

      // The pane's shell is telar's, and the scope of telar's processes lists only those.
      const auto owned = [&] {
        for (int row = 0; row < monitor->rows()->rowCount(); ++row) {
          if (record(row).value(QStringLiteral("owner")).toString() != QStringLiteral("owned") && record(row).value(QStringLiteral("owner")).toString() != QStringLiteral("inherited")) {
            return false;
          }
        }

        return monitor->rows()->rowCount() > 0;
      };

      // A program the pane runs as claude is an agent, and what it runs is the agent's.
      const QTemporaryDir directory;
      const auto agent = directory.filePath(QStringLiteral("claude"));
      const auto pane_id = firstPane()->id;
      const auto agents = [&] {
        return monitor->view().value(QStringLiteral("agents")).toInt();
      };

      QVERIFY(directory.isValid() && QFile::link(QStringLiteral("/bin/sh"), agent));
      QVERIFY(client_->terminals()->input(pane_id, QStringLiteral("'%1' -c 'sleep 60; true'\r").arg(agent).toUtf8()));
      monitor->setScope(QStringLiteral("telar"));
      QTRY_VERIFY_WITH_TIMEOUT(agents() >= 2 && owned() && monitor->rows()->rowCount() >= 5, runtime_wait_ms);

      // The agent's detail names its parents, up to the pane's shell.
      int agent_row = 0;

      while (agent_row < monitor->rows()->rowCount() && !record(agent_row).value(QStringLiteral("cells")).toStringList().value(1).contains(QStringLiteral("claude"))) {
        ++agent_row;
      }

      QVERIFY(agent_row < monitor->rows()->rowCount());
      const auto chosen = record(agent_row).value(QStringLiteral("pid")).toInt();

      monitor->selectRow(agent_row);
      QTRY_COMPARE_WITH_TIMEOUT(monitor->detail().value(QStringLiteral("pid")).toInt(), chosen, runtime_wait_ms);
      QVERIFY(monitor->detail().value(QStringLiteral("lineage")).toString() != QStringLiteral("none"));
      save({});

      // A tree lists each process under its parent, the agent's child under the agent.
      monitor->setLayout(QStringLiteral("tree"));
      QTRY_VERIFY_WITH_TIMEOUT(monitor->view().value(QStringLiteral("layout")).toString() == QStringLiteral("tree") && record(0).value(QStringLiteral("foldable")).toBool(), runtime_wait_ms);
      save(QStringLiteral("-tree"));

      // An owner listing puts a title before each group.
      monitor->setLayout(QStringLiteral("owner"));
      QTRY_COMPARE_WITH_TIMEOUT(record(0).value(QStringLiteral("kind")).toString(), QStringLiteral("group"), runtime_wait_ms);
      save(QStringLiteral("-owner"));

      QVERIFY(client_->terminals()->input(pane_id, QByteArrayLiteral("\x03")));
      QTRY_COMPARE_WITH_TIMEOUT(agents(), 0, runtime_wait_ms);
      monitor->setScope(QStringLiteral("all"));
      monitor->setLayout(QStringLiteral("flat"));
      monitor->close();
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::none);
    }

    // The explorer lists a directory of the runtime's machine as a tree, says what git holds of it,
    // and writes a rename as a plan the runtime applies and takes back; with TELAR_EXPLORER_SHOTS
    // set to a directory, the window at each step is saved there.
    // The editor and the explorer know of each other, through a Neovim that runs: a row marks
    // the file a buffer shows, apart while it has changes not written, and the plan warns of
    // them; `:Telar explore` shows that file in the explorer; a file the explorer renames is
    // followed by its buffer, with its changes; and the focus leaves the editor's last window
    // for the pane the explorer stands as.
    // A review in an editor: the window draws an agent's draft in a panel beside the code, as a
    // card whose Markdown is a document, with a button for each key that acts on it, at the height
    // of its lines as they scroll; the palette and the explorer list it. With TELAR_REVIEW_SHOTS set to a directory, the window is saved
    // there at each step.
    [[qt::slot]] void reviewCardMarkdown() {
      if (!QCoreApplication::arguments().contains(QStringLiteral("reviewCardMarkdown"))) {
        QSKIP("Runs when asked for by its name, as the test gui-quick-explorer does");
      }

      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty() || QStandardPaths::findExecutable(QStringLiteral("git")).isEmpty()) {
        QSKIP("Neovim or git is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* explorer = client_->explorer();
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const auto shots = qEnvironmentVariable("TELAR_REVIEW_SHOTS");
      const auto fixture = QFileInfo{directory_.path()}.canonicalFilePath() + QStringLiteral("/review");
      const auto worktree = fixture + QStringLiteral("/fix-scrollback");
      const QTemporaryDir preset_directory;
      const auto original_size = window_->size();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (explorer->showing()) {
          explorer->close();
        }

        window_->resize(original_size);

        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }

        if (qEnvironmentVariableIsSet("TELAR_EDITOR_PRESET")) {
          client_->loadConfiguration({}, {}, {});
        }

        static_cast<void>(QDir{fixture}.removeRecursively());
      });

      // As the editor's case: its pictures are of a preset, kept with the editor's. Wide enough
      // for the threads' panel to stand beside 80 columns of code.
      loadEditorPreset(preset_directory);
      window_->resize(1492, 917);
      // The machine has the name its user gave it, whatever the host that runs the test is called.
      const auto profiles_path = directory_.filePath(QStringLiteral("machines.json"));
      const auto profiles_restored = qScopeGuard([&] {
        static_cast<void>(QFile::remove(profiles_path));
        client_->roster()->openProfiles(profiles_path);
      });

      writeTestFile(profiles_path, R"({"version":1,"local_label":"macbook","machines":[]})");
      QVERIFY(QFile::setPermissions(profiles_path, QFile::ReadOwner | QFile::WriteOwner));
      client_->roster()->openProfiles(profiles_path);
      const auto shoot = [&](const QString& name) {
        if (shots.isEmpty()) {
          return;
        }

        QTest::qWait(400);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(QDir{shots}.filePath(name + QStringLiteral(".png"))));
      };
      // `telar WORDS` in the worktree; what it prints goes to `output`.
      const auto telar = [&](const QStringList& words, QByteArray& output) {
        runTelar(worktree, words, output);
      };

      // The repository of the review's tests, and an agent's finding on two lines of its first
      // hunk: a blocker, with a suggestion.
      buildReviewFixture(fixture);
      if (QTest::currentTestFailed()) {
        return;
      }

      QByteArray listed;
      QByteArray commented;

      telar({QStringLiteral("review"), QStringLiteral("--json")}, listed);
      const auto change_set = QJsonDocument::fromJson(listed).object();
      const auto hunk = change_set.value(QStringLiteral("hunks")).toArray().first().toObject();
      const auto start = hunk.value(QStringLiteral("new_start")).toInt();
      const auto place = hunk.value(QStringLiteral("path")).toString() + QStringLiteral(":%1-%2").arg(start + 2).arg(start + 3);

      telar({QStringLiteral("review"), QStringLiteral("comment"), place, QStringLiteral("> [!CAUTION]\n> **Bounds**: `trim` must keep the cursor line.\n\n- check `size` first\n- then the [ring's notes](https://example.com/ring)\n\n| count | keeps |\n|---|---|\n| `< size_` | the rest |\n| `>= size_` | none |\n\n- [x] trim tested\n- [ ] wrap tested\n\n```cpp\nif (count > size_) return \"too many\"; // keep it\n```\n\n```suggestion\n      const auto dropped = count < size_ ? count : size_;\n      head_ = (head_ + dropped) % capacity_;\n      size_ -= dropped;\n```")}, commented);

      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // The threads of the file the editor shows, each with its cards.
      const auto threads = [&] {
        const auto* view = editorView();

        return view == nullptr ? QVariantList{} : view->property("threads").toList();
      };
      // Where a thread's lines are on screen, in the editor's pixels; empty while none shows.
      const auto placeOf = [&](std::uint64_t id) {
        const auto* view = editorView();

        return view == nullptr ? QRectF{} : view->property("places").toMap().value(QString::number(id)).toRectF();
      };

      client_->commands()->execute(window_actions::Action::explorer);
      QTRY_VERIFY_WITH_TIMEOUT(explorer->showing(), runtime_wait_ms);
      explorer->run(QStringLiteral("e ") + worktree);
      explorer->run(QStringLiteral("changes"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->rows(0)->rowCount() > 1, runtime_wait_ms);
      explorer->type(QStringLiteral("gr"));
      QTRY_VERIFY2_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, qPrintable(client_->status()->error() + errors_), runtime_wait_ms);
      opened = true;
      explorer->close();
      QTRY_VERIFY2_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), qPrintable(client_->status()->error() + errors_), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>set noswapfile<CR>"));

      // The agent's draft beside its lines, the sign of its thread on them.
      // Every row the editor shows, for a failure to say what it shows.
      const auto shown = [&] {
        QString text;
        const auto* view = editorView();
        const auto* editor = view == nullptr ? nullptr : view->editorState();

        if (editor != nullptr) {
          for (const auto& grid : editor->grids) {
            text += screenText(grid->screen) + QLatin1Char('\n');
          }
        }

        return text;
      };

      QTRY_VERIFY2_WITH_TIMEOUT(!threads().isEmpty(), qPrintable(client_->status()->error() + errors_ + shown()), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(editorView()->tabline().value(QStringLiteral("tabs")).toList().size(), 1, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(editorView()->tabline().value(QStringLiteral("buffers")).toList().size(), change_set.value(QStringLiteral("files")).toArray().size(), runtime_wait_ms);

      const auto card = threads().first().toMap().value(QStringLiteral("cards")).toList().first().toMap();

      QCOMPARE(card.value(QStringLiteral("state")).toString(), QStringLiteral("draft"));
      QVERIFY2(!card.value(QStringLiteral("plain")).toBool(), "the comment's Markdown is a document");
      QCOMPARE(card.value(QStringLiteral("severity")).toString(), QStringLiteral("blocker"));
      QVERIFY2(card.value(QStringLiteral("removed")).toString().contains(QStringLiteral("head_ = (head_ + (count < size_")), "the card shows the lines the suggestion replaces");
      QTRY_VERIFY_WITH_TIMEOUT(!test::visualItems(*window_->contentItem(), QStringLiteral("reviewCardAction_accept")).empty(), runtime_wait_ms);
      QVERIFY(!test::visualItems(*window_->contentItem(), QStringLiteral("reviewCardAction_apply")).empty());
      QTRY_VERIFY_WITH_TIMEOUT(!test::visualItems(*window_->contentItem(), QStringLiteral("reviewSuggestion")).empty(), runtime_wait_ms);
      // Its fenced C++ comes in the theme's syntax colours.
      const auto code = test::visualItems(*window_->contentItem(), QStringLiteral("documentCode"));

      QVERIFY(std::ranges::any_of(code, [](const QQuickItem* item) {
        return item->property("text").toString().contains(QStringLiteral("<span style=\"color:"));
      }));
      QVERIFY(!test::visualItems(*window_->contentItem(), QStringLiteral("reviewCardSeverity")).empty());
      // No row of the code's is a header or a card: the panel stands beside the code.
      const auto* panel = test::visualItems(*window_->contentItem(), QStringLiteral("reviewPanel")).value(0);

      QVERIFY(panel != nullptr && panel->isVisible());
      QVERIFY2(panel->mapRectToScene(panel->boundingRect()).left() >= editorView()->mapRectToScene(editorView()->boundingRect()).right() - 1, "the panel does not cover the code");
      QVERIFY2(!shown().contains(QStringLiteral("@@")), qPrintable(shown()));
      // Its body is drawn by the document's own blocks: the alert, the list and its tasks, the
      // table and the code.
      QStringList kinds;

      for (const auto* block : test::visualItems(*window_->contentItem(), QStringLiteral("reviewCardBlock"))) {
        const auto record = block->property("modelData").toMap();

        kinds.append(record.value(QStringLiteral("kind")).toString() + QLatin1Char(':') + record.value(QStringLiteral("callout")).toString() + QLatin1Char(':') + record.value(QStringLiteral("marker")).toString());
      }

      QVERIFY2(kinds.contains(QStringLiteral("paragraph:caution:")) && kinds.contains(QStringLiteral("table::")) && kinds.contains(QStringLiteral("code::")), qPrintable(kinds.join(QLatin1Char(' '))));
      QVERIFY2(kinds.contains(QStringLiteral("paragraph::☑")) && kinds.contains(QStringLiteral("paragraph::☐")), qPrintable(kinds.join(QLatin1Char(' '))));
      shoot(QStringLiteral("review-editor"));
      // The status line names the function the hunk is in, as the fold above it does.
      QTRY_VERIFY2_WITH_TIMEOUT(shown().split(QLatin1Char('\n')).filter(QStringLiteral("NORMAL")).join(QString{}).contains(QStringLiteral("Ring")), qPrintable(shown()), runtime_wait_ms);
      // Each fold says how many lines it holds: no indent guide covers its text.
      QVERIFY2(shown().count(QStringLiteral("⋯ ")) >= 2 && !shown().contains(QStringLiteral("│ unchanged lines")), qPrintable(shown()));

      // With TELAR_EDITOR_METRICS set to a file, how long `j` and `k` take from the view to the
      // frame that shows them in the review's buffer, and in the same file outside the review.
      if (const auto metrics = qEnvironmentVariable("TELAR_EDITOR_METRICS"); !metrics.isEmpty()) {
        constexpr int samples = 400;
        auto* view = editorView();
        const auto measure = [&] {
          QList<qint64> elapsed;

          for (int index = 0; index < samples; ++index) {
            const auto before = view->editorState()->frame;
            const QChar key = index % 12 < 6 ? QLatin1Char('j') : QLatin1Char('k');
            QKeyEvent event{QEvent::KeyPress, key.toUpper().unicode(), Qt::NoModifier, QString{key}};
            QElapsedTimer timer;

            timer.start();
            QCoreApplication::sendEvent(view, &event);
            while (view->editorState()->frame == before && timer.elapsed() < runtime_wait_ms) {
              QCoreApplication::processEvents();
            }

            elapsed.append(timer.nsecsElapsed() / 1000);
          }

          std::ranges::sort(elapsed);
          return QStringLiteral("{\"p50_us\":%1,\"p90_us\":%2,\"p99_us\":%3}").arg(elapsed[samples / 2]).arg(elapsed[samples * 9 / 10]).arg(elapsed[samples * 99 / 100]);
        };

        view->forceActiveFocus();
        view->send(QStringLiteral("<Cmd>14<CR>"));
        const auto review = measure();

        view->send(QStringLiteral("<Cmd>edit ") + fixture + QStringLiteral("/repo/src/ring.hpp<CR><Cmd>14<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(threads().isEmpty(), runtime_wait_ms);
        const auto plain = measure();
        QFile report{metrics};

        QVERIFY(report.open(QIODevice::WriteOnly));
        report.write(QStringLiteral("{\"measure\":\"j and k to frame applied in the window\",\"samples\":%1,\"review\":%2,\"plain\":%3}\n").arg(samples).arg(review, plain).toUtf8());
        view->send(QStringLiteral("<Cmd>buffer #<CR>"));
        QTRY_VERIFY_WITH_TIMEOUT(!threads().isEmpty(), runtime_wait_ms);
      }

      if (!qEnvironmentVariable("TELAR_EDITOR_REFERENCES").isEmpty()) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        // The pane: the code and the threads' panel beside it.
        matchEditorReference(window_->grabWindow().copy(editorView()->parentItem()->mapRectToScene(editorView()->parentItem()->boundingRect()).toAlignedRect()), QStringLiteral("review-card"));
      }

      // The person's own comment, on the hunk's first line: its header says whose it is, that it
      // is pending and where, and it offers the keys of a pending comment.
      const auto agent_thread = threads().first().toMap().value(QStringLiteral("id")).toULongLong();
      const auto keyOf = [](const QString& description) {
        return QStringLiteral("<Cmd>lua for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do if map.desc == '%1' then vim.api.nvim_feedkeys(map.lhs, 'm', false) end end<CR>").arg(description);
      };
      // The float a comment is written in, by its title; empty while none shows.
      const auto floatTitle = [&] {
        const auto* editor = editorView()->editorState();

        if (editor != nullptr) {
          for (const auto& grid : editor->grids) {
            if (grid->placement == application::nvim::NvimPlacement::floating && !grid->title.empty()) {
              return QString::fromUtf8(grid->title.data(), static_cast<qsizetype>(grid->title.size()));
            }
          }
        }

        return QString{};
      };
      const auto ownCard = [&] {
        for (const auto& thread : threads()) {
          const auto first = thread.toMap().value(QStringLiteral("cards")).toList().value(0).toMap();

          if (first.value(QStringLiteral("authorKind")).toString() == QStringLiteral("you")) {
            return first;
          }
        }

        return QVariantMap{};
      };
      const auto line = QStringLiteral("line %1").arg(start);

      editorView()->forceActiveFocus();
      editorView()->send(QStringLiteral("<Cmd>%1<CR>").arg(start) + keyOf(QStringLiteral("Review: comment on the line, or reply to the open thread")));
      QTRY_COMPARE_WITH_TIMEOUT(floatTitle(), QStringLiteral("Comment on ") + line, runtime_wait_ms);
      editorView()->send(QStringLiteral("Mine: keep **one** wrap.<Esc><Cmd>w<CR>"));
      QTRY_VERIFY2_WITH_TIMEOUT(!ownCard().isEmpty(), qPrintable(shown()), runtime_wait_ms);
      const auto own = ownCard();

      QCOMPARE(QStringList({own.value(QStringLiteral("author")).toString(), own.value(QStringLiteral("state")).toString(), own.value(QStringLiteral("anchor")).toString()}).join(QStringLiteral(" · ")), QStringLiteral("you · pending · ") + line);
      const auto own_keys = own.value(QStringLiteral("actions")).toStringList();

      QVERIFY2(own_keys.contains(QStringLiteral("reply")) && own_keys.contains(QStringLiteral("edit")) && own_keys.contains(QStringLiteral("remove")), qPrintable(own_keys.join(QLatin1Char(' '))));
      QTRY_VERIFY_WITH_TIMEOUT(floatTitle().isEmpty(), runtime_wait_ms);

      // The person's thread in brief, a click opens it, and its Reply opens the float that writes a
      // reply to it.
      const auto own_thread = own.value(QStringLiteral("id")).toULongLong();
      const auto threadItem = [&](std::uint64_t id) -> QQuickItem* {
        for (auto* item : test::visualItems(*window_->contentItem(), QStringLiteral("reviewThread_%1").arg(id))) {
          if (item->isVisible() && item->height() > 0) {
            return item;
          }
        }

        return nullptr;
      };
      const auto isOpen = [&](std::uint64_t id) {
        return std::ranges::any_of(threads(), [&](const QVariant& thread) {
          return thread.toMap().value(QStringLiteral("id")).toULongLong() == id && thread.toMap().value(QStringLiteral("open")).toBool();
        });
      };
      const auto reply = [&]() -> QQuickItem* {
        auto* const thread = threadItem(own_thread);
        auto* const button = thread == nullptr ? nullptr : test::visualItems(*thread, QStringLiteral("reviewCardAction_reply")).value(0);

        return button != nullptr && button->isVisible() && button->width() > 0 ? button : nullptr;
      };

      editorView()->send(QStringLiteral("<Cmd>normal! gg<CR>"));
      QTRY_VERIFY2_WITH_TIMEOUT(threadItem(own_thread) != nullptr && !isOpen(own_thread), qPrintable(shown()), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, threadItem(own_thread)->mapRectToScene(threadItem(own_thread)->boundingRect()).center().toPoint());
      QTRY_VERIFY2_WITH_TIMEOUT(isOpen(own_thread) && reply() != nullptr, qPrintable(shown()), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, reply()->mapRectToScene(reply()->boundingRect()).center().toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(floatTitle(), QStringLiteral("Comment on ") + line, runtime_wait_ms);
      editorView()->send(QStringLiteral("<Esc><Esc>"));
      QTRY_VERIFY_WITH_TIMEOUT(floatTitle().isEmpty(), runtime_wait_ms);

      // The cursor on the agent's lines opens its thread: its card stands at the height of its
      // first line, the person's above it pushed up. A row scrolled moves both lines and cards by
      // one row, and no line of the code moves for a card.
      const auto agent_from = start + 2;
      const auto cell = editorView()->property("cellHeight").toReal();
      const auto cardTop = [&](std::uint64_t id) {
        auto* const thread = threadItem(id);

        return thread == nullptr ? -1.0 : editorView()->mapFromItem(thread, QPointF{}).y();
      };

      editorView()->send(QStringLiteral("<Cmd>set scrolloff=0 | normal! %1Gzt<CR>").arg(agent_from - 4));
      editorView()->send(QStringLiteral("<Cmd>%1<CR>").arg(agent_from));
      QTRY_VERIFY2_WITH_TIMEOUT(isOpen(agent_thread) && !isOpen(own_thread) && !placeOf(agent_thread).isNull(), qPrintable(shown()), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(qAbs(cardTop(agent_thread) - placeOf(agent_thread).top()) < 1, qPrintable(QStringLiteral("card %1 lines %2").arg(cardTop(agent_thread)).arg(placeOf(agent_thread).top())), runtime_wait_ms);
      QVERIFY2(cardTop(own_thread) + threadItem(own_thread)->height() <= cardTop(agent_thread), "the cards above the open one are pushed up");
      shoot(QStringLiteral("review-panel"));

      const auto before = placeOf(agent_thread).top();

      editorView()->send(QStringLiteral("<C-e>"));
      QTRY_VERIFY2_WITH_TIMEOUT(qAbs(placeOf(agent_thread).top() - (before - cell)) < 1 && qAbs(cardTop(agent_thread) - (before - cell)) < 1, qPrintable(QStringLiteral("card %1 lines %2").arg(cardTop(agent_thread)).arg(placeOf(agent_thread).top())), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>set scrolloff& | normal! gg<CR>"));

      // <leader>rl lists the review's files beside the code, the one shown marked, and hides them.
      editorView()->send(QStringLiteral(" rl"));
      QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("REVIEW")) && shown().contains(QStringLiteral("▸○ src/ring.hpp")), qPrintable(shown()), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      shoot(QStringLiteral("review-files"));
      editorView()->send(QStringLiteral(" rl"));
      QTRY_VERIFY2_WITH_TIMEOUT(!shown().contains(QStringLiteral("REVIEW")), qPrintable(shown()), runtime_wait_ms);

      // Review with Agent starts a new reviewer in a tab of its own: a fake `claude`, then a fake
      // `pi`, first on the runtime's PATH, write down their arguments and directory and stay
      // alive as an agent would.
      const QTemporaryDir records;
      const auto bin = directory_.filePath(QStringLiteral("bin"));
      const std::array<QString, 2> fakes{QStringLiteral("claude"), QStringLiteral("pi")};
      QList<QJsonObject> reviewer_panes;
      const auto closeReviewers = [&] {
        bool closed = true;

        for (const auto& pane : reviewer_panes) {
          closed = QProcess::execute(runtime_.program(), {QStringLiteral("tab"), QStringLiteral("close"), QString::number(pane.value(QStringLiteral("tab_id")).toInteger()), QStringLiteral("--workspace"), QString::number(pane.value(QStringLiteral("workspace_id")).toInteger()), QStringLiteral("--socket"), socket_}) == 0 && closed;
        }

        reviewer_panes.clear();
        return closed;
      };
      // Whether the window's tab list shows the tab of the reviewer in `pane`.
      const auto tabShown = [&](const QJsonObject& pane) {
        const auto* rows = client_->tabs()->rows();
        const auto key = QString::number(pane.value(QStringLiteral("tab_id")).toInteger());

        for (int row = 0; row < rows->rowCount(); ++row) {
          if (rows->data(rows->index(row, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString() == key) {
            return true;
          }
        }

        return false;
      };
      // Closes the reviewer's tab with `telar tab close`, and waits for the window to show it no more.
      const auto closeReviewer = [&] {
        const auto pane = reviewer_panes.value(0);

        QVERIFY(closeReviewers());
        QTRY_VERIFY_WITH_TIMEOUT(!tabShown(pane), runtime_wait_ms);
      };
      const auto reviewers_removed = qScopeGuard([&] {
        static_cast<void>(closeReviewers());
        for (const auto& name : fakes) {
          static_cast<void>(QFile::remove(bin + QLatin1Char('/') + name));
        }
      });

      for (const auto& name : fakes) {
        const auto record = records.filePath(name);
        const auto script = QStringLiteral("#!/bin/sh\nprintf '%s\\0' \"$@\" > '%1.argv'\npwd -P > '%1.cwd'\n: > '%1.done'\necho 'FAKE %2 REVIEWER'\nexec sleep 60\n").arg(record, name);

        writeTestFile(bin + QLatin1Char('/') + name, script.toUtf8().constData());
        QVERIFY(QFile::setPermissions(bin + QLatin1Char('/') + name, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner));
      }

      // Presses <leader>rr, picks the reviewer `label`, waits for the fake `name` to start, and
      // leaves its arguments in `argv`, after checking it runs in the review's root, in a new pane
      // that shows what it printed, in a tab the window lists.
      const auto startReviewer = [&](const QString& name, const QString& label, QStringList& argv) {
        QByteArray before;
        QByteArray after;

        telar({QStringLiteral("pane"), QStringLiteral("list"), QStringLiteral("--json")}, before);
        editorView()->forceActiveFocus();
        // The keys of <leader>rr, whatever leader the preset sets.
        editorView()->send(QStringLiteral("<Cmd>lua for _, map in ipairs(vim.api.nvim_buf_get_keymap(0, 'n')) do if map.desc == 'Review: review with an agent' then vim.api.nvim_feedkeys(map.lhs, 'm', false) end end<CR>"));
        QTRY_COMPARE_WITH_TIMEOUT(editorView()->prompt().value(QStringLiteral("kind")).toString(), QStringLiteral("select"), runtime_wait_ms);
        const auto choices = editorView()->prompt().value(QStringLiteral("choices")).toStringList();
        const auto picked = std::ranges::find_if(choices, [&](const QString& choice) {
          return choice.startsWith(label);
        });

        QVERIFY2(picked != choices.end(), qPrintable(choices.join(QLatin1Char('\n'))));
        editorView()->answer(true, static_cast<int>(picked - choices.begin()));
        QTRY_VERIFY2_WITH_TIMEOUT(QFileInfo::exists(records.filePath(name + QStringLiteral(".done"))), qPrintable(client_->status()->error() + errors_ + shown()), runtime_wait_ms);
        QFile written{records.filePath(name + QStringLiteral(".argv"))};
        QFile directory{records.filePath(name + QStringLiteral(".cwd"))};

        QVERIFY(written.open(QIODevice::ReadOnly) && directory.open(QIODevice::ReadOnly));
        argv = QString::fromUtf8(written.readAll()).split(QChar{0});
        argv.removeLast();
        QCOMPARE(QString::fromUtf8(directory.readAll()).trimmed(), worktree);
        QVERIFY2(!argv.isEmpty() && argv.last().startsWith(QStringLiteral("Review the changes on ")), qPrintable(argv.join(QLatin1Char('\n'))));
        telar({QStringLiteral("pane"), QStringLiteral("list"), QStringLiteral("--json")}, after);
        const auto known = QJsonDocument::fromJson(before).array();

        for (const auto entry : QJsonDocument::fromJson(after).array()) {
          if (!known.contains(entry)) {
            reviewer_panes.append(entry.toObject());
          }
        }

        QVERIFY2(reviewer_panes.size() == 1, after.constData());
        QTRY_VERIFY2_WITH_TIMEOUT(tabShown(reviewer_panes.first()), after.constData(), runtime_wait_ms);
        const auto pane_id = QString::number(reviewer_panes.last().value(QStringLiteral("pane_id")).toInteger());

        QTRY_VERIFY_WITH_TIMEOUT(([&] {
          QProcess read;

          read.start(runtime_.program(), {QStringLiteral("pane"), QStringLiteral("read"), pane_id, QStringLiteral("--socket"), socket_});
          return read.waitForFinished(runtime_wait_ms) && read.readAllStandardOutput().contains(QStringLiteral("FAKE %1 REVIEWER").arg(name).toUtf8());
        }()),
            runtime_wait_ms);
      };
      const auto source = QStringLiteral("uncommitted");
      QStringList argv;

      startReviewer(fakes[0], QStringLiteral("New reviewer · Claude Code (read-only)"), argv);
      if (QTest::currentTestFailed()) {
        return;
      }

      QCOMPARE(argv.sliced(0, argv.size() - 1), (QStringList{QStringLiteral("--restricted"), QStringLiteral("--tools"), QStringLiteral("Read,Grep,Glob,Bash"), QStringLiteral("--allowedTools"), QStringLiteral("Bash(telar review comment *)"), QStringLiteral("Bash(telar review --json %1)").arg(source), QStringLiteral("--permission-mode"), QStringLiteral("dontAsk"), QStringLiteral("--strict-mcp-config"), QStringLiteral("--")}));
      // The editor's next prompt reaches the window after a tab of its workspace closed.
      closeReviewer();
      if (QTest::currentTestFailed()) {
        return;
      }

      startReviewer(fakes[1], QStringLiteral("New reviewer · Pi (read-only)"), argv);
      if (QTest::currentTestFailed()) {
        return;
      }

      // Pi reads and comments through telar's extension, written owner-only in its data directory.
      const auto extension = directory_.filePath(QStringLiteral("data/telar/pi/reviewer.ts"));

      QCOMPARE(argv.size(), 16);
      QCOMPARE(argv.sliced(0, 13), (QStringList{QStringLiteral("--no-extensions"), QStringLiteral("-e"), extension, QStringLiteral("--no-mcp"), QStringLiteral("--no-skills"), QStringLiteral("--no-prompt-templates"), QStringLiteral("--no-approve"), QStringLiteral("--no-context-files"), QStringLiteral("--tools"), QStringLiteral("read,grep,find,ls,telar_review,telar_review_comment"), QStringLiteral("--telar-review"), source, QStringLiteral("--append-system-prompt")}));
      QVERIFY(argv.value(13).startsWith(QStringLiteral("You have no shell")));
      QCOMPARE(argv.value(14), QStringLiteral("--"));
      QCOMPARE(std::filesystem::status(extension.toStdString()).permissions() & std::filesystem::perms::all, std::filesystem::perms::owner_read | std::filesystem::perms::owner_write);
      closeReviewer();
      if (QTest::currentTestFailed()) {
        return;
      }

      // The palette's sources of a review.
      client_->commands()->execute(window_actions::Action::review_changes);
      QTRY_VERIFY_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("count")).toInt() >= 1, runtime_wait_ms);
      shoot(QStringLiteral("review-palette"));
      client_->commands()->execute(window_actions::Action::cancel);

      // The explorer's review lens, from the file the editor is on: the docs made executable raise
      // the mode flag, which puts them first with its chip.
      const auto docs = worktree + QStringLiteral("/docs/configuration.md");

      QVERIFY(QFile::setPermissions(docs, QFile::permissions(docs) | QFile::ExeOwner));
      editorView()->send(QStringLiteral("<Cmd>Telar explore<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->showing(), runtime_wait_ms);
      explorer->type(QStringLiteral("6gt"));
      QTRY_VERIFY2_WITH_TIMEOUT(explorer->rows(0)->rowCount() > 1, qPrintable(explorer->windows().value(0).toMap().value(QStringLiteral("lens")).toString()), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(test::visualItems(*window_->contentItem(), QStringLiteral("explorerReviewFlag")), [](const QQuickItem* chip) {
        return chip->isVisible() && chip->width() > 0;
      }),
          runtime_wait_ms);
      // Atop it, what last built or tested the worktree: the test's shell has no integration.
      const auto atop = explorer->rows(0)->index(0, 0).data(ListModel::record_role).toMap();

      QCOMPARE(atop.value(QStringLiteral("name")).toString(), QStringLiteral("no build or test run in this worktree"));
      shoot(QStringLiteral("review-explorer"));
      explorer->close();
      closeTemporaryTab({.count = tab_count, .pane_id = original_id});
      opened = false;

      // An agent in a workspace on the worktree finishes a turn that left changes: its card in the
      // sidebar, and the notification of its turn, offer its review.
      const auto original_workspace = client_->workspaces()->context().value(QStringLiteral("name")).toString();
      ReviewAgent agent;
      const auto agent_ends = qScopeGuard([&] {
        endReviewAgent(worktree, agent);
      });

      startReviewAgent(worktree, original_workspace, agent);
      finishReviewTurn(agent.pane_id);
      if (QTest::currentTestFailed()) {
        return;
      }

      // The pointer rests on the agent's card, as it would to click Review.
      for (const auto* card : test::visualItems(*window_->contentItem(), QStringLiteral("agentCard"))) {
        telar::qt::test::mouseMove(window_, card->mapRectToScene(card->boundingRect()).center().toPoint());
      }

      shoot(QStringLiteral("review-agent-done"));
    }

    // E2E-1: an agent's turn left changes in its worktree. Its notification card and its card in
    // the sidebar offer Review, which opens a tab of the worktree with the explorer in the review's
    // lens and the editor on the first added line of the first hunk, and acknowledges the turn:
    // from another workspace, and from the agent's own.
    [[qt::slot]] void reviewFromAgentCard() {
      if (!QCoreApplication::arguments().contains(QStringLiteral("reviewFromAgentCard"))) {
        QSKIP("Runs when asked for by its name, as the test gui-quick-explorer does");
      }

      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty() || QStandardPaths::findExecutable(QStringLiteral("git")).isEmpty()) {
        QSKIP("Neovim or git is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* explorer = client_->explorer();
      const auto fixture = QFileInfo{directory_.path()}.canonicalFilePath() + QStringLiteral("/review-agent");
      const auto worktree = fixture + QStringLiteral("/fix-scrollback");
      const auto original_workspace = client_->workspaces()->context().value(QStringLiteral("name")).toString();
      const auto where = directory_.filePath(QStringLiteral("review-agent-cursor"));
      ReviewAgent agent;
      const auto restore = qScopeGuard([&] {
        if (explorer->showing()) {
          explorer->close();
        }

        endReviewAgent(worktree, agent);
        showWorkspace(original_workspace);
        static_cast<void>(QDir{fixture}.removeRecursively());
      });

      buildReviewFixture(fixture);
      startReviewAgent(worktree, original_workspace, agent);
      if (QTest::currentTestFailed()) {
        return;
      }

      const auto editorView = [&] {
        for (auto* item : test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"))) {
          if (auto* view = qobject_cast<NvimItem*>(item); view != nullptr && view->isVisible()) {
            return view;
          }
        }

        return static_cast<NvimItem*>(nullptr);
      };
      // The agent's status, as `telar agent get` says it.
      const auto status = [&] {
        QByteArray got;

        runTelar(worktree, {QStringLiteral("agent"), QStringLiteral("get"), QString::number(agent.pane_id), QStringLiteral("--json")}, got);
        return QJsonDocument::fromJson(got).object().value(QStringLiteral("status")).toString();
      };
      // The review opened in a tab of the worktree: the explorer in the review's lens on it, the
      // editor on the first file at the first added line of its first hunk, and the turn seen.
      const auto reviewed = [&](const QString& from) {
        QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->context().value(QStringLiteral("name")).toString(), QStringLiteral("fix-scrollback"), runtime_wait_ms);
        QTRY_VERIFY2_WITH_TIMEOUT(explorer->showing() && explorer->windows().value(0).toMap().value(QStringLiteral("lens")).toInt() == static_cast<int>(telar::gui::application::explorer::Lens::review), qPrintable(from + client_->status()->error() + errors_), runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready() && toQString(firstPane()->cwd) == worktree, runtime_wait_ms);
        // Where the editor is, as it writes it: its file, then its line.
        QByteArray seen;

        QTRY_VERIFY2_WITH_TIMEOUT(
            [&] {
              QFile::remove(where);
              editorView()->send(QStringLiteral("<Cmd>call writefile([expand('%:p'), line('.')], '%1')<CR>").arg(where));
              QTest::qWait(100);
              QFile written{where};

              seen = written.open(QIODevice::ReadOnly) ? written.readAll() : QByteArray{};
              return seen == (worktree + QStringLiteral("/src/ring.hpp\n14\n")).toUtf8();
            }(),
            qPrintable(from + QString::fromUtf8(seen)),
            runtime_wait_ms
        );
        QTRY_COMPARE_WITH_TIMEOUT(status(), QStringLiteral("ready"), runtime_wait_ms);
      };

      // From another workspace: Review on the agent's card in the sidebar.
      finishReviewTurn(agent.pane_id);
      if (QTest::currentTestFailed()) {
        return;
      }

      QCOMPARE(status(), QStringLiteral("done"));
      QTRY_VERIFY_WITH_TIMEOUT(
          std::ranges::any_of(
              client_->notifications()->center().items(),
              [&](const auto& item) {
                return item.target.kind == telar::NotificationTarget::Kind::review && item.target.id == agent.pane_id;
              }
          ),
          runtime_wait_ms
      );
      QTRY_VERIFY_WITH_TIMEOUT(
          std::ranges::any_of(
              test::visualItems(*window_->contentItem(), QStringLiteral("notificationAction")),
              [](const QQuickItem* action) {
                return action->isVisible() && action->property("text").toString().startsWith(QStringLiteral("Review"));
              }
          ),
          runtime_wait_ms
      );
      const auto chips = test::visualItems(*window_->contentItem(), QStringLiteral("agentReview"));
      const auto chip = std::ranges::find_if(chips, [](const QQuickItem* item) {
        return item->isVisible();
      });

      QVERIFY(chip != chips.end());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, (*chip)->mapRectToScene((*chip)->boundingRect()).center().toPoint());
      reviewed(QStringLiteral("the sidebar's Review, from another workspace: "));
      if (QTest::currentTestFailed()) {
        return;
      }

      // From the agent's own workspace, on a tab that is not the agent's: Review on the
      // notification card of its next turn.
      explorer->close();
      finishReviewTurn(agent.pane_id);
      if (QTest::currentTestFailed()) {
        return;
      }

      QCOMPARE(status(), QStringLiteral("done"));
      QTRY_VERIFY_WITH_TIMEOUT(
          std::ranges::any_of(
              client_->notifications()->center().items(),
              [&](const auto& item) {
                return item.target.kind == telar::NotificationTarget::Kind::review && item.target.id == agent.pane_id && item.phase != telar::gui::features::notifications::NotificationItem::Phase::exiting;
              }
          ),
          runtime_wait_ms
      );
      const auto& items = client_->notifications()->center().items();
      const auto card = std::ranges::find_if(items, [&](const auto& item) {
        return item.target.kind == telar::NotificationTarget::Kind::review && item.target.id == agent.pane_id && item.phase != telar::gui::features::notifications::NotificationItem::Phase::exiting;
      });
      const auto tabs = client_->tabs()->rows()->rowCount();

      client_->notifications()->activate(client_->notifications()->identity(card->id));
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), tabs + 1, runtime_wait_ms);
      reviewed(QStringLiteral("the notification's Review, from the agent's workspace: "));
      if (QTest::currentTestFailed()) {
        return;
      }

      // ␣ra asks the agent about the line: the card of the question says it is writing, counts
      // its time and offers its pane, then says its turn ended.
      const auto shots = qEnvironmentVariable("TELAR_REVIEW_SHOTS");
      const auto original_size = window_->size();
      const auto resized = qScopeGuard([&] {
        window_->resize(original_size);
      });
      const auto shoot = [&](const QString& name) {
        if (!shots.isEmpty()) {
          QTest::qWait(400);
          QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
          QVERIFY(window_->grabWindow().save(QDir{shots}.filePath(name + QStringLiteral(".png"))));
        }
      };
      const auto report = [&](const QString& state) {
        QProcess reported;

        reported.start(runtime_.program(), {QStringLiteral("agent"), QStringLiteral("report-state"), QString::number(agent.pane_id), state, QStringLiteral("--event"), QStringLiteral("» Read src/ring.hpp"), QStringLiteral("--socket"), socket_});
        QVERIFY(reported.waitForFinished(runtime_wait_ms));
        QVERIFY2(reported.exitCode() == 0, reported.readAllStandardError().constData());
      };
      // The agent of the first thread's card, as the panel draws it.
      const auto agentOfThread = [&] {
        const auto* view = editorView();
        const auto threads = view == nullptr ? QVariantList{} : view->property("threads").toList();

        return threads.isEmpty() ? QVariantMap{} : threads.first().toMap().value(QStringLiteral("cards")).toList().value(0).toMap().value(QStringLiteral("agent")).toMap();
      };
      auto* view = editorView();

      explorer->close();
      window_->resize(1492, 917);
      view->forceActiveFocus();
      view->send(QStringLiteral(" ra"));
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QStringLiteral("input"), runtime_wait_ms);
      view->answer(true, 0, QStringLiteral("Why does trim keep the cursor line?"));
      QTRY_COMPARE_WITH_TIMEOUT(view->prompt().value(QStringLiteral("kind")).toString(), QStringLiteral("select"), runtime_wait_ms);
      const auto choices = view->prompt().value(QStringLiteral("choices")).toStringList();
      const auto chosen = choices.indexOf(QRegularExpression{QStringLiteral(".*\\bpane %1\\b.*").arg(agent.pane_id)});

      QVERIFY2(chosen >= 0, qPrintable(QString::number(agent.pane_id) + QStringLiteral(": ") + choices.join(QStringLiteral(" / "))));
      view->answer(true, static_cast<int>(chosen));
      report(QStringLiteral("working"));
      QTRY_VERIFY2_WITH_TIMEOUT(agentOfThread().value(QStringLiteral("known")).toBool() && !agentOfThread().value(QStringLiteral("ended")).toBool(), qPrintable(errors_), runtime_wait_ms);
      QCOMPARE(agentOfThread().value(QStringLiteral("pane")).toULongLong(), agent.pane_id);
      QVERIFY(agentOfThread().value(QStringLiteral("asked")).toBool());
      QTRY_COMPARE_WITH_TIMEOUT(agentOfThread().value(QStringLiteral("event")).toString(), QStringLiteral("» Read src/ring.hpp"), runtime_wait_ms);
      // The editor's status line says it too, and the open thread offers the agent's pane.
      const auto statusLine = [&] {
        QString text;

        for (const auto& grid : editorView()->editorState()->grids) {
          text += screenText(grid->screen);
        }

        return text;
      };

      QTRY_VERIFY2_WITH_TIMEOUT(statusLine().contains(QStringLiteral("● agent · ask · 0:0")), qPrintable(statusLine()), runtime_wait_ms);
      const auto question = editorView()->property("threads").toList().first().toMap().value(QStringLiteral("cards")).toList().first().toMap();

      editorView()->cardAction(question.value(QStringLiteral("kind")).toString(), question.value(QStringLiteral("id")).toULongLong(), question.value(QStringLiteral("comment")).toULongLong(), QStringLiteral("open"));
      const auto visible = [&](const QString& name) {
        const auto items = test::visualItems(*window_->contentItem(), name);

        return std::ranges::any_of(items, [](const QQuickItem* item) {
          return item->isVisible();
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(visible(QStringLiteral("reviewCardGoToAgent")) && visible(QStringLiteral("reviewCardWriting")), runtime_wait_ms);
      shoot(QStringLiteral("review-agent-working"));

      report(QStringLiteral("ready"));
      QTRY_VERIFY_WITH_TIMEOUT(agentOfThread().value(QStringLiteral("ended")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(visible(QStringLiteral("reviewCardAgentChanged")) && !visible(QStringLiteral("reviewCardWriting")), runtime_wait_ms);
      shoot(QStringLiteral("review-agent-ended"));

      // Go to agent: its pane takes the focus, in its own workspace.
      editorView()->goToAgent(agent.pane_id);
      QTRY_COMPARE_WITH_TIMEOUT(focusedPaneId(), agent.pane_id, runtime_wait_ms);
    }

    [[qt::slot]] void editorAndExplorerKnowOfEachOther() {
      // The whole program runs close to the time its test is given: this case runs when it is
      // asked for by its name, as the test `gui-quick-explorer` asks.
      if (!QCoreApplication::arguments().contains(QStringLiteral("editorAndExplorerKnowOfEachOther"))) {
        QSKIP("Runs when asked for by its name, as the test gui-quick-explorer does");
      }

      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!firstPane()->cwd.empty(), runtime_wait_ms);
      auto* explorer = client_->explorer();
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      // Neovim names a file by the real path of its directory.
      const auto fixture = QFileInfo{toQString(firstPane()->cwd)}.canonicalFilePath() + QStringLiteral("/editor-explorer-fixture");
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (explorer->showing()) {
          explorer->close();
        }

        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }

        static_cast<void>(QDir{fixture}.removeRecursively());
      });

      QVERIFY(QDir{}.mkpath(fixture));
      writeTestFile(fixture + QStringLiteral("/draft.md"), "one\n");
      writeTestFile(fixture + QStringLiteral("/other.md"), "two\n");

      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // The files the editor's buffers show, as the window knows them: `+` after one with
      // changes not written, and `*` after the one the editor is on.
      const auto held = [&] {
        QString text;
        const auto* view = editorView();
        const auto* editor = view == nullptr ? nullptr : view->editorState();

        if (editor != nullptr) {
          const std::string_view paths{editor->files.text.data(), editor->files.text.size()};

          for (const auto& file : editor->files.files) {
            text += toQString(file.path.of(paths)).mid(fixture.size() + 1) + (file.modified ? QStringLiteral("+") : QString{}) + (file.current ? QStringLiteral("*") : QString{}) + QLatin1Char(' ');
          }
        }

        return text;
      };
      const auto named = [&](const QString& name) {
        for (int row = 0; row < explorer->rows(0)->rowCount(); ++row) {
          const auto record = explorer->rows(0)->index(row, 0).data(ListModel::record_role).toMap();
          if (record.value(QStringLiteral("name")) == name) {
            return record;
          }
        }

        return QVariantMap{};
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY2_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, qPrintable(client_->status()->error() + errors_), runtime_wait_ms);
      opened = true;
      QTRY_VERIFY2_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), qPrintable(client_->status()->error() + errors_), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>set noswapfile<CR><Cmd>edit ") + fixture + QStringLiteral("/draft.md<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(held(), QStringLiteral("draft.md* "), runtime_wait_ms);
      // Another buffer, and back: the editor says which one it is on.
      editorView()->send(QStringLiteral("<Cmd>edit ") + fixture + QStringLiteral("/other.md<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(held(), QStringLiteral("draft.md other.md* "), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>bwipeout<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(held(), QStringLiteral("draft.md* "), runtime_wait_ms);

      // `:Telar explore`: the explorer opens on the file's directory, with the file selected,
      // and its row says an editor holds it.
      editorView()->send(QStringLiteral("<Cmd>Telar explore<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->showing(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(explorer->rows(0)->rowCount(), 2, runtime_wait_ms);
      QVERIFY2(explorer->preview().value(QStringLiteral("path")).toString().endsWith(QStringLiteral("/editor-explorer-fixture/draft.md")), qPrintable(explorer->preview().value(QStringLiteral("path")).toString()));
      QVERIFY(named(QStringLiteral("draft.md")).value(QStringLiteral("selected")).toBool());
      QCOMPARE(named(QStringLiteral("draft.md")).value(QStringLiteral("editor")).toString(), QStringLiteral("open"));
      QCOMPARE(named(QStringLiteral("other.md")).value(QStringLiteral("editor")).toString(), QString{});

      // A change not written shows on the row and in the preview, and the plan warns of it.
      editorView()->send(QStringLiteral("<Cmd>normal! ohalf a thought<CR>"));
      QTRY_VERIFY2_WITH_TIMEOUT(named(QStringLiteral("draft.md")).value(QStringLiteral("editor")).toString() == QStringLiteral("unsaved"), qPrintable(held()), runtime_wait_ms);

      const auto fact = [&] {
        for (const auto& known : explorer->preview().value(QStringLiteral("facts")).toList()) {
          if (known.toMap().value(QStringLiteral("label")) == QStringLiteral("Editor")) {
            return known.toMap().value(QStringLiteral("value")).toString();
          }
        }

        return QString{};
      };

      QTRY_COMPARE_WITH_TIMEOUT(fact(), QStringLiteral("pane 1 · changes not written"), runtime_wait_ms);
      // With TELAR_EXPLORER_SHOTS set to a directory, a picture of the marks is kept there.
      if (const auto shots = qEnvironmentVariable("TELAR_EXPLORER_SHOTS"); !shots.isEmpty()) {
        constexpr int settle_ms = 400;

        QTest::qWait(settle_ms);
        QVERIFY(window_->grabWindow().save(QDir{shots}.filePath(QStringLiteral("explorer-editor.png"))));
      }

      // Renamed in the explorer: the plan says an editor holds changes to it, and once applied
      // the buffer shows the file under its new name, its changes still not written.
      explorer->type(QStringLiteral("cw"));
      explorer->submit(QStringLiteral("final.md"));
      explorer->run(QStringLiteral("w"));
      QCOMPARE(explorer->plan().size(), 1);
      QCOMPARE(explorer->plan().value(0).toMap().value(QStringLiteral("warning")).toString(), QStringLiteral("an editor holds changes to it that were not written"));
      explorer->type(QStringLiteral("y"));
      QTRY_VERIFY_WITH_TIMEOUT(QFileInfo::exists(fixture + QStringLiteral("/final.md")), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(held(), QStringLiteral("final.md+* "), runtime_wait_ms);
      QCOMPARE(readTestFile(fixture + QStringLiteral("/final.md")), QByteArrayLiteral("one\n"));
      QTRY_COMPARE_WITH_TIMEOUT(named(QStringLiteral("final.md")).value(QStringLiteral("editor")).toString(), QStringLiteral("unsaved"), runtime_wait_ms);

      // As a pane beside the editor's, the key that moves the focus to the right leaves the
      // editor's only window for the explorer's pane.
      const auto editor_pane = focusedPaneId();

      explorer->type(QStringLiteral("<C-w>T"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->pinned() && explorer->focused(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(editor_pane));
      QTRY_VERIFY(!explorer->focused() && explorer->showing());
      // `navigate_pane` asks Neovim first, which says it has no window there.
      QVERIFY(client_->commands()->runBinding(BindingAction{.kind = BindingActionKind::navigate_right}, nullptr));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->focused(), runtime_wait_ms);
      // The key that goes from pane to pane asks no editor: it enters at once.
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(editor_pane));
      QTRY_VERIFY(!explorer->focused());
      client_->commands()->execute(window_actions::Action::focus_right);
      QTRY_VERIFY(explorer->focused());
      // Closed with its pane, as the cases after this one find the tab.
      explorer->type(QStringLiteral("q"));
      QTRY_VERIFY_WITH_TIMEOUT(!explorer->showing() && focusedPaneId() == editor_pane, runtime_wait_ms);
    }

    [[qt::slot]] void explorerListsAndChangesFiles() {
      // As the case of the editor and the explorer above: it runs when it is named.
      if (!QCoreApplication::arguments().contains(QStringLiteral("explorerListsAndChangesFiles"))) {
        QSKIP("Runs when asked for by its name, as the test gui-quick-explorer does");
      }

      if (QStandardPaths::findExecutable(QStringLiteral("git")).isEmpty()) {
        QSKIP("git is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* explorer = client_->explorer();
      const auto shots = qEnvironmentVariable("TELAR_EXPLORER_SHOTS");
      const auto original_size = window_->size();
      // The machine has the name its user gave it, whatever the host that runs the test is called.
      const auto profiles_path = directory_.filePath(QStringLiteral("machines.json"));

      writeTestFile(profiles_path, R"({"version":1,"local_label":"macbook","machines":[]})");
      QVERIFY(QFile::setPermissions(profiles_path, QFile::ReadOwner | QFile::WriteOwner));
      client_->roster()->openProfiles(profiles_path);

      const auto restore = qScopeGuard([&] {
        if (explorer->showing()) {
          explorer->close();
        }

        window_->resize(original_size);
        static_cast<void>(QFile::remove(profiles_path));
        client_->roster()->openProfiles(profiles_path);
      });
      const auto shoot = [&](const QString& name) {
        if (shots.isEmpty()) {
          return;
        }

        // What the runtime still answers has settled before the picture is taken.
        constexpr int settle_ms = 400;

        QTest::qWait(settle_ms);
        QVERIFY(window_->grabWindow().save(QDir{shots}.filePath(name + QStringLiteral(".png"))));
      };

      // A repository with a directory of documents, one of them changed since its commit.
      // Below where the pane is, so what its agent touches there is the pane's to tell.
      QTRY_VERIFY_WITH_TIMEOUT(!firstPane()->cwd.empty(), runtime_wait_ms);
      const auto fixture = toQString(firstPane()->cwd) + QStringLiteral("/explorer-fixture");
      const auto root = fixture + QStringLiteral("/telar");
      const auto discard = qScopeGuard([&] {
        static_cast<void>(QDir{fixture}.removeRecursively());
        // The agent of the pane ends with its input, and its shell echoes again.
        client_->terminals()->input(firstPane()->id, QByteArrayLiteral("\x04stty echo\r"));
      });

      const auto write = [&](const QString& relative, int lines) {
        const auto path = root + QLatin1Char('/') + relative;
        QByteArray text;

        QVERIFY(QDir{}.mkpath(QFileInfo{path}.path()));
        for (int line = 0; line < lines; ++line) {
          text += QByteArrayLiteral("Press `Ctrl+b`, then `g` to open the command palette and type `split`.\n");
        }

        writeTestFile(path, text.constData());
      };
      const auto git = [&](const QStringList& arguments) {
        QProcess process;
        auto environment = QProcessEnvironment::systemEnvironment();

        environment.insert(QStringLiteral("GIT_CONFIG_GLOBAL"), QStringLiteral("/dev/null"));
        environment.insert(QStringLiteral("GIT_CONFIG_NOSYSTEM"), QStringLiteral("1"));
        process.setProcessEnvironment(environment);
        process.setWorkingDirectory(root);
        process.start(QStringLiteral("git"), QStringList{QStringLiteral("-c"), QStringLiteral("user.name=telar"), QStringLiteral("-c"), QStringLiteral("user.email=telar@example.invalid"), QStringLiteral("-c"), QStringLiteral("commit.gpgsign=false")} + arguments);
        return process.waitForFinished(runtime_wait_ms) && process.exitCode() == 0;
      };

      for (const auto& [name, lines] : std::initializer_list<std::pair<const char*, int>>{{"assets/logo.svg", 90}, {"cmake/toolchain.cmake", 14}, {"dev/config.lua", 40}, {"docs/build/modules.json", 120}, {"docs/examples/bar/usage.lua", 30}, {"docs/images/window.png", 400}, {"docs/agents.md", 90}, {"docs/clipboard.md", 52}, {"docs/code-style.md", 50}, {"docs/configuration.md", 1100}, {"docs/development.md", 32}, {"docs/kitty-graphics.md", 220}, {"docs/mods.md", 140}, {"docs/notifications.md", 115}, {"docs/packaging.md", 320}, {"docs/plugins.md", 100}, {"docs/README.md", 26}, {"docs/remote.md", 88}, {"docs/sidebar.md", 350}, {"docs/usage.md", 106}, {"examples/change.diff", 280}, {"integrations/nvim/init.lua", 280}, {"lib/base/base.cppm", 200}, {"src/gui/main.cpp", 300}, {".gitignore", 1}, {"CLAUDE.md", 60}, {"README.md", 80}, {"justfile", 120}}) {
        write(QString::fromLatin1(name), lines);
      }

      writeTestFile(root + QStringLiteral("/.gitignore"), "out/\n");
      QVERIFY(git({QStringLiteral("init"), QStringLiteral("-q"), QStringLiteral("-b"), QStringLiteral("lifetime-speed")}));
      QVERIFY(git({QStringLiteral("add"), QStringLiteral(".")}));
      QVERIFY(git({QStringLiteral("commit"), QStringLiteral("-q"), QStringLiteral("-m"), QStringLiteral("Describe the C++ behavior without the Zig reference")}));
      // The branch stands as far ahead of the head of its remote as the one of the design's
      // picture does: that commit is where a clone would have left `origin/main`, and the
      // commits since are written by one git, with the tree that one had.
      QVERIFY(git({QStringLiteral("update-ref"), QStringLiteral("refs/remotes/origin/main"), QStringLiteral("HEAD")}));
      QVERIFY(git({QStringLiteral("symbolic-ref"), QStringLiteral("refs/remotes/origin/HEAD"), QStringLiteral("refs/remotes/origin/main")}));
      {
        constexpr int commits_ahead = 330;
        QByteArray stream;
        QProcess importing;
        auto environment = QProcessEnvironment::systemEnvironment();

        for (int commit = 0; commit < commits_ahead; ++commit) {
          stream += QByteArrayLiteral("commit refs/heads/lifetime-speed\ncommitter telar <telar@example.invalid> 1700000000 +0000\ndata 4\nWork\n");
          if (commit == 0) {
            stream += QByteArrayLiteral("from refs/heads/lifetime-speed^0\n");
          }
        }

        environment.insert(QStringLiteral("GIT_CONFIG_GLOBAL"), QStringLiteral("/dev/null"));
        environment.insert(QStringLiteral("GIT_CONFIG_NOSYSTEM"), QStringLiteral("1"));
        importing.setProcessEnvironment(environment);
        importing.setWorkingDirectory(root);
        importing.start(QStringLiteral("git"), {QStringLiteral("fast-import"), QStringLiteral("--quiet")});
        QVERIFY(importing.waitForStarted(runtime_wait_ms));
        importing.write(stream);
        importing.closeWriteChannel();
        QVERIFY(importing.waitForFinished(runtime_wait_ms));
        QCOMPARE(importing.exitCode(), 0);
      }

      write(QStringLiteral("docs/usage.md"), 111);
      writeTestFile(root + QStringLiteral("/docs/usage.md"), (readTestFile(root + QStringLiteral("/docs/usage.md")) + QByteArrayLiteral("the split commands. Use Up/Down to select a result and Enter to run it.\n")).constData());
      write(QStringLiteral("docs/configuration.md"), 1101);
      write(QStringLiteral("docs/examples/notes.lua"), 3);
      write(QStringLiteral("out/dev/telar"), 2000);

      const auto record = [&](int row) {
        return explorer->rows(0)->index(row, 0).data(ListModel::record_role).toMap();
      };
      const auto named = [&](const QString& name) {
        for (int row = 0; row < explorer->rows(0)->rowCount(); ++row) {
          if (record(row).value(QStringLiteral("name")) == name) {
            return record(row);
          }
        }

        return QVariantMap{};
      };
      const auto selected = [&] {
        for (int row = 0; row < explorer->rows(0)->rowCount(); ++row) {
          if (record(row).value(QStringLiteral("selected")).toBool()) {
            return record(row).value(QStringLiteral("name")).toString();
          }
        }

        return QString{};
      };
      const auto press = [&](const QString& keys) {
        explorer->type(keys);
      };
      const auto window = [&] {
        return explorer->windows().value(0).toMap();
      };

      window_->resize(1492, 917);
      client_->commands()->execute(window_actions::Action::explorer);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::explorer);
      QVERIFY(explorer->showing());

      // The window goes to the repository, and the runtime lists it: directories first.
      explorer->run(QStringLiteral("e ") + root);
      QTRY_VERIFY_WITH_TIMEOUT(explorer->rows(0)->rowCount() > 6, runtime_wait_ms);
      QCOMPARE(record(0).value(QStringLiteral("name")).toString(), QStringLiteral("assets"));
      QVERIFY(record(0).value(QStringLiteral("directory")).toBool());
      QVERIFY(named(QStringLiteral(".gitignore")).isEmpty());
      QCOMPARE(window().value(QStringLiteral("hiddenEntries")).toInt(), 2);

      // git says what changed, and a directory how many paths below it did; what it ignores
      // leaves the listing.
      QTRY_VERIFY_WITH_TIMEOUT(window().value(QStringLiteral("repository")).toBool(), runtime_wait_ms);
      QVERIFY(named(QStringLiteral("out")).isEmpty());
      QCOMPARE(window().value(QStringLiteral("ignoredEntries")).toInt(), 1);
      QCOMPARE(window().value(QStringLiteral("branch")).toString(), QStringLiteral("lifetime-speed"));
      QCOMPARE(window().value(QStringLiteral("distance")).toString(), QStringLiteral("\u2191330 main"));
      QVERIFY(!window().value(QStringLiteral("away")).toBool());
      QCOMPARE(window().value(QStringLiteral("machine")).toString(), QStringLiteral("macbook"));
      QVERIFY(window().value(QStringLiteral("local")).toBool());
      QTRY_COMPARE_WITH_TIMEOUT(named(QStringLiteral("docs")).value(QStringLiteral("below")).toInt(), 3, runtime_wait_ms);
      // The runtime measures each directory after it listed them.
      QTRY_VERIFY_WITH_TIMEOUT(named(QStringLiteral("docs")).value(QStringLiteral("measured")).toBool(), runtime_wait_ms);

      // `3j` then `l` unfolds the documents; the keys move as Neovim's.
      press(QStringLiteral("3j"));
      QCOMPARE(selected(), QStringLiteral("docs"));
      press(QStringLiteral("l"));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("usage.md")).isEmpty(), runtime_wait_ms);
      QCOMPARE(named(QStringLiteral("usage.md")).value(QStringLiteral("unstaged")).toString(), QStringLiteral("M"));
      QCOMPARE(named(QStringLiteral("usage.md")).value(QStringLiteral("depth")).toInt(), 1);
      press(QStringLiteral("G"));
      QCOMPARE(selected(), QStringLiteral("README.md"));
      press(QStringLiteral("gg"));
      QCOMPARE(selected(), QStringLiteral("assets"));

      // The preview of a directory the window lists whole says what weighs the most in it, and
      // how many of its entries the window lists.
      press(QStringLiteral("3j"));
      QCOMPARE(selected(), QStringLiteral("docs"));
      QTRY_VERIFY_WITH_TIMEOUT(!explorer->preview().value(QStringLiteral("heavy")).toList().isEmpty(), runtime_wait_ms);
      QVERIFY(explorer->preview().value(QStringLiteral("heavy")).toList().size() <= 7);
      QVERIFY(std::ranges::any_of(explorer->preview().value(QStringLiteral("facts")).toList(), [](const QVariant& fact) {
        return fact.toMap().value(QStringLiteral("label")) == QStringLiteral("Entries") && fact.toMap().value(QStringLiteral("value")).toString().endsWith(QStringLiteral("visible"));
      }));
      shoot(QStringLiteral("explorer-heaviest"));

      // `]c` goes to the next path git says something of, in the tree's order, and unfolds the
      // directory that hides it: a file git does not track, marked in both of its columns.
      press(QStringLiteral("]c"));
      QTRY_COMPARE_WITH_TIMEOUT(selected(), QStringLiteral("notes.lua"), runtime_wait_ms);
      QCOMPARE(named(QStringLiteral("notes.lua")).value(QStringLiteral("staged")).toString(), QStringLiteral("?"));
      QCOMPARE(named(QStringLiteral("notes.lua")).value(QStringLiteral("unstaged")).toString(), QStringLiteral("?"));
      QVERIFY(named(QStringLiteral("examples")).value(QStringLiteral("expanded")).toBool());
      // `zc` folds the directory it is in, and selects it: the tree is as it was.
      press(QStringLiteral("zc"));
      QCOMPARE(selected(), QStringLiteral("examples"));
      QVERIFY(!named(QStringLiteral("examples")).value(QStringLiteral("expanded")).toBool() && named(QStringLiteral("notes.lua")).isEmpty());
      for (int step = 0; step < 40 && selected() != QStringLiteral("usage.md"); ++step) {
        press(QStringLiteral("j"));
      }

      QCOMPARE(selected(), QStringLiteral("usage.md"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->preview().value(QStringLiteral("diff")).toBool(), runtime_wait_ms);
      QVERIFY(!explorer->preview().value(QStringLiteral("lines")).toList().isEmpty());

      // An agent runs in the pane, and reports the tool it runs as its hooks do: the file it names
      // is touched, which its row and its preview say.
      {
        const auto pane_id = firstPane()->id;
        // The screen is cleared of the line typed, which names where this program is, so a picture
        // taken with the pane in view shows nothing of the machine the test runs on.
        const auto agent = QStringLiteral("printf '\\033[H\\033[2J'; stty -echo; %1 --report-blocked %2 %3 %4\r").arg(shellLiteral(QCoreApplication::applicationFilePath()), shellLiteral(socket_)).arg(pane_id).arg(firstPane()->generation);

        client_->terminals()->input(pane_id, agent.toUtf8());
        QTRY_VERIFY2_WITH_TIMEOUT(screenText(client_->pane(pane_id)->screen, ScreenTextLayout::logical).contains(QStringLiteral("GUI_ATTENTION_READY")), qPrintable(screenText(client_->pane(pane_id)->screen)), runtime_wait_ms);

        QProcess report;

        report.start(runtime_.program(), {QStringLiteral("agent"), QStringLiteral("report-state"), QString::number(pane_id), QStringLiteral("working"), QStringLiteral("--event"), QStringLiteral("» Edit explorer-fixture/telar/docs/usage.md"), QStringLiteral("--socket"), socket_});
        QVERIFY(report.waitForFinished(runtime_wait_ms));
        QVERIFY2(report.exitCode() == 0, report.readAllStandardError().constData());
      }

      QTRY_COMPARE_WITH_TIMEOUT(named(QStringLiteral("usage.md")).value(QStringLiteral("actors")).toList().size(), 1, runtime_wait_ms);
      QCOMPARE(named(QStringLiteral("usage.md")).value(QStringLiteral("actors")).toList().first().toMap().value(QStringLiteral("chip")).toString(), QStringLiteral("1"));
      QVERIFY(named(QStringLiteral("agents.md")).value(QStringLiteral("actors")).toList().isEmpty());
      QTRY_COMPARE_WITH_TIMEOUT(explorer->preview().value(QStringLiteral("activity")).toList().size(), 1, runtime_wait_ms);
      QCOMPARE(explorer->preview().value(QStringLiteral("activity")).toList().first().toMap().value(QStringLiteral("verb")).toString(), QStringLiteral("Edit"));
      shoot(QStringLiteral("explorer-tree"));

      // The pointer asks for the menu of the row: what applies to it, each line with its keys.
      const auto listed = [&](const QString& name) {
        for (int row = 0; row < explorer->rows(0)->rowCount(); ++row) {
          if (record(row).value(QStringLiteral("name")) == name) {
            return window().value(QStringLiteral("top")).toInt() + row;
          }
        }

        return -1;
      };
      constexpr QPointF menu_place{330, 250};

      explorer->openMenu(0, listed(QStringLiteral("usage.md")), menu_place);
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("menu"));

      auto menu_lines = explorer->menu().value(QStringLiteral("lines")).toList();

      QVERIFY(menu_lines.size() > 16);
      QVERIFY(menu_lines.value(0).toMap().value(QStringLiteral("current")).toBool());
      QCOMPARE(menu_lines.value(0).toMap().value(QStringLiteral("keys")).toString(), QStringLiteral("<CR>"));
      // An agent runs in the pane now: Enter mentions the file to it.
      QVERIFY2(menu_lines.value(0).toMap().value(QStringLiteral("label")).toString().startsWith(QStringLiteral("Mention")), qPrintable(menu_lines.value(0).toMap().value(QStringLiteral("label")).toString()));
      QVERIFY(menu_lines.value(3).toMap().value(QStringLiteral("rule")).toBool());
      QCOMPARE(menu_lines.value(4).toMap().value(QStringLiteral("label")).toString(), QStringLiteral("Rename"));
      shoot(QStringLiteral("explorer-menu"));
      // The keys move in it, and a line runs what its key runs: here `cw`.
      press(QStringLiteral("j"));
      menu_lines = explorer->menu().value(QStringLiteral("lines")).toList();
      QVERIFY(!menu_lines.value(0).toMap().value(QStringLiteral("current")).toBool() && menu_lines.value(1).toMap().value(QStringLiteral("current")).toBool());
      explorer->chooseMenu(4);
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("insert"));
      QVERIFY(explorer->menu().isEmpty());
      explorer->cancel();
      // Shift+F10 asks for it on the selected row, and Escape closes it.
      QVERIFY(explorer->key(Qt::Key_F10, QString{}, Qt::ShiftModifier));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("menu"));
      QVERIFY(explorer->key(Qt::Key_Escape, QString{}, Qt::NoModifier));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("normal"));
      QCOMPARE(selected(), QStringLiteral("usage.md"));

      // A rename is a change typed, not written: the plan shows it, and `y` applies it.
      press(QStringLiteral("cw"));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("insert"));
      QCOMPARE(explorer->line().value(QStringLiteral("prefill")).toString(), QStringLiteral("usage.md"));
      shoot(QStringLiteral("explorer-name"));
      explorer->submit(QStringLiteral("guide.md"));
      QVERIFY(named(QStringLiteral("guide.md")).value(QStringLiteral("renamed")).toBool());
      QVERIFY(QFile::exists(root + QStringLiteral("/docs/usage.md")));
      press(QStringLiteral("k"));
      press(QStringLiteral("dd"));
      QVERIFY(named(QStringLiteral("sidebar.md")).value(QStringLiteral("removed")).toBool());
      press(QStringLiteral("o"));
      explorer->submit(QStringLiteral("notes/"));
      shoot(QStringLiteral("explorer-pending"));
      explorer->run(QStringLiteral("w"));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("plan"));
      QCOMPARE(explorer->plan().size(), 3);
      QCOMPARE(explorer->plan().value(0).toMap().value(QStringLiteral("verb")).toString(), QStringLiteral("CREATE"));
      QCOMPARE(explorer->plan().value(1).toMap().value(QStringLiteral("verb")).toString(), QStringLiteral("MOVE"));
      QCOMPARE(explorer->plan().value(2).toMap().value(QStringLiteral("verb")).toString(), QStringLiteral("DELETE"));
      // A line says the size of what it changes. That an agent named the file since it changed
      // is said when its report came a second or more after the fixture was written, so only
      // what the line may say is checked here; the feature's tests check when.
      QVERIFY(explorer->plan().value(0).toMap().value(QStringLiteral("size")).toString().isEmpty());
      QVERIFY(!explorer->plan().value(2).toMap().value(QStringLiteral("size")).toString().isEmpty());

      const auto touched_note = explorer->plan().value(1).toMap().value(QStringLiteral("warning")).toString();

      QVERIFY2(touched_note.isEmpty() || touched_note == QStringLiteral("an agent touched it since it was listed"), qPrintable(touched_note));
      QVERIFY(explorer->plan().value(2).toMap().value(QStringLiteral("warning")).toString().isEmpty());
      shoot(QStringLiteral("explorer-plan"));
      press(QStringLiteral("y"));
      QTRY_VERIFY_WITH_TIMEOUT(QFile::exists(root + QStringLiteral("/docs/guide.md")), runtime_wait_ms);
      QVERIFY(!QFile::exists(root + QStringLiteral("/docs/usage.md")));
      QVERIFY(!QFile::exists(root + QStringLiteral("/docs/sidebar.md")));
      QVERIFY(QFileInfo{root + QStringLiteral("/docs/notes")}.isDir());
      QTRY_COMPARE_WITH_TIMEOUT(explorer->line().value(QStringLiteral("edits")).toInt(), 0, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("guide.md")).isEmpty() && named(QStringLiteral("usage.md")).isEmpty(), runtime_wait_ms);

      // `u` with nothing pending takes the plan back, once a yes says so.
      press(QStringLiteral("u"));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("question"));
      QCOMPARE(explorer->line().value(QStringLiteral("tone")).toString(), QStringLiteral("ask"));
      press(QStringLiteral("y"));
      QTRY_VERIFY_WITH_TIMEOUT(QFile::exists(root + QStringLiteral("/docs/usage.md")) && QFile::exists(root + QStringLiteral("/docs/sidebar.md")), runtime_wait_ms);
      QVERIFY(!QFile::exists(root + QStringLiteral("/docs/guide.md")));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("usage.md")).isEmpty(), runtime_wait_ms);

      // A row dragged onto a directory is a change to write, as `dd` and `p` there: nothing moves
      // on the disk, and `u` takes it back. The directory a row is in does not take it.
      QCOMPARE(explorer->grab(0, listed(QStringLiteral("usage.md"))), 1);
      // Out of the window the row is its path, and a file of this machine a file URL as well.
      {
        const auto outside = explorer->draggedData();

        QCOMPARE(outside->text(), root + QStringLiteral("/docs/usage.md"));
        QCOMPARE(outside->urls(), QList<QUrl>{QUrl::fromLocalFile(root + QStringLiteral("/docs/usage.md"))});
      }

      // The hints say what `p` would put now, in one line more: the list shows a row less, and
      // is moved to show its first rows again.
      explorer->scroll(0, -window().value(QStringLiteral("top")).toInt());
      QVERIFY(listed(QStringLiteral("assets")) >= 0 && listed(QStringLiteral("usage.md")) >= 0);
      QCOMPARE(explorer->aim(0, listed(QStringLiteral("docs")), false, false).value(QStringLiteral("count")).toInt(), 0);
      QCOMPARE(explorer->aim(0, listed(QStringLiteral("assets")), false, false).value(QStringLiteral("row")).toInt(), listed(QStringLiteral("assets")));
      explorer->drop(0, listed(QStringLiteral("assets")), false, false);
      QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 1);
      QVERIFY(explorer->line().value(QStringLiteral("message")).toString().startsWith(QStringLiteral("1 to move into assets")));
      QVERIFY(QFile::exists(root + QStringLiteral("/docs/usage.md")) && !QFile::exists(root + QStringLiteral("/assets/usage.md")));
      press(QStringLiteral("u"));
      QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 0);

      // The directory that took the row was unfolded to show it there, and lists its entry once
      // the runtime answers, which moves every row below it. The pointer goes to rows once that
      // is so, from the top of the window, where each of them is in view.
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("logo.svg")).isEmpty(), runtime_wait_ms);
      explorer->type(QStringLiteral("gg"));
      QTRY_COMPARE(listed(QStringLiteral("assets")), 0);
      QVERIFY(listed(QStringLiteral("remote.md")) > 0 && listed(QStringLiteral("sidebar.md")) > 0);

      // The pointer itself: a right click asks for the menu where it is, a click elsewhere closes
      // it, and a press, a move and a release drag the row under it.
      const auto* overlay = test::visualItems(*window_->contentItem(), QStringLiteral("explorerOverlay")).value(0);
      const auto* rows_area = test::visualItems(*window_->contentItem(), QStringLiteral("explorerRows")).value(0);

      QVERIFY(overlay != nullptr && rows_area != nullptr);

      // The middle of a row, where the list draws it: each says where it starts below the first
      // one shown and how tall it is, in hundredths of one of the design's pixels.
      const auto over = [&](const QString& name) {
        constexpr qreal rows_inset = 4;
        constexpr qreal hundredths = 100;
        constexpr qreal half = 2;
        const auto shown_row = record(listed(name) - window().value(QStringLiteral("top")).toInt());
        const auto middle = (shown_row.value(QStringLiteral("offset")).toReal() + (shown_row.value(QStringLiteral("tall")).toReal() / half)) / hundredths;

        return rows_area->mapToScene({rows_area->width() / 3, (rows_inset + middle) * overlay->property("ratio").toReal()}).toPoint();
      };

      // A click on the row that is selected folds its directory, and one more unfolds it; far
      // enough apart not to be the two halves of a double click.
      const auto apart_ms = QGuiApplication::styleHints()->mouseDoubleClickInterval() + 100;

      QCOMPARE(selected(), QStringLiteral("assets"));
      QVERIFY(named(QStringLiteral("assets")).value(QStringLiteral("expanded")).toBool());
      QTest::qWait(apart_ms);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("assets")));
      QTRY_VERIFY(!named(QStringLiteral("assets")).value(QStringLiteral("expanded")).toBool() && named(QStringLiteral("logo.svg")).isEmpty());
      QTest::qWait(apart_ms);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("assets")));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("logo.svg")).isEmpty(), runtime_wait_ms);
      QTest::qWait(apart_ms);

      // A click on a directory of the path the head shows roots the window there, and `<C-o>`
      // comes back from it.
      {
        const auto* crumbs = test::visualItems(*window_->contentItem(), QStringLiteral("explorerCrumbs")).value(0);

        QVERIFY(crumbs != nullptr);
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, crumbs->mapToScene({crumbs->width() / 3, crumbs->height() / 2}).toPoint());

        const auto climbed = window().value(QStringLiteral("rootPath")).toString();

        QVERIFY2(climbed != root && root.startsWith(climbed + QLatin1Char('/')), qPrintable(climbed));
        QVERIFY(explorer->key(Qt::Key_O, QStringLiteral("o"), static_cast<int>(NativeKeyAdapter::control_modifier)));
        QCOMPARE(window().value(QStringLiteral("rootPath")).toString(), root);
        QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("logo.svg")).isEmpty(), runtime_wait_ms);
        explorer->type(QStringLiteral("gg"));
        QTRY_COMPARE(listed(QStringLiteral("assets")), 0);
      }

      // The name of a row starts being typed with the caret where its key puts it, and Escape
      // ends it as Enter does: what was typed is the change.
      {
        auto* name_field = window_->findChild<QQuickItem*>(QStringLiteral("explorerName"));

        QVERIFY(name_field != nullptr);
        explorer->type(QStringLiteral("G"));
        QCOMPARE(selected(), QStringLiteral("README.md"));
        press(QStringLiteral("cw"));
        QTRY_COMPARE(name_field->property("selectedText").toString(), QStringLiteral("README"));
        explorer->cancel();
        press(QStringLiteral("a"));
        QTRY_COMPARE(name_field->property("cursorPosition").toInt(), 9);
        QVERIFY(name_field->property("selectedText").toString().isEmpty());
        explorer->cancel();
        press(QStringLiteral("i"));
        QTRY_COMPARE(name_field->property("cursorPosition").toInt(), 0);
        QVERIFY(name_field->property("activeFocus").toBool());
        name_field->setProperty("text", QStringLiteral("READ.md"));
        telar::qt::test::keyClick(window_, Qt::Key_Escape);
        QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("normal"));
        QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 1);
        QVERIFY(named(QStringLiteral("READ.md")).value(QStringLiteral("renamed")).toBool());
        press(QStringLiteral("u"));
        QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 0);
        explorer->type(QStringLiteral("gg"));
        QTRY_COMPARE(listed(QStringLiteral("assets")), 0);
      }

      telar::qt::test::mouseClick(window_, Qt::RightButton, Qt::NoModifier, over(QStringLiteral("agents.md")));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("menu"));
      QCOMPARE(selected(), QStringLiteral("agents.md"));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("assets")));
      QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("normal"));
      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("remote.md")));
      telar::qt::test::mouseMove(window_, over(QStringLiteral("sidebar.md")));
      telar::qt::test::mouseMove(window_, over(QStringLiteral("assets")));
      QTRY_VERIFY(overlay->property("dragging").toBool());
      QCOMPARE(overlay->property("dragCount").toInt(), 1);
      QCOMPARE(overlay->property("dropRow").toInt(), listed(QStringLiteral("assets")));
      shoot(QStringLiteral("explorer-drag"));
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("assets")));
      QVERIFY(!overlay->property("dragging").toBool());
      QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 1);
      QVERIFY(QFile::exists(root + QStringLiteral("/docs/remote.md")));
      press(QStringLiteral("u"));
      QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 0);

      // Taken past the window's edge the row is another program's: the explorer drags it no
      // more, changes nothing, and what it gives of it is the file's path and its URL.
      {
        const QPoint past_edge{-12, over(QStringLiteral("sidebar.md")).y()};

        telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("remote.md")));
        telar::qt::test::mouseMove(window_, over(QStringLiteral("sidebar.md")));
        QTRY_VERIFY(overlay->property("dragging").toBool());
        telar::qt::test::mouseMove(window_, past_edge);
        QTRY_VERIFY(!overlay->property("dragging").toBool());

        const auto outside = explorer->draggedData();

        QCOMPARE(outside->text(), root + QStringLiteral("/docs/remote.md"));
        QCOMPARE(outside->urls(), QList<QUrl>{QUrl::fromLocalFile(root + QStringLiteral("/docs/remote.md"))});
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, past_edge);
        QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 0);
        QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("normal"));
      }

      // A file dragged in from outside the window is held as rows dragged are, and let go on a
      // directory it is a copy to write: nothing is written by the drop.
      {
        QMimeData files;

        files.setUrls({QUrl::fromLocalFile(root + QStringLiteral("/justfile"))});

        const auto target = over(QStringLiteral("docs"));
        QDragEnterEvent enter{target, Qt::CopyAction, &files, Qt::LeftButton, Qt::NoModifier};

        QCoreApplication::sendEvent(window_, &enter);

        QDragMoveEvent move{target, Qt::CopyAction, &files, Qt::LeftButton, Qt::NoModifier};

        QCoreApplication::sendEvent(window_, &move);
        QTRY_VERIFY(overlay->property("draggingIn").toBool());
        QCOMPARE(overlay->property("dragCount").toInt(), 1);
        QVERIFY(listed(QStringLiteral("docs")) >= 0);
        QCOMPARE(overlay->property("dropRow").toInt(), listed(QStringLiteral("docs")));

        QDropEvent let_go{QPointF{target}, Qt::CopyAction, &files, Qt::LeftButton, Qt::NoModifier};

        QCoreApplication::sendEvent(window_, &let_go);
        QVERIFY(!overlay->property("dragging").toBool());
        QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 1);
        QVERIFY(explorer->line().value(QStringLiteral("message")).toString().startsWith(QStringLiteral("1 to copy into docs")));
        QVERIFY(!QFile::exists(root + QStringLiteral("/docs/justfile")));
        press(QStringLiteral("u"));
        QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 0);
        // What is no file of this machine is not taken.
        QCOMPARE(explorer->grabFiles({QUrl{QStringLiteral("https://example.invalid/page")}}), 0);
        QVERIFY(explorer->line().value(QStringLiteral("message")).toString().startsWith(QStringLiteral("Only files of this machine")));
      }

      // The changes lens lists what git says; a filter narrows a listing; `q` closes the explorer.
      explorer->run(QStringLiteral("changes"));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("usage.md")).isEmpty(), runtime_wait_ms);
      QCOMPARE(record(0).value(QStringLiteral("kind")).toString(), QStringLiteral("header"));
      shoot(QStringLiteral("explorer-changes"));
      // The rows are laid by their own heights: a heading is taller than a file and a line of a
      // diff shorter. The pointer finds a row where it is drawn, below a diff that is unfolded.
      {
        constexpr int entry_tall = 2200;
        constexpr int header_tall = 2575;
        constexpr int diff_tall = 1705;
        const auto shown = [&](const QString& name) {
          return listed(name) - window().value(QStringLiteral("top")).toInt();
        };

        const auto before = selected();

        QCOMPARE(record(0).value(QStringLiteral("tall")).toInt(), header_tall);
        QCOMPARE(record(1).value(QStringLiteral("offset")).toInt(), header_tall);
        QCOMPARE(record(1).value(QStringLiteral("tall")).toInt(), entry_tall);
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("usage.md")));
        QTRY_COMPARE(selected(), QStringLiteral("usage.md"));
        press(QStringLiteral("="));
        QTRY_COMPARE_WITH_TIMEOUT(record(shown(QStringLiteral("usage.md")) + 1).value(QStringLiteral("kind")).toString(), QStringLiteral("diff"), runtime_wait_ms);

        const auto first_line = shown(QStringLiteral("usage.md")) + 1;
        auto lines = 0;

        while (record(first_line + lines).value(QStringLiteral("kind")).toString() == QStringLiteral("diff")) {
          QCOMPARE(record(first_line + lines).value(QStringLiteral("tall")).toInt(), diff_tall);
          ++lines;
        }

        QVERIFY(lines > 3);
        QCOMPARE(record(first_line + lines).value(QStringLiteral("offset")).toInt(), record(first_line).value(QStringLiteral("offset")).toInt() + (lines * diff_tall));
        shoot(QStringLiteral("explorer-diff"));
        QTest::qWait(apart_ms);
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("notes.lua")));
        QTRY_COMPARE(selected(), QStringLiteral("notes.lua"));
        QTest::qWait(apart_ms);
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("usage.md")));
        QTRY_COMPARE(selected(), QStringLiteral("usage.md"));
        press(QStringLiteral("="));
        QTRY_VERIFY(record(shown(QStringLiteral("usage.md")) + 1).value(QStringLiteral("kind")).toString() != QStringLiteral("diff"));
        QTest::qWait(apart_ms);
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, over(before));
        QTRY_COMPARE(selected(), before);
      }

      // The lens of touches lists the file the agent touched, with how and who.
      explorer->run(QStringLiteral("touched"));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("usage.md")).isEmpty(), runtime_wait_ms);
      QCOMPARE(named(QStringLiteral("usage.md")).value(QStringLiteral("verb")).toString(), QStringLiteral("Edit"));
      QCOMPARE(named(QStringLiteral("usage.md")).value(QStringLiteral("lead")).toString(), QStringLiteral("docs/"));
      QVERIFY(!named(QStringLiteral("usage.md")).value(QStringLiteral("ago")).toString().isEmpty());
      shoot(QStringLiteral("explorer-touched"));
      explorer->run(QStringLiteral("tree"));
      // The tree ends with what its root leaves out, on a row taller than a file's, and the list
      // ends where that row ends.
      {
        constexpr int note_tall = 2850;
        const auto before = selected();

        press(QStringLiteral("G"));

        const auto last = record(explorer->rows(0)->rowCount() - 1);

        QCOMPARE(last.value(QStringLiteral("kind")).toString(), QStringLiteral("note"));
        QCOMPARE(last.value(QStringLiteral("tall")).toInt(), note_tall);
        QVERIFY(last.value(QStringLiteral("offset")).toInt() + note_tall <= window().value(QStringLiteral("room")).toInt());
        QCOMPARE(window().value(QStringLiteral("extent")).toInt() - window().value(QStringLiteral("above")).toInt(), last.value(QStringLiteral("offset")).toInt() + note_tall);
        shoot(QStringLiteral("explorer-end"));

        // In a window too short for it, the preview of a file's text is reached with the wheel,
        // and another selection starts at its top.
        {
          constexpr int short_height = 560;
          constexpr int wheel_notch = 120;
          const auto full = window_->size();
          const auto room = window().value(QStringLiteral("room")).toInt();
          const auto* preview = test::visualItems(*window_->contentItem(), QStringLiteral("explorerPreview")).value(0);

          QVERIFY(preview != nullptr);
          QCOMPARE(preview->property("contentY").toReal(), 0.0);
          window_->resize(full.width(), short_height);
          QTRY_VERIFY(preview->property("contentHeight").toReal() > preview->height());

          const auto place = preview->mapToScene({preview->width() / 2, preview->height() / 2});
          QWheelEvent wheel{place, window_->mapToGlobal(place.toPoint()), {}, {0, -wheel_notch}, Qt::NoButton, Qt::NoModifier, Qt::NoScrollPhase, false};

          QCoreApplication::sendEvent(window_, &wheel);
          QTRY_VERIFY(preview->property("contentY").toReal() > 0);
          shoot(QStringLiteral("explorer-preview-scrolled"));
          press(QStringLiteral("k"));
          QTRY_COMPARE(preview->property("contentY").toReal(), 0.0);
          window_->resize(full);
          QTRY_COMPARE(window().value(QStringLiteral("room")).toInt(), room);
        }

        press(QStringLiteral("gg"));
        for (int step = 0; step < 60 && selected() != before; ++step) {
          press(QStringLiteral("j"));
        }

        QCOMPARE(selected(), before);
      }

      // The filter asks the runtime for every path below the root: a file of a directory the
      // window never unfolded shows, with the path that leads to it.
      press(QStringLiteral("/"));
      explorer->typed(QStringLiteral("base.cpp"));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("base.cppm")).isEmpty(), runtime_wait_ms);
      QCOMPARE(named(QStringLiteral("base.cppm")).value(QStringLiteral("kind")).toString(), QStringLiteral("match"));
      QCOMPARE(named(QStringLiteral("base.cppm")).value(QStringLiteral("lead")).toString(), QStringLiteral("lib/base/"));
      QVERIFY(named(QStringLiteral("agents.md")).isEmpty());
      QTRY_VERIFY_WITH_TIMEOUT(window().value(QStringLiteral("filter")).toString().startsWith(QStringLiteral("/base.cpp 1")), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(explorer->preview().value(QStringLiteral("name")).toString(), QStringLiteral("base.cppm"), runtime_wait_ms);
      // The picture shows the filter in its field, as when it is typed there.
      if (auto* field = window_->findChild<QQuickItem*>(QStringLiteral("explorerCommand"))) {
        field->setProperty("text", QStringLiteral("base.cpp"));
      }

      shoot(QStringLiteral("explorer-filter"));
      explorer->typed(QStringLiteral("USAGE"));
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("usage.md")).isEmpty() && named(QStringLiteral("base.cppm")).isEmpty(), runtime_wait_ms);
      // While the filter is typed, the arrows and Control with n and p move among what it found.
      explorer->typed(QStringLiteral("md"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->rows(0)->rowCount() > 2 && !selected().isEmpty(), runtime_wait_ms);
      {
        const auto first = selected();

        telar::qt::test::keyClick(window_, Qt::Key_Down);
        QTRY_VERIFY(selected() != first);
        telar::qt::test::keyClick(window_, Qt::Key_P, NativeKeyAdapter::control_modifier);
        QTRY_COMPARE(selected(), first);
        QCOMPARE(explorer->line().value(QStringLiteral("mode")).toString(), QStringLiteral("search"));
      }

      explorer->cancel();
      QTRY_VERIFY_WITH_TIMEOUT(!named(QStringLiteral("agents.md")).isEmpty(), runtime_wait_ms);

      // `<Tab>` completes the directory a command goes to.
      press(QStringLiteral(":"));
      explorer->complete(QStringLiteral("e exa"));
      QTRY_COMPARE_WITH_TIMEOUT(explorer->line().value(QStringLiteral("completion")).toString(), QStringLiteral("e examples/"), runtime_wait_ms);
      explorer->cancel();
      press(QStringLiteral("?"));
      shoot(QStringLiteral("explorer-help"));
      press(QStringLiteral("q"));

      // `<C-w>T` stands the explorer as a pane of the tab, which the runtime makes beside the
      // pane that had the focus: it is drawn in the room the tab's layout gives that pane.
      const auto shell = firstPane()->id;
      const auto focusedPane = [&] {
        return focusedPaneId();
      };
      // The frame of the pane the explorer stands as, in the window: the rightmost of the two.
      const auto explorerFrame = [&] {
        QRectF frame;

        for (const auto* item : test::visualItems(*window_->contentItem(), QStringLiteral("paneFrame"))) {
          const QRectF candidate{item->mapToScene({0, 0}), QSizeF{item->width(), item->height()}};
          if (item->isVisible() && candidate.left() > frame.left()) {
            frame = candidate;
          }
        }

        return frame;
      };

      press(QStringLiteral("gg"));

      const auto before_pin = selected();

      explorer->run(QStringLiteral("pin"));
      QTRY_VERIFY_WITH_TIMEOUT(explorer->pinned(), runtime_wait_ms);
      QVERIFY(explorer->focused() && explorer->showing());
      QCOMPARE(selected(), before_pin);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::explorer);
      QTRY_COMPARE(client_->panes()->rows()->rowCount(), 2);

      const auto stood = focusedPane();

      QVERIFY(stood != 0 && stood != shell);
      // Once the panes are at rest, the explorer is inside the frame of its own.
      QTRY_VERIFY(explorerFrame().width() > 0 && explorerFrame().adjusted(-1, -1, 1, 1).contains(QRectF{overlay->mapToScene({0, 0}), QSizeF{overlay->width(), overlay->height()}}));
      QTRY_VERIFY(overlay->width() > explorerFrame().width() * 0.8 && overlay->height() > explorerFrame().height() * 0.8);
      QVERIFY(!explorer->preview().value(QStringLiteral("shown")).toBool() || overlay->property("previewWidth").toReal() == 0);
      shoot(QStringLiteral("explorer-pinned"));

      // The key that opened it returns the keys to the pane: what is typed then is the pane's.
      client_->commands()->execute(window_actions::Action::explorer);
      QTRY_VERIFY(explorer->showing() && !explorer->focused());
      QCOMPARE(focusedPane(), shell);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::none);

      // The command line sees it as a pane of the tab, and is told it is of another kind when it
      // asks for what only a terminal has.
      {
        QProcess listed;
        QProcess read;

        listed.start(runtime_.program(), {QStringLiteral("pane"), QStringLiteral("get"), QString::number(stood), QStringLiteral("--socket"), socket_});
        QVERIFY(listed.waitForFinished(runtime_wait_ms));
        QVERIFY2(listed.exitStatus() == QProcess::NormalExit && listed.exitCode() == 0, listed.readAllStandardError().constData());
        read.start(runtime_.program(), {QStringLiteral("pane"), QStringLiteral("read"), QString::number(stood), QStringLiteral("--socket"), socket_});
        QVERIFY(read.waitForFinished(runtime_wait_ms));
        QVERIFY(read.exitStatus() == QProcess::NormalExit && read.exitCode() == 1);
        QVERIFY(read.readAllStandardError().contains("of another kind"));
      }

      const auto at_rest = selected();

      QTRY_VERIFY(window_->activeFocusItem() != nullptr && !overlay->isAncestorOf(window_->activeFocusItem()));
      telar::qt::test::keyClick(window_, Qt::Key_J);
      QCOMPARE(selected(), at_rest);
      shoot(QStringLiteral("explorer-pinned-unfocused"));

      // The key that moves the focus to the right enters it, as it enters any pane; the one to
      // the left, from its first window, returns to the pane.
      client_->commands()->execute(window_actions::Action::focus_right);
      QTRY_VERIFY(explorer->focused());
      QCOMPARE(focusedPane(), stood);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::explorer);
      press(QStringLiteral("j"));
      QVERIFY(selected() != at_rest);
      client_->commands()->execute(window_actions::Action::focus_left);
      QTRY_VERIFY(!explorer->focused() && explorer->showing());
      QCOMPARE(focusedPane(), shell);

      // Rows dragged out of it onto the pane are given to the pane, which is marked meanwhile.
      const QQuickItem* pane_frame = nullptr;

      for (const auto* item : test::visualItems(*window_->contentItem(), QStringLiteral("paneFrame"))) {
        if (item->isVisible() && (pane_frame == nullptr || item->mapToScene({0, 0}).x() < pane_frame->mapToScene({0, 0}).x())) {
          pane_frame = item;
        }
      }

      QVERIFY(pane_frame != nullptr);

      const auto on_pane = pane_frame->mapToScene({pane_frame->width() / 2, pane_frame->height() / 2}).toPoint();

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, over(QStringLiteral("cmake")));
      QTRY_VERIFY(explorer->focused());
      QCOMPARE(focusedPane(), stood);
      telar::qt::test::mouseMove(window_, over(QStringLiteral("dev")));
      telar::qt::test::mouseMove(window_, on_pane);
      QTRY_VERIFY(overlay->property("dragging").toBool());
      QCOMPARE(overlay->property("dropPane").toString(), QString::number(shell));
      shoot(QStringLiteral("explorer-pinned-drop"));
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, on_pane);
      QVERIFY(!overlay->property("dragging").toBool() && explorer->showing());
      QCOMPARE(explorer->line().value(QStringLiteral("edits")).toInt(), 0);
      // What the pane was given, and the key typed before it, stay on its line: the line is
      // cleared, so the agent ends with its input when this case does.
      client_->terminals()->input(shell, QByteArrayLiteral("\x15"));

      // Its windows split inside its pane, and the key that moves the focus goes through them
      // before it leaves the pane. The agent that was mentioned has the focus: the explorer's
      // pane takes it back.
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(stood));
      QTRY_VERIFY(explorer->focused());
      press(QStringLiteral("<C-w>v"));
      QCOMPARE(explorer->windows().size(), 2);
      shoot(QStringLiteral("explorer-pinned-two"));
      client_->commands()->execute(window_actions::Action::focus_left);
      QVERIFY(explorer->focused());
      QCOMPARE(focusedPane(), stood);
      press(QStringLiteral("<C-w>l"));
      press(QStringLiteral("<C-w>q"));
      QCOMPARE(explorer->windows().size(), 1);

      // Another tab shows: the explorer is of the tab it stands in, and is there on the way back
      // with the windows it had, which its runtime kept.
      const auto root_before = explorer->windows().value(0).toMap().value(QStringLiteral("root")).toString();

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_VERIFY_WITH_TIMEOUT(!explorer->showing() && terminalReady(), runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::none);
      client_->commands()->execute(window_actions::Action::close_tab);
      QTRY_VERIFY_WITH_TIMEOUT(explorer->showing() && explorer->pinned(), runtime_wait_ms);
      QCOMPARE(explorer->windows().value(0).toMap().value(QStringLiteral("root")).toString(), root_before);
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(stood));
      QTRY_VERIFY(explorer->focused());

      // Over the panes again its pane closes, and the pane that was split has the tab whole.
      explorer->run(QStringLiteral("pin"));
      QVERIFY(!explorer->pinned() && explorer->focused() && explorer->showing());
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QVERIFY(explorer->showing() && !explorer->pinned());
      press(QStringLiteral("q"));
      QVERIFY(!explorer->showing());
      QCOMPARE(client_->dialogs()->kind(), Store::Dialog::none);
      QCOMPARE(client_->status()->error(), QString{});
      QCOMPARE(errors_, QString{});
    }

    // A program in a pane hands the window a document: it covers the pane while the program
    // runs, scrolls by key, and goes away when the program quits.
    [[qt::slot]] void nativeDocumentCoversThePane() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());

      QVERIFY(terminal != nullptr);
      terminal->forceActiveFocus();
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      QFile source{directory.filePath(QStringLiteral("document.md"))};

      QVERIFY(source.open(QIODevice::WriteOnly));
      QByteArray markdown = "# Native document\n\nSome **strong** text, `code` and a [link](https://example.com).\n\n"
                            "> [!NOTE]\n> A callout.\n\n| Name | Value |\n| :--- | ----: |\n| one | 1 |\n\n```sh\nif true; then echo code; fi\n```\n\n";

      // Enough items that the document overflows the pane and the view scrolls.
      constexpr int list_items = 60;

      for (int index = 0; index < list_items; ++index) {
        markdown += "- item " + QByteArray::number(index) + "\n";
      }

      source.write(markdown);
      source.close();
      const auto pane_id = firstPane()->id;
      const auto command = QStringLiteral("'%1' render markdown --format native --pager '%2'\r").arg(qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME"), source.fileName());

      QVERIFY(client_->terminals()->input(pane_id, command.toUtf8()));
      QTRY_VERIFY_WITH_TIMEOUT(firstPane()->document_shown, runtime_wait_ms);
      const auto* view = test::visualItems(*window_->contentItem(), QStringLiteral("documentView")).value(0);
      const auto* list = test::visualItems(*window_->contentItem(), QStringLiteral("documentList")).value(0);

      QVERIFY(view != nullptr && list != nullptr);
      QTRY_VERIFY(view->isVisible() && list->property("count").toInt() == static_cast<int>(firstPane()->document.blocks.size()));
      // Its fenced shell comes in the theme's syntax colours.
      QTRY_VERIFY(std::ranges::any_of(test::visualItems(*window_->contentItem(), QStringLiteral("documentCode")), [](const QQuickItem* item) {
        return item->property("text").toString().contains(QStringLiteral("<span style=\"color:"));
      }));

      const auto top = list->property("contentY").toReal();
      QKeyEvent down{QEvent::KeyPress, Qt::Key_J, Qt::NoModifier, QStringLiteral("j")};

      QCoreApplication::sendEvent(terminal, &down);
      QTRY_VERIFY(list->property("contentY").toReal() > top);

      QKeyEvent quit{QEvent::KeyPress, Qt::Key_Q, Qt::NoModifier, QStringLiteral("q")};

      QCoreApplication::sendEvent(terminal, &quit);
      QTRY_VERIFY_WITH_TIMEOUT(!firstPane()->document_shown, runtime_wait_ms);
      QTRY_VERIFY(!view->isVisible());
      QCOMPARE(client_->status()->error(), QString{});
    }

    // A program prints a document's text between the sequences that begin and end it: the window
    // draws the document in place of those rows, in the rows it takes, and the shell goes on below.
    [[qt::slot]] void inlineDocumentTakesThePlaceOfItsRows() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());

      QVERIFY(terminal != nullptr);
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      QFile source{directory.filePath(QStringLiteral("inline.md"))};

      QVERIFY(source.open(QIODevice::WriteOnly));
      source.write("# Inline document\n\nSome **strong** text and `code`.\n\n- one\n- two\n\n| Name | Value |\n| :--- | ----: |\n| one | 1 |\n");
      source.close();
      const auto pane_id = firstPane()->id;
      const auto command = QStringLiteral("clear; '%1' render markdown --format native '%2'; printf 'AFTER_INLINE\\n'\r").arg(qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME"), source.fileName());

      QVERIFY(client_->terminals()->input(pane_id, command.toUtf8()));
      const auto placed = [&] {
        const auto documents = terminal->property("documents").toList();

        return documents.size() == 1 && documents.front().toMap().value(QStringLiteral("placed")).toBool();
      };

      QTRY_VERIFY_WITH_TIMEOUT(placed(), runtime_wait_ms);
      const auto& document = firstPane()->inline_documents.front();

      QVERIFY(document.shown && document.view_rows > 0 && document.rows > 0);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(firstPane()->screen).contains(QStringLiteral("AFTER_INLINE")), runtime_wait_ms);

      // A document taller than the pane, printed at its end, leaves the view at the end: the rows
      // after it show, and nothing waits below.
      QFile tall{directory.filePath(QStringLiteral("tall.md"))};

      QVERIFY(tall.open(QIODevice::WriteOnly));
      constexpr int tall_sections = 12;

      for (int section = 0; section < tall_sections; ++section) {
        tall.write("## Section " + QByteArray::number(section) + "\n\nA paragraph long enough to wrap in a narrow pane, with **strong** text.\n\n- one\n- two\n\n");
      }

      tall.close();
      const auto tall_command = QStringLiteral("'%1' render markdown --format native '%2'; printf 'AFTER_TALL\\n'\r").arg(qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME"), tall.fileName());

      QVERIFY(client_->terminals()->input(pane_id, tall_command.toUtf8()));
      QTRY_VERIFY_WITH_TIMEOUT(firstPane()->inline_documents.size() == 2 && firstPane()->inline_documents.back().view_rows > static_cast<std::uint32_t>(firstPane()->screen.rows()), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(firstPane()->screen).contains(QStringLiteral("AFTER_TALL")), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(terminal->property("rowsBelow").toInt(), 0, runtime_wait_ms);
      const auto cursor_row = terminal->property("cursorRow").toInt();

      QVERIFY2(cursor_row >= 0 && std::cmp_less(cursor_row, firstPane()->screen.rows()), qPrintable(QString::number(cursor_row)));
      // Read from the top, the way back to the end is the jump the view offers.
      QVERIFY(QMetaObject::invokeMethod(terminal, "scrollToFraction", Q_ARG(qreal, 0.0), Q_ARG(bool, false)));
      QTRY_VERIFY_WITH_TIMEOUT(terminal->property("rowsBelow").toInt() > 0, runtime_wait_ms);
      QVERIFY(QMetaObject::invokeMethod(terminal, "scrollToEnd"));
      QTRY_COMPARE_WITH_TIMEOUT(terminal->property("rowsBelow").toInt(), 0, runtime_wait_ms);

      // Once the text they stand for is erased, scrollback and screen, the documents go and the rows
      // show what they hold.
      QVERIFY(client_->terminals()->input(pane_id, QByteArrayLiteral("printf '\\033[3J\\033[2J\\033[HSCREEN_CLEARED\\n'\r")));
      QTRY_VERIFY_WITH_TIMEOUT(firstPane()->inline_documents.empty() && terminal->property("documents").toList().isEmpty(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(firstPane()->screen).contains(QStringLiteral("SCREEN_CLEARED")), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(terminal->property("cursorRow").toInt(), static_cast<int>(firstPane()->screen.cursor().y), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void keyRestoresCursorBlinkPhase() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());

      QVERIFY(terminal != nullptr);
      terminal->forceActiveFocus();
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr && pane->screen.cursor().visible);
      const auto position = pane->screen.cursor();
      const auto cell = terminal->cellSize();
      const auto origin = terminal->mapToScene(QPointF{position.x * cell.width(), position.y * cell.height()});
      const auto scale = window_->effectiveDevicePixelRatio();
      const auto rectangle = QRectF{origin * scale, cell * scale}.toAlignedRect();
      test::TerminalCursor cursor{*terminal};

      cursor.setVisible(true);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto visible = window_->grabWindow().copy(rectangle);

      QVERIFY(!visible.isNull());
      cursor.setVisible(false);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto hidden = window_->grabWindow().copy(rectangle);

      QVERIFY(visible != hidden);

      for (const bool starts_visible : {false, true}) {
        cursor.setVisible(starts_visible);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QKeyEvent event{QEvent::KeyPress, Qt::Key_Shift, Qt::ShiftModifier};

        QCoreApplication::sendEvent(terminal, &event);
        QVERIFY(event.isAccepted());
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QCOMPARE(window_->grabWindow().copy(rectangle), visible);
        QCOMPARE(pane->screen.cursor().x, position.x);
        QCOMPARE(pane->screen.cursor().y, position.y);
      }
    }

    [[qt::slot]] void singlePaneIsFramedInsideTheWorkbench() {
      const auto* terminal = terminalIn(window_->contentItem());
      if (terminal == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QCOMPARE(client_->panes()->rows()->rowCount(), 1);
      const auto fits_framed_content = [this, terminal] {
        const auto bounds = client_->display()->geometry().value(QStringLiteral("terminal")).toRectF();
        const auto density = window_->effectiveDevicePixelRatio();
        const auto resolved = client_->display()->resolveFont(density);
        constexpr std::uint16_t border_cells = 2;
        const auto header_cells = static_cast<std::uint16_t>(std::ceil(ChromeMetrics::logical_pane_header * density / resolved.grid.height));
        const auto columns = static_cast<std::uint16_t>(std::floor(bounds.width() * density / resolved.grid.width) - border_cells);
        // Under its rows the pane keeps none: the workbench keeps half a column at its foot.
        const auto foot = std::min(resolved.grid.width, resolved.grid.height) / 2.0;
        const auto rows = static_cast<std::uint16_t>(std::floor((bounds.height() * density - foot) / resolved.grid.height) - header_cells);
        const QSizeF expected{columns * resolved.grid.width / density, rows * resolved.grid.height / density};
        const QRectF placed{terminal->mapToScene(QPointF{}), expected};
        if (terminal->size() != expected || placed.left() <= bounds.left() || placed.top() <= bounds.top() || !bounds.contains(placed)) {
          return false;
        }

        const auto* pane = firstPane();

        return pane != nullptr && pane->screen.columns() == columns && pane->screen.rows() == rows;
      };

      QVERIFY2(telar::gui::test::waitForGuiCondition(fits_framed_content, runtime_wait_ms), qPrintable(QStringLiteral("window=%1x%2 terminal=%3x%4").arg(window_->width()).arg(window_->height()).arg(terminal->width()).arg(terminal->height())));
    }

    // The user's layer, ~/.config/telar/editor/init.lua, loads over telar's own configuration,
    // and a plugin that cannot work in the window is inert there, which the person is told.
    [[qt::slot]] void editorPaneLoadsTheUserLayer() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const QDir layer{directory_.filePath(QStringLiteral("config/telar/editor"))};
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }

        QDir{layer}.removeRecursively();
      });

      QVERIFY(layer.mkpath(QStringLiteral("lua/layer")));
      // A module of its own, and noice.nvim as LazyVim calls it.
      writeTestFile(layer.filePath(QStringLiteral("lua/layer/init.lua")), "return { said = 'user layer loaded' }\n");
      writeTestFile(layer.filePath(QStringLiteral("init.lua")), "require('noice').setup({ lsp = { progress = { enabled = true } } })\n"
                                                                "if require('noice.lsp').scroll(4) == nil then vim.g.telar_noice_inert = true end\n"
                                                                "vim.api.nvim_create_autocmd('VimEnter', { callback = function() vim.cmd.echomsg(vim.fn.string(require('layer').said)) end })\n");

      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      const auto said = [&](const QString& text) {
        const auto* view = editorView();
        const auto items = view == nullptr ? QVariantList{} : view->messages().value(QStringLiteral("items")).toList();

        return std::ranges::any_of(items, [&](const QVariant& item) {
          return item.toMap().value(QStringLiteral("text")).toString().contains(text);
        });
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(said(QStringLiteral("user layer loaded")), "the user's layer did not load", runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(said(QStringLiteral("noice.nvim is off in telar")), "the person is not told noice.nvim is off", runtime_wait_ms);
      QVERIFY2(!said(QStringLiteral("failed")), "the user's layer failed");
      editorView()->send(QStringLiteral("<Cmd>lua vim.cmd.echomsg(vim.fn.string('inert ' .. tostring(vim.g.telar_noice_inert)))<CR>"));
      QTRY_VERIFY2_WITH_TIMEOUT(said(QStringLiteral("inert true")), "noice.nvim's calls did not reach an inert module", runtime_wait_ms);
    }

    // A language Neovim ships no parser for is highlighted by the one telar brings beside its
    // programs, with nothing installed by the person.
    [[qt::slot]] void editorPaneHighlightsWithTheParsersTelarBrings() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const QTemporaryDir files;
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      const auto said = [&](const QString& text) {
        const auto* view = editorView();
        const auto items = view == nullptr ? QVariantList{} : view->messages().value(QStringLiteral("items")).toList();

        return std::ranges::any_of(items, [&](const QVariant& item) {
          return item.toMap().value(QStringLiteral("text")).toString().contains(text);
        });
      };

      writeTestFile(files.filePath(QStringLiteral("example.py")), "def greet(name):\n    return f'hello {name}'\n");
      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>edit %1<CR>").arg(files.filePath(QStringLiteral("example.py"))));
      editorView()->send(QStringLiteral("<Cmd>lua vim.cmd.echomsg(vim.fn.string('highlighted ' .. tostring(vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()] ~= nil) .. ' ' .. vim.bo.filetype))<CR>"));
      QTRY_VERIFY2_WITH_TIMEOUT(said(QStringLiteral("highlighted true python")), "a Python file is not highlighted by a parser", runtime_wait_ms);
    }

    // Away to another tab and back, an editor's view is made again: it takes the keys at once,
    // and a notice already gone from sight does not come back.
    [[qt::slot]] void editorPaneTakesKeysBackFromAnotherTab() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto original_tab = QString::number(firstPane()->location.tab_id);
      const auto tab_count = client_->tabs()->rows()->rowCount();
      QString editor_tab;
      const auto restore = qScopeGuard([&] {
        if (!editor_tab.isEmpty()) {
          client_->commands()->execute(window_actions::Action::select_tab, editor_tab);
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      const auto shown = [&] {
        QString text;
        const auto* view = editorView();
        const auto* editor = view == nullptr ? nullptr : view->editorState();

        if (editor != nullptr) {
          for (const auto& grid : editor->grids) {
            text += screenText(grid->screen) + QLatin1Char('\n');
          }
        }

        return text;
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editor_tab = QString::number(client_->pane(firstPane()->id)->location.tab_id);
      QTRY_VERIFY_WITH_TIMEOUT(editorView()->hasActiveFocus(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>set noswapfile<CR>"));

      // A notice the editor keeps showing, which the person closes.
      const auto notice = [&] {
        const auto items = editorView()->messages().value(QStringLiteral("items")).toList();
        const auto found = std::ranges::find_if(items, [](const QVariant& item) {
          return item.toMap().value(QStringLiteral("text")).toString().contains(QStringLiteral("seen once"));
        });

        return found == items.end() ? QString{} : found->toMap().value(QStringLiteral("key")).toString();
      };

      editorView()->send(QStringLiteral(":echomsg 'seen once'<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(!notice().isEmpty(), runtime_wait_ms);
      editorView()->dismissMessage(notice());
      QTRY_VERIFY_WITH_TIMEOUT(notice().isEmpty(), runtime_wait_ms);

      client_->commands()->execute(window_actions::Action::select_tab, original_tab);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == original_id, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      client_->commands()->execute(window_actions::Action::select_tab, editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QTRY_VERIFY2_WITH_TIMEOUT(editorView()->hasActiveFocus(), qPrintable(QStringLiteral("the keys are with %1").arg(window_->activeFocusItem() == nullptr ? QStringLiteral("nobody") : QString::fromUtf8(window_->activeFocusItem()->metaObject()->className()) + QLatin1Char(' ') + window_->activeFocusItem()->objectName())), runtime_wait_ms);

      // The screen whole came again, and the notice with it, which stays gone.
      QTRY_VERIFY_WITH_TIMEOUT(editorView()->editorState() != nullptr && editorView()->editorState()->frame != 0, runtime_wait_ms);
      QVERIFY2(notice().isEmpty(), "a notice closed in the pane's last view shows again");

      // Typed into the window, as a person types: the keys reach the editor.
      sendTextKeys(QLatin1StringView{"iback"});
      QTRY_VERIFY2_WITH_TIMEOUT(shown().contains(QStringLiteral("back")), qPrintable(shown()), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Esc><Cmd>enew!<CR>"));
    }

    // A picker left open while another tab is shown is still the one with the keys when its tab
    // comes back: Escape closes it, and the keys return to the editor.
    [[qt::slot]] void editorPickerKeepsTheKeysAcrossTabs() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto original_tab = QString::number(firstPane()->location.tab_id);
      const auto tab_count = client_->tabs()->rows()->rowCount();
      QString editor_tab;
      const auto restore = qScopeGuard([&] {
        if (!editor_tab.isEmpty()) {
          client_->commands()->execute(window_actions::Action::select_tab, editor_tab);
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      const auto pickerOpen = [&] {
        return editorView() != nullptr && editorView()->picker().value(QStringLiteral("open")).toBool();
      };
      // The keys are the picker's while they are its query's: typed, they search.
      const auto pickerHasKeys = [&] {
        const auto fields = test::visualItems(*window_->contentItem(), QStringLiteral("editorPickerSearch"));

        return !fields.empty() && fields.front()->hasActiveFocus();
      };
      const auto query = [&] {
        return editorView()->picker().value(QStringLiteral("query")).toString();
      };
      const auto keysWith = [&] {
        const auto* owner = window_->activeFocusItem();

        return (QStringLiteral("the keys are with %1").arg(owner == nullptr ? QStringLiteral("nobody") : QString::fromUtf8(owner->metaObject()->className()) + QLatin1Char(' ') + owner->objectName())).toUtf8();
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editor_tab = QString::number(client_->pane(firstPane()->id)->location.tab_id);
      QTRY_VERIFY_WITH_TIMEOUT(editorView()->hasActiveFocus(), runtime_wait_ms);

      editorView()->send(QStringLiteral("<Cmd>Telar files<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(pickerOpen(), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(pickerHasKeys(), keysWith().constData(), runtime_wait_ms);
      sendTextKeys(QLatin1StringView{"ab"});
      QTRY_COMPARE_WITH_TIMEOUT(query(), QStringLiteral("ab"), runtime_wait_ms);

      client_->commands()->execute(window_actions::Action::select_tab, original_tab);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == original_id, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      client_->commands()->execute(window_actions::Action::select_tab, editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));

      QVERIFY2(pickerOpen(), "the picker closed with its tab");
      QTRY_VERIFY2_WITH_TIMEOUT(pickerHasKeys(), keysWith().constData(), runtime_wait_ms);
      sendTextKeys(QLatin1StringView{"c"});
      QTRY_COMPARE_WITH_TIMEOUT(query(), QStringLiteral("abc"), runtime_wait_ms);

      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY2_WITH_TIMEOUT(!pickerOpen(), keysWith().constData(), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(editorView()->hasActiveFocus(), keysWith().constData(), runtime_wait_ms);
    }

    // A file chosen in the picker is shown in the window the keys were in, though the picker's
    // preview, a window of Neovim's too, already shows it.
    [[qt::slot]] void editorPickerShowsTheFileItOpens() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const QTemporaryDir files;
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // The text of the editor's grids of one placement, a grid per line.
      const auto shown = [&](application::nvim::NvimPlacement placement) {
        QString text;

        for (const auto& grid : editorView()->editorState()->grids) {
          if (grid->id != 1 && grid->placement == placement) {
            text += screenText(grid->screen) + QLatin1Char('\n');
          }
        }

        return text;
      };
      const auto rows = [&] {
        return editorView()->picker().value(QStringLiteral("rows")).toList();
      };

      writeTestFile(files.filePath(QStringLiteral("one.txt")), "the first file\n");
      writeTestFile(files.filePath(QStringLiteral("two.txt")), "the second file\n");
      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>cd %1 | edit one.txt<CR>").arg(files.path()));
      QTRY_VERIFY_WITH_TIMEOUT(shown(application::nvim::NvimPlacement::window).contains(QStringLiteral("the first file")), runtime_wait_ms);

      editorView()->send(QStringLiteral("<Cmd>Telar files<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(editorView()->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      editorView()->searchPicker(QStringLiteral("two"));
      QTRY_VERIFY_WITH_TIMEOUT(rows().size() == 1, runtime_wait_ms);
      // The preview shows the file before it is chosen.
      QTRY_VERIFY_WITH_TIMEOUT(shown(application::nvim::NvimPlacement::floating).contains(QStringLiteral("the second file")), runtime_wait_ms);

      editorView()->acceptPicker(0);
      QTRY_VERIFY_WITH_TIMEOUT(!editorView()->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(shown(application::nvim::NvimPlacement::floating).isEmpty(), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(shown(application::nvim::NvimPlacement::window).contains(QStringLiteral("the second file")), qPrintable(shown(application::nvim::NvimPlacement::window)), runtime_wait_ms);
    }

    // Control with J or K walks the picker's list as the arrows do, and another query starts on
    // its first entry, wherever the last one was left.
    [[qt::slot]] void editorPickerWalksWithControlAndStartsEachQueryAtTheTop() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const QTemporaryDir files;
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      const auto rows = [&] {
        return editorView()->picker().value(QStringLiteral("rows")).toList().size();
      };
      const auto current = [&] {
        const auto pickers = test::visualItems(*window_->contentItem(), QStringLiteral("editorPicker"));

        return pickers.empty() ? -1 : pickers.front()->property("current").toInt();
      };
      const auto pickerHasKeys = [&] {
        const auto fields = test::visualItems(*window_->contentItem(), QStringLiteral("editorPickerSearch"));

        return !fields.empty() && fields.front()->hasActiveFocus();
      };
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;

      for (const auto* name : {"one.txt", "two.txt", "three.txt"}) {
        writeTestFile(files.filePath(QString::fromLatin1(name)), "text\n");
      }

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>cd %1<CR>").arg(files.path()));
      editorView()->send(QStringLiteral("<Cmd>Telar files<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(editorView()->picker().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(pickerHasKeys(), runtime_wait_ms);
      editorView()->searchPicker(QStringLiteral("txt"));
      QTRY_COMPARE_WITH_TIMEOUT(rows(), 3, runtime_wait_ms);
      QCOMPARE(current(), 0);

      telar::qt::test::keyClick(window_, Qt::Key_J, control);
      telar::qt::test::keyClick(window_, Qt::Key_J, control);
      QCOMPARE(current(), 2);
      telar::qt::test::keyClick(window_, Qt::Key_K, control);
      QCOMPARE(current(), 1);

      editorView()->searchPicker(QStringLiteral("t"));
      QTRY_COMPARE_WITH_TIMEOUT(editorView()->picker().value(QStringLiteral("query")).toString(), QStringLiteral("t"), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(rows(), 3, runtime_wait_ms);
      QCOMPARE(current(), 0);
    }

    // With a single tab page the strip over the editor lists Neovim's buffers: the one shown is
    // lit, one with changes is marked, and a click goes to another. Tab pages take the strip
    // once there is more than one.
    // An editor's windows show the pane's own background, at the pane's opacity, as a
    // terminal's cells do: nothing Neovim left on the default grid under a window is drawn, not
    // even the separator of a split that closed.
    [[qt::slot]] void editorPaneKeepsThePaneOpacity() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }

        client_->loadConfiguration({}, {}, {});
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      const auto separators = [&] {
        return editorView()->property("separators").toList();
      };
      constexpr qreal pane_opacity = 0.3;

      writeTestFile(path, "return {api_version=2,gui={window={background_opacity=1},opacity={pane=0.3}}}");
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);

      // A split leaves its separator on the default grid, where the window stands once it closes.
      editorView()->send(QStringLiteral("<Cmd>vsplit<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(separators().size(), 1, runtime_wait_ms);
      const auto separator = separators().front().toMap();
      const auto cell = editorView()->mapRectToScene({separator.value(QStringLiteral("x")).toReal(), 0, separator.value(QStringLiteral("width")).toReal(), 1});

      editorView()->send(QStringLiteral("<Cmd>only<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(separators().isEmpty(), runtime_wait_ms);
      QTest::qWait(120);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto frame = window_->grabWindow();
      const auto bounds = editorView()->mapRectToScene(editorView()->boundingRect());
      // The most opaque pixel of a row from `left` to `right`, in logical pixels.
      const auto opacity = [&](qreal left, qreal right, qreal y) {
        const auto ratio = window_->devicePixelRatio();
        const auto row = static_cast<int>(y * ratio);
        qreal most = 0;

        for (auto x = static_cast<int>(std::floor(left * ratio)); x < static_cast<int>(std::ceil(right * ratio)); ++x) {
          most = std::max<qreal>(most, frame.pixelColor(x, row).alphaF());
        }

        return most;
      };
      const auto verify = [&](qreal left, qreal right, std::string_view where) {
        const auto actual = opacity(left, right, bounds.center().y());

        QVERIFY2(std::abs(actual - pane_opacity) <= 1.0 / 255, qPrintable(QStringLiteral("%1: alpha %2, expected %3").arg(QString::fromUtf8(where.data(), static_cast<qsizetype>(where.size()))).arg(actual).arg(pane_opacity)));
      };

      QVERIFY(!frame.isNull());
      verify(bounds.right() - 8, bounds.right() - 4, "the window");
      verify(cell.left(), cell.right(), "the separator the closed split left");
    }

    [[qt::slot]] void editorTabStripListsBuffers() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const QTemporaryDir files;
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // The strip, and the entries it lists.
      const auto strip = [&]() -> QQuickItem* {
        const auto strips = test::visualItems(*window_->contentItem(), QStringLiteral("editorTabs"));

        return strips.empty() ? nullptr : strips.front();
      };
      const auto entries = [&] {
        return strip() == nullptr ? QVariantList{} : strip()->property("tabs").toList();
      };
      const auto entry = [&](int index) {
        return entries().value(index).toMap();
      };
      const auto windowText = [&] {
        QString text;

        for (const auto& grid : editorView()->editorState()->grids) {
          if (grid->placement == application::nvim::NvimPlacement::window) {
            text += screenText(grid->screen);
          }
        }

        return text;
      };

      writeTestFile(files.filePath(QStringLiteral("one.txt")), "the first file\n");
      writeTestFile(files.filePath(QStringLiteral("two.txt")), "the second file\n");
      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>cd %1 | edit one.txt<CR>").arg(files.path()));
      QTRY_VERIFY_WITH_TIMEOUT(windowText().contains(QStringLiteral("the first file")), runtime_wait_ms);
      QVERIFY(strip() != nullptr);
      QVERIFY2(!strip()->property("shown").toBool() && strip()->height() == 0, "a single buffer needs no strip");

      editorView()->send(QStringLiteral("<Cmd>edit two.txt<CR>"));
      QTRY_COMPARE_WITH_TIMEOUT(entries().size(), 2, runtime_wait_ms);
      QVERIFY(strip()->property("shown").toBool() && !strip()->property("paged").toBool());
      QTRY_VERIFY_WITH_TIMEOUT(entry(0).value(QStringLiteral("name")).toString().endsWith(QStringLiteral("one.txt")) && entry(1).value(QStringLiteral("name")).toString().endsWith(QStringLiteral("two.txt")), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(strip()->property("currentHandle").toULongLong(), entry(1).value(QStringLiteral("handle")).toULongLong(), runtime_wait_ms);

      // Changes not written are marked on the buffer that has them, until they are undone.
      editorView()->send(QStringLiteral("<Cmd>normal! ix<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(entry(1).value(QStringLiteral("modified")).toBool() && !entry(0).value(QStringLiteral("modified")).toBool(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>undo<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(!entry(1).value(QStringLiteral("modified")).toBool(), runtime_wait_ms);

      // A click on an entry is the strip's `chosen`: the window shows that buffer.
      QVERIFY(QMetaObject::invokeMethod(strip(), "chosen", Q_ARG(int, 1), Q_ARG(QVariant, entry(0).value(QStringLiteral("handle")))));
      QTRY_VERIFY_WITH_TIMEOUT(windowText().contains(QStringLiteral("the first file")), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(strip()->property("currentHandle").toULongLong(), entry(0).value(QStringLiteral("handle")).toULongLong(), runtime_wait_ms);

      // A second tab page: the strip is the tab pages'.
      editorView()->send(QStringLiteral("<Cmd>tabnew<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(strip()->property("paged").toBool() && entries().size() == 2, runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>tabclose<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(!strip()->property("paged").toBool(), runtime_wait_ms);
    }

    // The cursor takes another row at once, as the row Neovim highlights under it does: it never
    // slides after that row, however far the jump.
    [[qt::slot]] void editorCursorTakesAnotherRowAtOnce() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      auto* view = editorView();

      view->send(QStringLiteral("<Cmd>call setline(1, ['a first line', 'b', 'c', 'd', 'the last line'])<CR>"));
      const auto carets = test::visualItems(*window_->contentItem(), QStringLiteral("editorCaret"));

      QVERIFY(!carets.empty());
      auto* caret = carets.front();
      const auto on = [&] {
        const auto cell = view->cursorRect();

        return qFuzzyCompare(caret->x() + 1, cell.x() + 1) && qFuzzyCompare(caret->y() + 1, cell.y() + 1);
      };

      QTRY_VERIFY_WITH_TIMEOUT(view->cursorRect().width() > 0 && on(), runtime_wait_ms);
      // Whether the cursor was ever away from Neovim's cell as that cell changed.
      bool behind = false;
      const QMetaObject::Connection watch = connect(view, &NvimItem::cursorChanged, this, [&] {
        behind = behind || !on();
      });

      // To the next row, and in one move to the middle of the last one: another row and
      // another column.
      for (const auto* keys : {"j", "<Cmd>call cursor(5, 9)<CR>"}) {
        const auto from = view->cursorRect();

        view->send(QString::fromUtf8(keys));
        QTRY_VERIFY_WITH_TIMEOUT(view->cursorRect().y() != from.y(), runtime_wait_ms);
        QVERIFY2(!behind && on(), "the cursor slid after its row");
      }

      QObject::disconnect(watch);
      view->send(QStringLiteral("<Cmd>enew!<CR>"));
    }

    // A scroll slides the rows to their places, and the cursor with them: it is drawn on the row
    // Neovim highlights all the way, rather than waiting where that row ends for it to arrive.
    [[qt::slot]] void editorCursorSlidesWithItsRows() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      auto* view = editorView();
      const auto sliding = [&] {
        QList<QQuickItem*> pending{view};

        while (!pending.isEmpty()) {
          auto* item = pending.takeLast();
          if (QByteArrayView{item->metaObject()->className()}.endsWith("NvimGridItem") && item->clip()) {
            return true;
          }

          pending.append(item->childItems());
        }

        return false;
      };

      // The window shows the buffer from its first line, the cursor on it.
      const auto atTop = [&] {
        const auto* editor = view->editorState();
        const auto* grid = editor == nullptr ? nullptr : editor->grid(editor->cursor.grid);

        return grid != nullptr && grid->top_line == 0 && editor->cursor.row == 0;
      };

      view->send(QStringLiteral("<Cmd>call setline(1, map(range(1, 300), 'printf(\"row %d\", v:val)'))<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(view->cursorRect().width() > 0, runtime_wait_ms);
      const auto carets = test::visualItems(*window_->contentItem(), QStringLiteral("editorCaret"));

      QVERIFY(!carets.empty());
      auto* caret = carets.front();
      QList<qreal> tops;
      bool apart = false;
      const QMetaObject::Connection watch = connect(view, &NvimItem::cursorChanged, this, [&] {
        apart = apart || !qFuzzyCompare(caret->y() + 1, view->cursorRect().y() + 1);
        if (sliding() && view->cursorRect().width() > 0) {
          tops.append(view->cursorRect().y());
        }
      });

      // From the first line, half a view down: the cursor keeps its row of the window, and its
      // line comes up to it from below. A scroll that reaches the window whole does not slide.
      constexpr int slide_wait_ms = 1500;
      constexpr int attempts = 8;
      bool slid = false;

      for (int attempt = 0; attempt < attempts && !slid; ++attempt) {
        view->send(QStringLiteral("gg"));
        QTRY_VERIFY_WITH_TIMEOUT(atTop() && !sliding(), runtime_wait_ms);
        tops.clear();
        view->send(QStringLiteral("<C-d>"));
        slid = QTest::qWaitFor(sliding, slide_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!sliding(), runtime_wait_ms);
        // Below its place while its line is, and up to it as the line comes.
        const auto rest = view->cursorRect().y();

        for (qsizetype index = 0; index < tops.size(); ++index) {
          QVERIFY2(tops[index] >= rest && (index == 0 || tops[index] <= tops[index - 1]), "the cursor left its line while the rows slid");
        }
      }

      QObject::disconnect(watch);
      QVERIFY2(slid, "no scroll slid");
      QVERIFY2(!tops.isEmpty() && tops.front() > view->cursorRect().y(), "the cursor waited where its line ends");
      QVERIFY2(!apart, "the caret was not drawn where the cursor is");
      view->send(QStringLiteral("<Cmd>enew!<CR>"));
    }

    // What Neovim says of its mode has no row of its own under the windows: it is written on the
    // status line of the whole editor, apart from both of its sides, and without that line at
    // the end of the last row.
    [[qt::slot]] void editorSaysItsModeApartFromTheStatusLine() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // Where an item of the editor is in the window; nowhere while it does not show.
      const auto place = [&](const QString& name, bool parent = false) {
        const auto items = test::visualItems(*window_->contentItem(), name);
        const auto* item = items.empty() ? nullptr : parent ? items.front()->parentItem()
                                                            : items.front();

        return item == nullptr ? QRectF{} : item->mapRectToScene(item->boundingRect());
      };
      const auto lineShown = [&] {
        return editorView()->statusLine().value(QStringLiteral("visible")).toBool();
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>lua vim.o.laststatus = 3; vim.o.statusline = ' left %= right '<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(lineShown() && place(QStringLiteral("editorStatusRight")).width() > 0, runtime_wait_ms);

      // Recording a macro is said whatever 'showmode' is.
      editorView()->send(QStringLiteral("qq"));
      QTRY_COMPARE_WITH_TIMEOUT(editorView()->messages().value(QStringLiteral("mode")).toString(), QStringLiteral("recording @q"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(place(QStringLiteral("editorSaid")).width() > 0, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));

      const auto said = place(QStringLiteral("editorSaid"));
      const auto line = place(QStringLiteral("editorStatusLine"));

      QVERIFY2(line.contains(said), "what Neovim says is not on the status line");
      QVERIFY2(!said.intersects(place(QStringLiteral("editorStatusRight"))), "what Neovim says is over the line's last side");
      QVERIFY2(!said.intersects(place(QStringLiteral("editorStatusLeft"), true)), "what Neovim says is over the line's first side");

      // Without the line it is at the end of the editor's last row.
      editorView()->send(QStringLiteral("<Cmd>set laststatus=0<CR>"));
      QTRY_VERIFY_WITH_TIMEOUT(!lineShown(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));

      const auto view = editorView()->mapRectToScene(editorView()->boundingRect());
      const auto alone = place(QStringLiteral("editorSaid"));

      QVERIFY(alone.width() > 0 && view.contains(alone));
      QCOMPARE(alone.bottom(), view.bottom());
      QVERIFY(alone.left() > view.center().x());
      editorView()->send(QStringLiteral("q<Cmd>enew!<CR>"));
    }

    // The status line telar's configuration gives the editor opens with the mode, which the
    // window writes in the theme's color for it, and follows the mode as it changes.
    [[qt::slot]] void editorStatusLineOpensWithTheMode() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty()) {
        QSKIP("Neovim is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // The line's first word, while the window takes it for the mode's name.
      const auto mode = [&] {
        const auto lines = test::visualItems(*window_->contentItem(), QStringLiteral("editorStatusLine"));
        const auto status = editorView()->statusLine();

        if (lines.empty() || !status.value(QStringLiteral("visible")).toBool() || lines.front()->property("modeToken").toInt() != 0) {
          return QString{};
        }

        return status.value(QStringLiteral("tokens")).toList().value(0).toMap().value(QStringLiteral("text")).toString();
      };

      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("NORMAL"), runtime_wait_ms);
      editorView()->send(QStringLiteral("i"));
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("INSERT"), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Esc>v"));
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("VISUAL"), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Esc>d"));
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("O-PENDING"), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Esc>"));
      QTRY_COMPARE_WITH_TIMEOUT(mode(), QStringLiteral("NORMAL"), runtime_wait_ms);

      // The word that names the file being edited is marked with its type's icon.
      const QTemporaryDir directory;
      const auto marked = [&] {
        const auto status = editorView()->statusLine();
        const auto file = status.value(QStringLiteral("file")).toMap();
        const auto word = status.value(QStringLiteral("tokens")).toList().value(file.value(QStringLiteral("token"), -1).toInt()).toMap();

        return file.value(QStringLiteral("icon")).toString().isEmpty() ? QString{} : word.value(QStringLiteral("text")).toString();
      };

      QVERIFY(directory.isValid());
      editorView()->send(QStringLiteral("<Cmd>silent cd %1 | edit main.cpp<CR>").arg(directory.path()));
      QTRY_COMPARE_WITH_TIMEOUT(marked(), QStringLiteral("main.cpp"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(test::visualItems(*window_->contentItem(), QStringLiteral("editorStatusFileIcon")), &QQuickItem::isVisible), runtime_wait_ms);
    }

    // The status line telar's configuration gives the editor says the agent working in the
    // worktree of its file, as the agent's state changes: working, needing input, then done with
    // its turn; and less of everything when the window is narrow. With TELAR_EDITOR_SHOTS set,
    // the window is saved at each, in the theme TELAR_EDITOR_PRESET names.
    [[qt::slot]] void editorStatusLineSaysTheWorktreesAgent() {
      if (QStandardPaths::findExecutable(QStringLiteral("nvim")).isEmpty() || QStandardPaths::findExecutable(QStringLiteral("git")).isEmpty()) {
        QSKIP("Neovim or git is not installed on this host");
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const QTemporaryDir root;
      const QTemporaryDir preset_directory;
      const auto repo = QDir{root.path()}.filePath(QStringLiteral("telar-nvim-editor"));
      const auto shots = qEnvironmentVariable("TELAR_EDITOR_SHOTS");
      const auto source = qEnvironmentVariable("TELAR_EDITOR_SHOT_FILE");
      const auto git = [&](const QStringList& arguments) {
        QProcess process;
        auto environment = QProcessEnvironment::systemEnvironment();

        environment.insert(QStringLiteral("GIT_CONFIG_GLOBAL"), QStringLiteral("/dev/null"));
        environment.insert(QStringLiteral("GIT_CONFIG_NOSYSTEM"), QStringLiteral("1"));
        process.setProcessEnvironment(environment);
        process.setWorkingDirectory(repo);
        process.start(QStringLiteral("git"), QStringList{QStringLiteral("-c"), QStringLiteral("user.name=telar"), QStringLiteral("-c"), QStringLiteral("user.email=telar@example.invalid"), QStringLiteral("-c"), QStringLiteral("commit.gpgsign=false")} + arguments);
        return process.waitForFinished(runtime_wait_ms) && process.exitCode() == 0;
      };

      QVERIFY(root.isValid() && QDir{}.mkpath(repo + QStringLiteral("/src")));
      if (source.isEmpty()) {
        writeTestFile(repo + QStringLiteral("/src/frames.cpp"), "module telar.runtime.nvim.frames;\n\nimport std;\n");
      } else {
        QVERIFY(QFile::copy(source, repo + QStringLiteral("/src/frames.cpp")));
      }

      QVERIFY(git({QStringLiteral("init"), QStringLiteral("-q"), QStringLiteral("-b"), QStringLiteral("nvim-editor")}) && git({QStringLiteral("add"), QStringLiteral("-A")}) && git({QStringLiteral("commit"), QStringLiteral("-qm"), QStringLiteral("first")}));
      loadEditorPreset(preset_directory);
      const auto preset_restored = qScopeGuard([&] {
        if (qEnvironmentVariableIsSet("TELAR_EDITOR_PRESET")) {
          client_->loadConfiguration({}, {}, {});
        }
      });

      // A fake agent in a workspace on the repository. The runtime knows an agent's provider by
      // the program in the pane, so it runs as `claude`.
      const auto original_workspace = client_->workspaces()->context().value(QStringLiteral("name")).toString();
      const auto claude = QDir{root.path()}.filePath(QStringLiteral("claude"));
      ReviewAgent agent;
      const auto agent_ends = qScopeGuard([&] {
        endReviewAgent(repo, agent);
      });

      QVERIFY(QFile::link(QCoreApplication::applicationFilePath(), claude));
      startReviewAgent(repo, original_workspace, agent, claude);
      if (QTest::currentTestFailed()) {
        return;
      }

      const auto original_id = firstPane()->id;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      const auto size = window_->size();
      bool opened = false;
      const auto restore = qScopeGuard([&] {
        window_->resize(size);
        if (opened) {
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });
      const auto editorView = [&] {
        const auto views = test::visualItems(*window_->contentItem(), QStringLiteral("paneEditor"));

        return views.empty() ? nullptr : qobject_cast<NvimItem*>(views.front());
      };
      // The words of the status line, one space between each.
      const auto said = [&] {
        QStringList words;

        for (const auto& token : editorView()->statusLine().value(QStringLiteral("tokens")).toList()) {
          words.append(token.toMap().value(QStringLiteral("text")).toString());
        }

        return words.join(QLatin1Char(' '));
      };
      const auto report = [&](const QStringList& state) {
        QByteArray reported;

        runTelar(repo, QStringList{QStringLiteral("agent"), QStringLiteral("report-state"), QString::number(agent.pane_id)} + state, reported);
      };
      const auto shoot = [&](const QString& name) {
        if (shots.isEmpty()) {
          return;
        }

        QTest::qWait(320);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(QDir{shots}.filePath(name + QStringLiteral(".png"))));
      };

      // Wide enough for all of it: a review says the most.
      constexpr int wide = 1600;

      window_->resize(wide, size.height());
      client_->commands()->execute(window_actions::Action::new_editor_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == tab_count + 1, runtime_wait_ms);
      opened = true;
      QTRY_VERIFY_WITH_TIMEOUT(editorView() != nullptr && editorView()->ready(), runtime_wait_ms);
      editorView()->send(QStringLiteral("<Cmd>silent cd %1 | edit src/frames.cpp<CR>").arg(repo));
      QTRY_VERIFY2_WITH_TIMEOUT(said().contains(QStringLiteral("telar-nvim-editor")) && said().contains(QStringLiteral("nvim-editor frames.cpp")), qPrintable(said()), runtime_wait_ms);

      // Working, with a file changed and its diagnostics.
      report({QStringLiteral("working"), QStringLiteral("--event"), QStringLiteral("» Edit src/frames.cpp")});
      editorView()->send(QStringLiteral("<Cmd>setlocal modified | lua vim.diagnostic.set(vim.api.nvim_create_namespace('status'), 0, {{lnum = 0, col = 0, message = 'e', severity = 1}, {lnum = 0, col = 1, message = 'w', severity = 2}, {lnum = 0, col = 2, message = 'w', severity = 2}}, {virtual_text = false, signs = false, underline = false})<CR>"));
      QTRY_VERIFY2_WITH_TIMEOUT(said().contains(QStringLiteral("claude working")), qPrintable(said()), runtime_wait_ms);
      shoot(QStringLiteral("status-normal-working"));

      // Needing input, while the person types.
      report({QStringLiteral("blocked"), QStringLiteral("--blocked-reason"), QStringLiteral("question")});
      editorView()->send(QStringLiteral("i"));
      QTRY_VERIFY2_WITH_TIMEOUT(said().contains(QStringLiteral("INSERT")) && said().contains(QStringLiteral("claude needs input")), qPrintable(said()), runtime_wait_ms);
      shoot(QStringLiteral("status-insert-blocked"));

      // Done with its turn, while the person reads a review of the change in visual mode.
      report({QStringLiteral("working")});
      report({QStringLiteral("ready")});
      editorView()->send(QStringLiteral("<Esc><Cmd>lua vim.b.telar_review = {hunk = 3, hunks = 12, viewed = 5, pending = 2, folds = 0, folds_closed = 0, partial = false, evidence = {command = 'ctest -L review', exit_code = 0, finished = 1, changed = 0}}<CR>V"));
      QTRY_VERIFY2_WITH_TIMEOUT(said().contains(QStringLiteral("V-LINE")) && said().contains(QStringLiteral("hunk 3 of 12")) && said().contains(QStringLiteral("claude done")), qPrintable(said()), runtime_wait_ms);
      shoot(QStringLiteral("status-visual-review"));

      // Narrow: the branch goes, the worktree and the agent keep their icons.
      editorView()->send(QStringLiteral("<Esc><Cmd>unlet b:telar_review<CR>"));
      window_->resize(760, size.height());
      QTRY_VERIFY2_WITH_TIMEOUT(!said().contains(QStringLiteral("nvim-editor")) && !said().contains(QStringLiteral("claude")) && said().contains(QStringLiteral("frames.cpp")), qPrintable(said()), runtime_wait_ms);
      shoot(QStringLiteral("status-narrow"));
    }

    [[qt::slot]] void tabSwitchKeepsTerminalViewport() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto original_id = firstPane()->id;
      const auto original_tab = QString::number(firstPane()->location.tab_id);
      const auto original_size = firstPane()->size;
      const auto tab_count = client_->tabs()->rows()->rowCount();
      QString temporary_tab;
      const auto restore = qScopeGuard([&] {
        if (!temporary_tab.isEmpty()) {
          client_->commands()->execute(window_actions::Action::select_tab, temporary_tab);
          closeTemporaryTab({.count = tab_count, .pane_id = original_id});
        }
      });

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_id, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      temporary_tab = QString::number(firstPane()->location.tab_id);
      const auto viewport = client_->terminals()->viewVersion().viewport;

      constexpr int repetitions = 7;

      for (int index = 0; index < repetitions; ++index) {
        client_->commands()->execute(window_actions::Action::select_tab, original_tab);
        QCOMPARE(client_->terminals()->viewVersion().viewport, viewport);
        const auto* pane = client_->pane(original_id);

        QVERIFY(pane != nullptr);
        QCOMPARE(pane->size.cols, original_size.cols);
        QCOMPARE(pane->size.rows, original_size.rows);
        QCOMPARE(pane->size.cell_width_px, original_size.cell_width_px);
        QCOMPARE(pane->size.cell_height_px, original_size.cell_height_px);
        QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == original_id, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QCOMPARE(client_->terminals()->viewVersion().viewport, viewport);

        client_->commands()->execute(window_actions::Action::select_tab, temporary_tab);
        QCOMPARE(client_->terminals()->viewVersion().viewport, viewport);
        QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_id, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QCOMPARE(client_->terminals()->viewVersion().viewport, viewport);
      }
    }

    [[qt::slot]] void componentOwnership() {
      TerminalItem terminal;

      {
        ApplicationController isolated{memory_};

        terminal.setController(isolated.terminals());
        QCOMPARE(terminal.controller(), isolated.terminals());
      }

      QCOMPARE(terminal.controller(), nullptr);
    }

    [[qt::slot]] void promptDialogRenamesTab() {
      const auto tab_label = [&] {
        return client_->tabs()->rows()->data(client_->tabs()->rows()->index(0, 0), ListModel::record_role).toMap().value(QStringLiteral("label")).toString();
      };

      const auto original_label = tab_label();
      const auto cleanup = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      auto* motion = window_->findChild<ModalRevealLayout*>(QStringLiteral("promptModalMotion"));

      QVERIFY(motion != nullptr);
      qreal lowest_reveal = 1;
      const auto connection = QObject::connect(motion, &ModalRevealLayout::frameChanged, window_, [&] {
        lowest_reveal = std::min(lowest_reveal, motion->reveal());
      });

      const auto disconnect = qScopeGuard([connection] {
        QObject::disconnect(connection);
      });

      client_->commands()->execute(window_actions::Action::rename_tab);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::rename_tab);
      const auto* field = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));
      const auto* submit = window_->findChild<QQuickItem*>(QStringLiteral("promptSubmit"));

      QVERIFY(field != nullptr && submit != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(field->hasActiveFocus(), runtime_wait_ms);
      // The prompt enters from transparent on the first frame after it opens.
      QTRY_VERIFY_WITH_TIMEOUT(lowest_reveal < 1, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(motion->reveal(), qreal{1}, runtime_wait_ms);
      QVERIFY(!submit->property("interactive").toBool());

      const auto renamed = QStringLiteral("Renamed by keys");

      typeText(renamed);
      QTRY_COMPARE_WITH_TIMEOUT(field->text(), renamed, runtime_wait_ms);
      QVERIFY(submit->property("interactive").toBool());
      captureArtifact(QStringLiteral("prompt-rename-tab"));

      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_COMPARE_WITH_TIMEOUT(tab_label(), renamed, runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);

      client_->commands()->execute(window_actions::Action::rename_tab);
      QTRY_VERIFY_WITH_TIMEOUT(field->hasActiveFocus(), runtime_wait_ms);
      typeText(QStringLiteral("discarded"));
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      QCOMPARE(tab_label(), renamed);

      client_->commands()->execute(window_actions::Action::rename_tab);
      client_->commands()->submitDialog({{QStringLiteral("text"), original_label}, {QStringLiteral("path"), QString{}}});
      QTRY_COMPARE_WITH_TIMEOUT(tab_label(), original_label, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void workspaceFormCompletesFoldersAndCreatesMissingOnes() {
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const QDir root{QFileInfo{directory.path()}.canonicalFilePath()};

      for (const auto* name : {"alpha", "beta", ".hidden"}) {
        QVERIFY(root.mkdir(QString::fromLatin1(name)));
      }

      writeTestFile(root.filePath(QStringLiteral("notes.txt")), "file");
      const auto workspaces = client_->workspaces()->rows()->rowCount();
      const auto original_workspace = client_->workspaces()->context().value(QStringLiteral("key")).toString();
      const auto original_workspace_id = firstPane()->location.workspace.id;
      const auto cleanup = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      const auto entries = [this] {
        return client_->workspaceForm()->state().value(QStringLiteral("entries")).toStringList();
      };

      const auto focused = [this] {
        return window_->activeFocusItem() == nullptr ? QString{} : window_->activeFocusItem()->objectName();
      };

      client_->commands()->execute(window_actions::Action::new_workspace);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::new_workspace);
      QTRY_COMPARE_WITH_TIMEOUT(focused(), QStringLiteral("commandSearch"), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_COMPARE_WITH_TIMEOUT(focused(), QStringLiteral("workspaceDirectory"), runtime_wait_ms);
      const auto* field = window_->findChild<NativeFormField*>(QStringLiteral("workspaceDirectory"));

      QVERIFY(field != nullptr);
      QCOMPARE(field->text(), QString{});

      typeText(root.path() + QLatin1Char('/'));
      QTRY_COMPARE_WITH_TIMEOUT(entries(), (QStringList{QStringLiteral("alpha"), QStringLiteral("beta")}), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Down);
      QTRY_COMPARE_WITH_TIMEOUT(client_->workspaceForm()->state().value(QStringLiteral("selection")).toInt(), 1, runtime_wait_ms);
      captureArtifact(QStringLiteral("workspace-folders"));
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_COMPARE_WITH_TIMEOUT(field->text(), root.filePath(QStringLiteral("beta")) + QLatin1Char('/'), runtime_wait_ms);
      QCOMPARE(focused(), QStringLiteral("workspaceDirectory"));
      telar::qt::test::keyClick(window_, Qt::Key_Backtab);
      QTRY_COMPARE_WITH_TIMEOUT(focused(), QStringLiteral("commandSearch"), runtime_wait_ms);

      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_COMPARE_WITH_TIMEOUT(focused(), QStringLiteral("workspaceDirectory"), runtime_wait_ms);
      typeText(QStringLiteral("gamma"));
      const auto missing = root.filePath(QStringLiteral("beta/gamma"));

      QTRY_COMPARE_WITH_TIMEOUT(field->text(), missing, runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(client_->workspaceForm()->state().value(QStringLiteral("confirmCreate")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::new_workspace);
      QVERIFY(!QFileInfo::exists(missing));
      captureArtifact(QStringLiteral("workspace-confirm"));

      const auto workspace_names = [this] {
        QStringList names;

        for (int row = 0; row < client_->workspaces()->rows()->rowCount(); ++row) {
          names.append(client_->workspaces()->rows()->data(client_->workspaces()->rows()->index(row, 0), ListModel::record_role).toMap().value(QStringLiteral("name")).toString());
        }

        return names;
      };

      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->rows()->rowCount(), workspaces + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(QFileInfo{missing}.isDir(), runtime_wait_ms);
      QVERIFY2(workspace_names().contains(QStringLiteral("gamma")), qPrintable(workspace_names().join(QLatin1Char(','))));
      // Wait for the workspace snapshot before closing its last tab.
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->location.workspace.id != original_workspace_id && terminalReady(), runtime_wait_ms);
      const auto created_workspace = client_->workspaces()->context().value(QStringLiteral("key")).toString();

      for (const auto& key : {original_workspace, created_workspace}) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        const QQuickItem* target = nullptr;

        for (const auto* segment : test::visualItems(*window_->contentItem(), QStringLiteral("workspaceSegment"))) {
          if (segment->property("record").toMap().value(QStringLiteral("key")).toString() == key) {
            target = segment;
            break;
          }
        }

        QVERIFY(target != nullptr);
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, target->mapRectToScene(target->boundingRect()).center().toPoint());
        QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->context().value(QStringLiteral("key")).toString(), key, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      }

      captureArtifact(QStringLiteral("project-switcher"));
      client_->commands()->execute(window_actions::Action::close_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->rows()->rowCount(), workspaces, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void qmlActionBindings() {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto cleanup = qScopeGuard([this, original_tabs] {
        closeExtraTabs(original_tabs);
      });

      auto* context = qmlContext(window_);
      if (context == nullptr) {
        QFAIL("The GUI window must have its QML context");
      }

      QQmlExpression open{context, window_, QStringLiteral("telar.commands.execute(WindowActions.Action.palette)")};

      static_cast<void>(open.evaluate());
      QVERIFY2(!open.hasError(), qPrintable(open.error().toString()));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);

      QQmlExpression cancel{context, window_, QStringLiteral("telar.commands.execute(WindowActions.Action.cancel)")};

      static_cast<void>(cancel.evaluate());
      QVERIFY2(!cancel.hasError(), qPrintable(cancel.error().toString()));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);

      const auto tab_label = [&] {
        return client_->tabs()->rows()->data(client_->tabs()->rows()->index(0, 0), ListModel::record_role).toMap().value(QStringLiteral("label")).toString();
      };

      const auto original_label = tab_label();

      client_->commands()->execute(window_actions::Action::rename_tab);
      QQmlExpression rename{context, window_, QStringLiteral("telar.commands.submitDialog({text: 'QML renamed tab', path: ''})")};

      static_cast<void>(rename.evaluate());
      QVERIFY2(!rename.hasError(), qPrintable(rename.error().toString()));
      QTRY_COMPARE_WITH_TIMEOUT(tab_label(), QStringLiteral("QML renamed tab"), runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      client_->commands()->execute(window_actions::Action::rename_tab);
      client_->commands()->submitDialog({{QStringLiteral("text"), original_label}, {QStringLiteral("path"), QString{}}});
      QTRY_COMPARE_WITH_TIMEOUT(tab_label(), original_label, runtime_wait_ms);

      client_->commands()->execute(window_actions::Action::palette);
      client_->palette()->search(QStringLiteral(">New tab"));
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required command search fixture is missing");
      }

      search->forceActiveFocus();
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), QStringLiteral(">New tab"), runtime_wait_ms);
      QKeyEvent activate{QEvent::KeyPress, Qt::Key_Return, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &activate);
      QTRY_COMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::close_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->screen.frameId() > 0, runtime_wait_ms);
    }

    [[qt::slot]] void workspaceListVisibility() {
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QTRY_VERIFY(!client_->display()->geometry().value(QStringLiteral("rail")).toBool());
      QVERIFY(window_->findChild<QQuickItem*>(QStringLiteral("workspaceList")) == nullptr);
      const auto* projects = window_->findChild<QQuickItem*>(QStringLiteral("workspaceTrack"));
      auto* terminal = terminalIn(window_->contentItem());
      if (projects == nullptr || terminal == nullptr) {
        QFAIL("Required workspace track and terminal fixtures are missing");
      }

      QTRY_VERIFY(projects->isVisible());
      const auto focused_pane = firstPane()->id;
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;
      QKeyEvent prefix{QEvent::KeyPress, Qt::Key_B, control};
      QKeyEvent collapse{QEvent::KeyPress, Qt::Key_W, Qt::NoModifier, QStringLiteral("w")};

      QCoreApplication::sendEvent(terminal, &prefix);
      QCoreApplication::sendEvent(terminal, &collapse);
      QVERIFY(client_->display()->workspaceListCollapsed());
      QTRY_VERIFY(projects->isVisible());
      QCOMPARE(firstPane()->id, focused_pane);

      client_->commands()->execute(window_actions::Action::toggle_workspace_list);
      QVERIFY(!client_->display()->workspaceListCollapsed());
      QTRY_VERIFY(projects->isVisible());
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QTRY_COMPARE(client_->display()->geometry().value(QStringLiteral("sidebar")).toRectF().width(), qreal{0});
      QTRY_VERIFY(projects->isVisible());
      QCOMPARE(firstPane()->id, focused_pane);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
    }

    // A selection the pointer made reaches the clipboard by the platform's copy key, which
    // copies it whether or not letting go did (gui.copy_on_select).
    [[qt::slot]] void pointerSelection() {
      auto* clipboard = QGuiApplication::clipboard();
      auto saved_clipboard = test::copyClipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved_clipboard)] mutable {
        clipboard->setMimeData(saved.release());
      });
      const auto copy = [this] {
        const auto modifiers = platform::usesCommandKey() ? Qt::KeyboardModifiers{Qt::ControlModifier} : Qt::KeyboardModifiers{Qt::ControlModifier | Qt::ShiftModifier};

        telar::qt::test::keyClick(window_, Qt::Key_C, modifiers);
      };

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      constexpr auto path = QLatin1StringView("/tmp/telar/file.cpp");

      client_->terminals()->input(pane->id, "printf '\\033[2J\\033[H/tmp/telar/file.cpp\\n'\r");
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).startsWith(path), runtime_wait_ms);
      terminal->forceActiveFocus();
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto cell = terminal->cellSize();
      const auto clicked = terminal->mapToScene({cell.width() * 2, cell.height() / 2}).toPoint();

      clipboard->setText(QStringLiteral("unchanged clipboard"));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, clicked);
      QCOMPARE(clipboard->text(), QStringLiteral("unchanged clipboard"));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, clicked);
      copy();
      QTRY_COMPARE_WITH_TIMEOUT(clipboard->text(), path, runtime_wait_ms);
      QVERIFY(!client_->copy()->active());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, clicked);
      QVERIFY(client_->copy()->state() && client_->copy()->state()->linewise);
      telar::qt::test::keyClick(window_, Qt::Key_X);
      QVERIFY(!client_->copy()->state());
      client_->terminals()->input(pane->id, "\x15");
      const auto click_wait_ms = static_cast<int>(application::terminal::copy_mode::ClickTracker::interval.count()) + 1;

      QTest::qWait(click_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto beginning = terminal->mapToScene({cell.width() / 2, cell.height() / 2}).toPoint();
      const auto end = terminal->mapToScene({(cell.width() * 3) + (cell.width() / 2), cell.height() / 2}).toPoint();

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, beginning);
      telar::qt::test::mouseMove(window_, end);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, end);
      copy();
      QTRY_COMPARE_WITH_TIMEOUT(clipboard->text(), QStringLiteral("/tmp"), runtime_wait_ms);
      QTest::qWait(click_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      clipboard->setText(QStringLiteral("pending recovery"));
      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, beginning);
      telar::qt::test::mouseMove(window_, end);
      terminal->ungrabMouse();
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, end);
      copy();
      QTRY_COMPARE_WITH_TIMEOUT(clipboard->text(), QStringLiteral("/tmp"), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_X);
      client_->terminals()->input(pane->id, "\x15");
      client_->commands()->execute(window_actions::Action::copy_mode);
      QInputMethodEvent committed;

      committed.setCommitString(QStringLiteral("q"));
      QCoreApplication::sendEvent(terminal, &committed);
      QVERIFY(!client_->copy()->active());
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void detectedLinkHoverAndCopy() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(window_->isExposed(), runtime_wait_ms);
      if (!window_->isActive()) {
        test::activateWindow(*window_);
      }

      QTRY_VERIFY_WITH_TIMEOUT(window_->isActive(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      auto* clipboard = QGuiApplication::clipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = test::copyClipboard()] mutable {
        clipboard->setMimeData(saved.release());
      });

      client_->terminals()->input(pane->id, "printf '\\033[2J\\033[H[docs](https://plain.test/x)\\n/tmp/telar/source.cpp:12:3\\n\\033]8;;https://destination.test\\033\\\\https://label.test\\033]8;;\\033\\\\\\nLINK_HOVER_READY\\n'\r");
      QTRY_VERIFY2_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).startsWith(QLatin1StringView("[docs](https://plain.test/x)")) && screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("LINK_HOVER_READY")), qPrintable(QStringLiteral("columns=%1 contents=%2").arg(pane->screen.columns()).arg(screenText(pane->screen))), runtime_wait_ms);
      const auto path_row = logicalRowStart(pane->screen, 1);
      const auto osc_row = logicalRowStart(pane->screen, 2);
      const auto blank_row = logicalRowStart(pane->screen, 4);

      QVERIFY(path_row.hasValue() && osc_row.hasValue() && blank_row.hasValue());
      terminal->forceActiveFocus();
      telar::qt::test::mouseMove(window_, cellCenter(*terminal, {.x = 2}));
      QTRY_VERIFY2(terminal->hoveredLink() == QStringLiteral("https://plain.test/x"), qPrintable(QStringLiteral("hover=%1 active=%2 itemFocus=%3 copy=%4 modifiers=%5 frame=%6/%7 cursor=%8,%9").arg(terminal->hoveredLink()).arg(window_->isActive()).arg(terminal->hasActiveFocus()).arg(client_->copy()->active()).arg(client_->terminals()->pointerModifiers().toInt()).arg(pane->acknowledged_frame).arg(pane->screen.frameId()).arg(QCursor::pos().x()).arg(QCursor::pos().y())));
      QCOMPARE(terminal->cursor().shape(), Qt::PointingHandCursor);
      QTRY_VERIFY(terminal->linkPreview().value(QStringLiteral("visible")).toBool());
      QVERIFY(test::waitForGuiCondition([&] {
        return pane->acknowledged_frame == pane->screen.frameId() && !terminal->prepareLinkPresentation();
      },
          runtime_wait_ms));
      telar::qt::test::mouseClick(window_, Qt::RightButton, Qt::NoModifier, cellCenter(*terminal, {.x = 2}));
      QTRY_COMPARE(clipboard->text(), QStringLiteral("https://plain.test/x"));

      telar::qt::test::mouseMove(window_, cellCenter(*terminal, {.x = 0, .y = *blank_row}));
      QTest::qWait(frame_settle_ms);
      const auto path_position = cellCenter(*terminal, {.x = 2, .y = *path_row});

      telar::qt::test::mouseMove(window_, path_position);
      QTRY_COMPARE(terminal->hoveredLink(), QString{});
      QCOMPARE(terminal->cursor().shape(), Qt::IBeamCursor);
      QTest::qWait(frame_settle_ms);
      telar::qt::test::keyPress(window_, Qt::Key_Control, Qt::ControlModifier);
      QCOMPARE(client_->terminals()->pointerModifiers(), Qt::KeyboardModifiers{Qt::ControlModifier});
      QVERIFY(terminal->hasActiveFocus());
      QVERIFY(window_->isActive());
      QTRY_VERIFY2(terminal->hoveredLink() == QStringLiteral("/tmp/telar/source.cpp:12:3"), qPrintable(QStringLiteral("Modifiers: %1; cursor: %2; preview: %3; copy: %4; contents: %5").arg(client_->terminals()->pointerModifiers().toInt()).arg(terminal->cursor().shape()).arg(terminal->linkPreview().value(QStringLiteral("visible")).toBool()).arg(client_->copy()->active()).arg(screenText(pane->screen))));
      telar::qt::test::keyRelease(window_, Qt::Key_Control);
      QTRY_COMPARE(terminal->hoveredLink(), QString{});
      QTest::qWait(frame_settle_ms);
      telar::qt::test::mouseClick(window_, Qt::RightButton, Qt::NoModifier, path_position);
      QTRY_COMPARE(clipboard->text(), QStringLiteral("/tmp/telar/source.cpp:12:3"));

      telar::qt::test::mouseMove(window_, cellCenter(*terminal, {.x = 2, .y = *osc_row}));
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://destination.test"));
      QTest::qWait(frame_settle_ms);
      telar::qt::test::keyPress(window_, Qt::Key_Alt, Qt::AltModifier);
      QTRY_COMPARE(terminal->hoveredLink(), QString{});
      QCOMPARE(terminal->cursor().shape(), Qt::PointingHandCursor);
      telar::qt::test::keyRelease(window_, Qt::Key_Alt);
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://destination.test"));
      telar::qt::test::mouseMove(window_, cellCenter(*terminal, {.y = *blank_row}));
      QTRY_COMPARE(terminal->hoveredLink(), QString{});
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void wheelReportingAndCopyOwnership() {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto* original_pane = firstPane();

      QVERIFY(original_pane != nullptr);
      const auto original_identity = original_pane->id;

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      auto restore = qScopeGuard([this, original_tabs, original_identity] {
        closeTemporaryTab({.count = original_tabs, .pane_id = original_identity});
      });

      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->id != original_identity && firstPane()->screen.frameId() > 0, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      terminal->forceActiveFocus();
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<0;2;1m\x1b[<68;1;1M\x1b[<64;1;1M";
      const auto capture = QStringLiteral("stty raw -echo; printf '\\033[?1000h\\033[?1006h'; dd bs=1 count=%1 2>/dev/null | od -An -tx1 | tr -d ' \\n'; printf '\\033[?1000l\\033[?1006l'; stty sane\r").arg(expected.size());

      client_->terminals()->input(pane->id, capture.toUtf8());
      QTRY_VERIFY_WITH_TIMEOUT(pane->screen.mouse().sgr && pane->screen.mouse().tracking == telar::MouseTracking::normal, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::copy_mode);
      QVERIFY(client_->copy()->active());
      constexpr int wheel_notch = 120;
      const QPointF local{1, 1};
      QWheelEvent owned{local, terminal->mapToGlobal(local), {}, {0, wheel_notch}, Qt::NoButton, Qt::ShiftModifier, Qt::NoScrollPhase, false};

      QCoreApplication::sendEvent(terminal, &owned);
      QTest::qWait(frame_settle_ms);
      QVERIFY(pane->screen.mouse().sgr && client_->copy()->active());
      client_->commands()->execute(window_actions::Action::cancel);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::ShiftModifier, terminal->mapToScene(local).toPoint());
      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, terminal->mapToScene(local).toPoint());
      const auto moved = terminal->mapToScene({terminal->cellSize().width() + 1, 1}).toPoint();

      telar::qt::test::mouseMove(window_, moved);
      terminal->ungrabMouse();
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, moved);
      QWheelEvent report{local, terminal->mapToGlobal(local), {}, {0, wheel_notch}, Qt::NoButton, Qt::ShiftModifier, Qt::NoScrollPhase, false};

      QCoreApplication::sendEvent(terminal, &report);
      telar::qt::test::keyClick(window_, Qt::Key_B, NativeKeyAdapter::control_modifier);
      telar::qt::test::keyClick(window_, Qt::Key_Minus);
      const auto expected_hex = QString::fromLatin1(QByteArray{expected.data(), static_cast<qsizetype>(expected.size())}.toHex());

      QTRY_VERIFY2_WITH_TIMEOUT(screenText(pane->screen).remove(QLatin1Char('\n')).contains(expected_hex), qPrintable(QStringLiteral("Expected %1, columns %2, screen:\n%3").arg(expected_hex).arg(pane->screen.columns()).arg(screenText(pane->screen))), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!pane->screen.mouse().sgr, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
      closeTemporaryTab({.count = original_tabs, .pane_id = original_identity});
      restore.dismiss();
    }

    [[qt::slot]] void simultaneousChildMouseButtons() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<1;1;1M\x1b[<0;1;1m\x1b[<33;2;1M\x1b[<1;2;1m";

      verifyChildMouse(expected, [](QQuickWindow& window, TerminalItem& terminal) {
        const auto first = cellCenter(terminal, {});
        const auto second = cellCenter(terminal, {.x = 1});

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, first);
        sendMouse(window, QEvent::MouseButtonPress, Qt::MiddleButton, Qt::LeftButton | Qt::MiddleButton, first);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::MiddleButton, first);
        sendMouse(window, QEvent::MouseMove, Qt::NoButton, Qt::MiddleButton, second);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::MiddleButton, Qt::NoButton, second);
      });
    }

    [[qt::slot]] void cancelChildMouseButtons() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<1;1;1M\x1b[<32;2;2M\x1b[<33;2;2M\x1b[<0;2;2m\x1b[<1;2;2m";

      verifyChildMouse(expected, [](QQuickWindow& window, TerminalItem& terminal) {
        const auto first = cellCenter(terminal, {});
        const auto second = cellCenter(terminal, {.x = 1, .y = 1});
        const auto held = Qt::LeftButton | Qt::MiddleButton;

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, first);
        sendMouse(window, QEvent::MouseButtonPress, Qt::MiddleButton, held, first);
        sendMouse(window, QEvent::MouseMove, Qt::NoButton, held, second);
        terminal.ungrabMouse();
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::MiddleButton, second);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::MiddleButton, Qt::NoButton, second);
      });
    }

    [[qt::slot]] void legacyChildTrackingIsIgnored() {
      verifyChildMouse({}, [](QQuickWindow& window, TerminalItem& terminal) {
        const auto position = cellCenter(terminal, {});

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, position);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, position);
        constexpr int wheel_notch = 120;
        const QPointF local{terminal.cellSize().width() / 2, terminal.cellSize().height() / 2};
        QWheelEvent wheel{local, terminal.mapToGlobal(local), {}, {0, wheel_notch}, Qt::NoButton, Qt::NoModifier, Qt::NoScrollPhase, false};

        QCoreApplication::sendEvent(&terminal, &wheel);
      },
          ChildMouseEncoding::legacy);
    }

    [[qt::slot]] void childMouseSurvivesPaneFocusChange() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<1;1;1M\x1b[<32;2;2M\x1b[<33;2;2M\x1b[<0;2;2m\x1b[<1;2;2m";

      verifyChildMouse(expected, [this](QQuickWindow& window, TerminalItem& terminal) {
        const QPointer<TerminalItem> retained{&terminal};
        const auto first = cellCenter(terminal, {});
        const auto held = Qt::LeftButton | Qt::MiddleButton;

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, first);
        sendMouse(window, QEvent::MouseButtonPress, Qt::MiddleButton, held, first);
        client_->commands()->execute(window_actions::Action::split_horizontal);
        QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
        QVERIFY(retained != nullptr);
        QTRY_VERIFY_WITH_TIMEOUT(!retained->hasActiveFocus(), runtime_wait_ms);
        const auto second = cellCenter(terminal, {.x = 1, .y = 1});

        sendMouse(window, QEvent::MouseMove, Qt::NoButton, held, second);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::MiddleButton, second);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::MiddleButton, Qt::NoButton, second);
      });
    }

    [[qt::slot]] void childMouseAcrossPanes() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<32;2;2M\x1b[<0;2;2m";

      verifyChildMouse(expected, [this](QQuickWindow& window, TerminalItem& terminal) {
        client_->commands()->execute(window_actions::Action::split_horizontal);
        QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
        auto* other = focusedTerminalBeside(window, terminal);
        if (other == nullptr) {
          QFAIL("Required second terminal fixture is missing");
        }

        QVERIFY(other != &terminal);
        QVERIFY(other->mapToScene({}).x() > terminal.mapToScene({terminal.width(), 0}).x());
        constexpr std::string_view other_expected = "\x1b[<1;1;1M\x1b[<33;1;2M\x1b[<1;2;2m";

        beginChildMouseCapture(*other, other_expected.size());
        QTRY_COMPARE_WITH_TIMEOUT(client_->pane(terminal.paneIdentity())->acknowledged_frame, client_->pane(terminal.paneIdentity())->screen.frameId(), runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!terminal.prepareLinkPresentation(), runtime_wait_ms);
        const auto first = cellCenter(terminal, {});
        const auto second = cellCenter(*other, {});
        const auto moved = cellCenter(terminal, {.x = 1, .y = 1});
        const auto held = Qt::LeftButton | Qt::MiddleButton;

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, first);
        sendMouse(window, QEvent::MouseButtonPress, Qt::MiddleButton, held, second);
        sendMouse(window, QEvent::MouseMove, Qt::NoButton, held, moved);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::MiddleButton, moved);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::MiddleButton, Qt::NoButton, cellCenter(*other, {.x = 1, .y = 1}));
        finishChildMouseCapture(other->paneIdentity(), other_expected);
      });
    }

    [[qt::slot]] void cancelChildMouseAcrossPanes() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<0;1;1m";

      verifyChildMouse(expected, [this](QQuickWindow& window, TerminalItem& terminal) {
        client_->commands()->execute(window_actions::Action::split_horizontal);
        QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
        auto* other = focusedTerminalBeside(window, terminal);

        QVERIFY(other != nullptr && other != &terminal);
        constexpr std::string_view other_expected = "\x1b[<1;1;1M\x1b[<1;1;1m";

        beginChildMouseCapture(*other, other_expected.size());
        QTRY_COMPARE_WITH_TIMEOUT(client_->pane(terminal.paneIdentity())->acknowledged_frame, client_->pane(terminal.paneIdentity())->screen.frameId(), runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!terminal.prepareLinkPresentation(), runtime_wait_ms);
        const auto first = cellCenter(terminal, {});
        const auto second = cellCenter(*other, {});

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, first);
        sendMouse(window, QEvent::MouseButtonPress, Qt::MiddleButton, Qt::LeftButton | Qt::MiddleButton, second);
        other->ungrabMouse();
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::MiddleButton, second);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::MiddleButton, Qt::NoButton, first);
        finishChildMouseCapture(other->paneIdentity(), other_expected);
      });
    }

    [[qt::slot]] void childMouseSurvivesHiddenView() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<32;2;2M\x1b[<0;2;2m";

      verifyChildMouse(expected, [](QQuickWindow& window, TerminalItem& terminal) {
        const auto first = cellCenter(terminal, {});
        const auto moved = cellCenter(terminal, {.x = 1, .y = 1});

        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, first);
        terminal.setVisible(false);
        const auto restore = qScopeGuard([&terminal] {
          terminal.setVisible(true);
        });

        QVERIFY(!terminal.isVisible());
        sendMouse(window, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, moved);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, moved);
      });
    }

    [[qt::slot]] void closingOnePointerOwnerPreservesAnother() {
      constexpr std::string_view expected = "\x1b[<0;1;1M\x1b[<32;2;2M\x1b[<0;2;2m";

      verifyChildMouse(expected, [this, expected](QQuickWindow& window, TerminalItem& terminal) {
        client_->commands()->execute(window_actions::Action::split_horizontal);
        QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
        auto* other = focusedTerminalBeside(window, terminal);

        QVERIFY(other != nullptr && other != &terminal);
        const auto other_id = other->paneIdentity();

        beginChildMouseCapture(*other, expected.size());
        QTRY_COMPARE_WITH_TIMEOUT(client_->pane(terminal.paneIdentity())->acknowledged_frame, client_->pane(terminal.paneIdentity())->screen.frameId(), runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!terminal.prepareLinkPresentation(), runtime_wait_ms);
        sendMouse(window, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, cellCenter(terminal, {}));
        sendMouse(window, QEvent::MouseButtonPress, Qt::MiddleButton, Qt::LeftButton | Qt::MiddleButton, cellCenter(*other, {}));
        client_->commands()->execute(window_actions::Action::close_pane, QString::number(other_id));
        QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(client_->pane(other_id) == nullptr, runtime_wait_ms);
        const auto* remaining = terminalIn(window.contentItem());

        QVERIFY(remaining != nullptr);
        const auto* pane = client_->pane(remaining->paneIdentity());

        QVERIFY(pane != nullptr);
        QTRY_COMPARE_WITH_TIMEOUT(pane->acknowledged_frame, pane->screen.frameId(), runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!remaining->prepareLinkPresentation(), runtime_wait_ms);
        const auto moved = cellCenter(*remaining, {.x = 1, .y = 1});

        sendMouse(window, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton | Qt::MiddleButton, moved);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::MiddleButton, Qt::LeftButton, moved);
        sendMouse(window, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, moved);
      });
    }

    [[qt::slot]] void copyModeKeyboardSearch() {
      auto* clipboard = QGuiApplication::clipboard();
      auto saved_clipboard = test::copyClipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved_clipboard)] mutable {
        clipboard->setMimeData(saved.release());
      });

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      client_->terminals()->input(pane->id, "printf 'COPY_MODE_WORD_1\\nCOPY_MODE_WORD_2\\n'\r");
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).contains(QLatin1StringView("COPY_MODE_WORD_2")), runtime_wait_ms);
      terminal->forceActiveFocus();
      telar::qt::test::keyClick(window_, Qt::Key_B, NativeKeyAdapter::control_modifier);
      telar::qt::test::keyClick(window_, Qt::Key_BracketLeft);
      QVERIFY(client_->copy()->active());
      const auto* mode_bar = window_->findChild<NativeModeLayout*>();

      QVERIFY(mode_bar != nullptr);
      QTRY_COMPARE_WITH_TIMEOUT(modeTitle(*mode_bar), QStringLiteral("COPY"), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Slash);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::copy_search);
      client_->commands()->submitDialog({{QStringLiteral("text"), QStringLiteral("COPY_MODE_WORD_1")}});
      // The match found holds the cursor, nothing selected; y copies the match.
      QTRY_VERIFY_WITH_TIMEOUT(client_->copy()->state() && !client_->copy()->state()->anchor.hasValue() && client_->copy()->searchState().value(QStringLiteral("count")).toInt() > 0, runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Y);
      QVERIFY(!client_->copy()->active());
      QTRY_COMPARE_WITH_TIMEOUT(clipboard->text(), QStringLiteral("COPY_MODE_WORD_1"), runtime_wait_ms);

      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(peer.ready(), runtime_wait_ms);
      peer.request(telar::ClientAction::client_copy_mode, 1);
      QTRY_VERIFY_WITH_TIMEOUT(client_->copy()->active(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{1}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      telar::qt::test::keyPress(window_, Qt::Key_Q);
      QVERIFY(!client_->copy()->active());
      QTest::qWait(frame_settle_ms);
      const auto before_repeat = screenText(pane->screen);
      QKeyEvent repeated{QEvent::KeyPress, Qt::Key_Q, Qt::NoModifier, QStringLiteral("q"), true};

      QCoreApplication::sendEvent(window_, &repeated);
      telar::qt::test::keyRelease(window_, Qt::Key_Q);
      QTest::qWait(frame_settle_ms);
      QCOMPARE(screenText(pane->screen), before_repeat);
      QCOMPARE(client_->status()->error(), QString{});
    }

#ifdef TELAR_GUI_CUSTOM_LINK_HOST
    [[qt::slot]] void pointerLinkOpening() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const RecordedLinks recorder{directory_.filePath(QStringLiteral("pointer links.txt"))};
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      QVERIFY(terminal != nullptr && pane != nullptr);
      const auto link_presented = [terminal, pane] {
        return pane->acknowledged_frame == pane->screen.frameId() && !terminal->prepareLinkPresentation();
      };
      client_->terminals()->input(pane->id, "printf '\\033[2J\\033[Hhttps://pointer.test/x\\nPOINTER_LINK_READY\\n'\r");
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).startsWith(QLatin1StringView("https://pointer.test/x")) && screenText(pane->screen).contains(QLatin1StringView("POINTER_LINK_READY")), runtime_wait_ms);
      terminal->forceActiveFocus();
      const auto position = cellCenter(*terminal, {.x = 2});
      telar::qt::test::mouseMove(window_, position);
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://pointer.test/x"));
      QTest::qWait(frame_settle_ms);
      QVERIFY(test::waitForGuiCondition(link_presented, runtime_wait_ms));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, position);
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{QStringLiteral("https://pointer.test/x")}), runtime_wait_ms);
      telar::qt::test::mousePress(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      const auto dragged = position + QPoint{1, 0};
      QMouseEvent move{QEvent::MouseMove, QPointF{dragged}, QPointF{window_->mapToGlobal(dragged)}, Qt::NoButton, Qt::LeftButton, NativeKeyAdapter::link_modifier};
      QCoreApplication::sendEvent(window_, &move);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, dragged);
      QTest::qWait(frame_settle_ms);
      QCOMPARE(recorder.targets().size(), 1);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::AltModifier, position);
      QTest::qWait(frame_settle_ms);
      QCOMPARE(recorder.targets().size(), 1);
      telar::qt::test::keyClick(window_, Qt::Key_X);
      client_->terminals()->input(pane->id, "\x15");

      client_->terminals()->input(pane->id, "printf '\\033[?1000h'\r");
      QTRY_COMPARE(pane->screen.mouse().tracking, telar::MouseTracking::normal);
      const auto restore_tracking = qScopeGuard([this, identity = pane->id] {
        client_->terminals()->input(identity, "printf '\\033[?1000l'\r");
      });
      telar::qt::test::mouseMove(window_, position);
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://pointer.test/x"));
      QTest::qWait(frame_settle_ms);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      QTest::qWait(frame_settle_ms);
      QCOMPARE(recorder.targets().size(), 1);
      client_->terminals()->input(pane->id, "\x15");
      QVERIFY(test::waitForGuiCondition(link_presented, runtime_wait_ms));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier | Qt::ShiftModifier, position);
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{QStringLiteral("https://pointer.test/x"), QStringLiteral("https://pointer.test/x")}), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void pointerLinkRevalidation() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const RecordedLinks recorder{directory_.filePath(QStringLiteral("revalidated links.txt"))};
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      QVERIFY(terminal != nullptr && pane != nullptr);
      const auto link_presented = [terminal, pane] {
        return pane->acknowledged_frame == pane->screen.frameId() && !terminal->prepareLinkPresentation();
      };
      constexpr auto first_output = "printf '\\033[2J\\033[Hhttps://original.test\\nORIGINAL_READY\\n'\r";
      client_->terminals()->input(pane->id, first_output);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).startsWith(QLatin1StringView("https://original.test")) && screenText(pane->screen).contains(QLatin1StringView("ORIGINAL_READY")), runtime_wait_ms);
      terminal->forceActiveFocus();
      const auto position = cellCenter(*terminal, {.x = 2});
      telar::qt::test::mouseMove(window_, position);
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://original.test"));
      QTest::qWait(frame_settle_ms);
      QVERIFY(test::waitForGuiCondition(link_presented, runtime_wait_ms));
      telar::qt::test::mousePress(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      client_->terminals()->input(pane->id, "printf '\\033[2J\\033[Hhttps://replaced.test\\nREPLACED_READY\\n'\r");
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://replaced.test"));
      client_->terminals()->input(pane->id, first_output);
      QTRY_COMPARE(terminal->hoveredLink(), QStringLiteral("https://original.test"));
      QTest::qWait(frame_settle_ms);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      QTest::qWait(frame_settle_ms);
      QVERIFY(recorder.targets().isEmpty());

      QVERIFY(test::waitForGuiCondition(link_presented, runtime_wait_ms));
      telar::qt::test::mousePress(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QTest::qWait(frame_settle_ms);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      QTest::qWait(frame_settle_ms);
      QVERIFY(recorder.targets().isEmpty());
      QVERIFY(test::waitForGuiCondition(link_presented, runtime_wait_ms));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, NativeKeyAdapter::link_modifier, position);
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{QStringLiteral("https://original.test")}), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void textualAndRoutedLinks() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const RecordedLinks recorder{directory_.filePath(QStringLiteral("opened links ñ.txt"))};
      const auto* pane = firstPane();
      auto* terminal = terminalIn(window_->contentItem());
      QVERIFY(pane != nullptr && terminal != nullptr);
      constexpr std::string_view copy_uri = "https://copy.test/x";
      client_->terminals()->input(pane->id, "printf '\\033[2J\\033[Hhttps://copy.test/x\\nLINK_COPY_READY\\n'\r");
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).startsWith(QLatin1StringView("https://copy.test/x")) && screenText(pane->screen).contains(QLatin1StringView("LINK_COPY_READY")), runtime_wait_ms);
      terminal->forceActiveFocus();
      client_->commands()->execute(window_actions::Action::copy_mode);
      telar::qt::test::keyClick(window_, Qt::Key_Home);
      telar::qt::test::keyClick(window_, Qt::Key_Up);
      telar::qt::test::keyClick(window_, Qt::Key_Up);
      telar::qt::test::keyClick(window_, Qt::Key_O);
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{toQString(copy_uri)}), runtime_wait_ms);
      QVERIFY(client_->copy()->active());
      telar::qt::test::keyClick(window_, Qt::Key_Q);

      CommandPeer peer{memory_};
      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(peer.ready(), runtime_wait_ms);
      constexpr std::string_view routed_uri = "https://cli.test/$(id);date/中";
      peer.request(telar::ClientAction::client_open_link, 1, routed_uri);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{1}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{toQString(copy_uri), toQString(routed_uri)}), runtime_wait_ms);
      peer.request(telar::ClientAction::client_open_link, 2, "javascript:alert(1)");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("InvalidLink"));

      client_->terminals()->input(pane->id, "printf '\\033[2J\\033[H\\033]8;;https://osc8.test\\033\\\\SAFE\\033]8;;\\033\\\\\\n'\r");
      QTRY_COMPARE_WITH_TIMEOUT(toQString(pane->screen.linkAt(0)), QStringLiteral("https://osc8.test"), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(pane->acknowledged_frame, pane->screen.frameId(), runtime_wait_ms);
      const auto cell = terminal->cellSize();
      const auto clicked = terminal->mapToScene({cell.width() / 2, cell.height() / 2}).toPoint();
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::ControlModifier, clicked);
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), (QStringList{toQString(copy_uri), toQString(routed_uri), QStringLiteral("https://osc8.test")}), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredComponentUrlsAndActions() {
      const RecordedLinks recorder{directory_.filePath(QStringLiteral("configured links λ.txt"))};
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });
      const QTemporaryDir directory;
      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t=require('telar')
      local ui=t.ui
      return {api_version=2,client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('usage'))},
        bars={bottom={
          left=t.bar.static(ui.group({on_click=t.action.open_panel('usage'),url='https://bar-action.test',ui.label('Action λ')})),
          center=t.bar.tabs(),
          right=t.bar.static(ui.group({url='https://bar-only.test',ui.label('Bar URL')})),
        }},
        panels={usage=t.panel({title='Configured links',render=function() return ui.actions({
          ui.button({text='Close action',action=t.action.close_panel(),url='https://panel-action.test'}),
          ui.button({text='Panel URL',url='https://panel-only.test'}),
        }) end})},
      }}
    )";
      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto click = [this](const QString& kind, const QString& caption) {
        if (!test::waitForSynchronizedFrame(*window_, runtime_wait_ms)) {
          return false;
        }

        const auto* item = componentItem(kind, caption);
        if (item == nullptr) {
          return false;
        }

        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, item->mapRectToScene(item->boundingRect()).center().toPoint());
        return true;
      };
      QVERIFY(click(QStringLiteral("label"), QStringLiteral("Action λ")));
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Configured links"));
      QVERIFY(click(QStringLiteral("button"), QStringLiteral("Close action")));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QVERIFY(click(QStringLiteral("label"), QStringLiteral("Bar URL")));
      const QStringList bar_targets{QStringLiteral("https://bar-only.test")};
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), bar_targets, runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QVERIFY(click(QStringLiteral("button"), QStringLiteral("Panel URL")));
      const QStringList all_targets{QStringLiteral("https://bar-only.test"), QStringLiteral("https://panel-only.test")};
      QTRY_COMPARE_WITH_TIMEOUT(recorder.targets(), all_targets, runtime_wait_ms);
      QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
      QCOMPARE(client_->status()->error(), QString{});
    }

#endif

    [[qt::slot]] void configuredFileEditor() {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto* original = firstPane();

      QVERIFY(original != nullptr);
      const auto original_id = original->id;

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      auto restore = qScopeGuard([this, original_tabs, original_id] {
        client_->loadConfiguration({}, {}, {});
        closeTemporaryTab({.count = original_tabs, .pane_id = original_id});
      });

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_id, runtime_wait_ms);
      const auto source_id = firstPane()->id;
      const auto editor_path = directory_.filePath(QStringLiteral("link editor ñ"));

      writeTestFile(editor_path, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$0.args\"\nprintf 'FILE_EDITOR_READY\\n'\nexec /bin/sh\n");
      QVERIFY(QFile::setPermissions(editor_path, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner));
      const auto file_path = directory_.filePath(QStringLiteral("a $(id); 中.cpp"));

      writeTestFile(file_path, "file-link fixture\n");
      const auto config_path = directory_.filePath(QStringLiteral("file-editor.lua"));
      const auto source = QStringLiteral("return {api_version=2, client={editor=[[%1]]}}").arg(editor_path).toUtf8();

      writeTestFile(config_path, source.constData());
      client_->loadConfiguration(config_path, {}, {});
      QCOMPARE(toQString(client_->configuration().editor.view()), editor_path);
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(peer.ready(), runtime_wait_ms);
      const auto uri = QUrl::fromLocalFile(file_path).toEncoded();

      client_->commands()->execute(window_actions::Action::copy_mode);
      QVERIFY(client_->copy()->active());
      peer.request(telar::ClientAction::client_open_link, 1, {uri.constData(), static_cast<std::size_t>(uri.size())});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{1}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(readTestFile(editor_path + QStringLiteral(".args")), file_path.toUtf8() + '\n', runtime_wait_ms);
      const auto editor_ready = [&] {
        for (int row = 0; row < client_->panes()->rows()->rowCount(); ++row) {
          const auto record = client_->panes()->rows()->data(client_->panes()->rows()->index(row, 0), ListModel::record_role).toMap();
          const auto* pane = client_->pane(record.value(QStringLiteral("key")).toString().toULongLong());
          if (pane != nullptr && pane->id != source_id && screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("FILE_EDITOR_READY"))) {
            return true;
          }
        }

        return false;
      };

      QTRY_VERIFY_WITH_TIMEOUT(editor_ready(), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(qobject_cast<TerminalItem*>(window_->activeFocusItem()) != nullptr && qobject_cast<TerminalItem*>(window_->activeFocusItem())->paneIdentity() != source_id, qPrintable(windowObservation(*window_)), runtime_wait_ms);
      QVERIFY(client_->copy()->active());
      telar::qt::test::keyClick(window_, Qt::Key_Q);
      QVERIFY(!client_->copy()->active());
      const auto next_editor_directory = directory_.filePath(QStringLiteral("next-editor"));

      QVERIFY(QDir{}.mkpath(next_editor_directory));
      const auto next_editor = QDir{next_editor_directory}.filePath(QStringLiteral("nvim"));

      writeTestFile(next_editor, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$0.args\"\nexec /bin/sh\n");
      QVERIFY(QFile::setPermissions(next_editor, QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner));
      const auto next_source = QStringLiteral("return {api_version=2, client={editor=[[%1]]}}").arg(next_editor).toUtf8();

      writeTestFile(config_path, next_source.constData());
      client_->loadConfiguration(config_path, {}, {});
      const auto positioned_uri = uri + "#L12C3";

      peer.request(telar::ClientAction::client_open_link, 2, {positioned_uri.constData(), static_cast<std::size_t>(positioned_uri.size())});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_COMPARE_WITH_TIMEOUT(readTestFile(next_editor + QStringLiteral(".args")), QByteArray{"+call cursor(12, 3)\n"} + file_path.toUtf8() + '\n', runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 3, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(source_id));
      const QSignalSpy feedback{client_->notifications(), &NotificationsController::changed};
      const auto missing_uri = uri + ".missing";

      peer.request(telar::ClientAction::client_open_link, 3, {missing_uri.constData(), static_cast<std::size_t>(missing_uri.size())});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QVERIFY2(peer.result().status == telar::ClientCommandStatus::admitted, qPrintable(peer.result().text));
      QTRY_VERIFY2_WITH_TIMEOUT(!feedback.empty(), qPrintable(client_->status()->error()), runtime_wait_ms);
      QVERIFY(!client_->notifications()->center().items().empty());
      QCOMPARE(client_->notifications()->center().items().front().title.view(), std::string_view{"Could not open link"});
      QCOMPARE(client_->notifications()->center().items().front().message.view(), std::string_view{"FileNotFound"});
      dismissNotification();
      QCOMPARE(client_->status()->error(), QString{});
      client_->loadConfiguration({}, {}, {});
      closeTemporaryTab({.count = original_tabs, .pane_id = original_id});
      restore.dismiss();
    }

    [[qt::slot]] void kittyKeyboardInput() {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto* original_pane = firstPane();

      QVERIFY(original_pane != nullptr);
      const auto original_identity = original_pane->id;

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      auto restore = qScopeGuard([this, original_tabs, original_identity] {
        closeTemporaryTab({.count = original_tabs, .pane_id = original_identity});
      });

      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->id != original_identity && firstPane()->screen.frameId() > 0, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      terminal->forceActiveFocus();
      constexpr telar::Byte kitty_flags = 31;
      constexpr std::string_view expected = "\x1b[100;5u\x1b[100;5:3u";
      const auto capture = QStringLiteral("stty raw -echo; printf '\\033[>31u'; dd bs=1 count=%1 2>/dev/null | od -An -tx1 | tr -d ' \\n'; printf '\\033[<u'; stty sane\r").arg(expected.size());

      client_->terminals()->input(pane->id, capture.toUtf8());
      QTRY_COMPARE_WITH_TIMEOUT(pane->screen.modes().kitty_keyboard_flags, kitty_flags, runtime_wait_ms);
      QKeyEvent command{QEvent::KeyPress, Qt::Key_F1, NativeKeyAdapter::super_modifier};

      QCoreApplication::sendEvent(terminal, &command);
      QKeyEvent press{QEvent::KeyPress, Qt::Key_D, NativeKeyAdapter::control_modifier, QStringLiteral("\x04")};

      QCoreApplication::sendEvent(terminal, &press);
      QKeyEvent release{QEvent::KeyRelease, Qt::Key_D, Qt::NoModifier, QStringLiteral("d")};

      QCoreApplication::sendEvent(terminal, &release);
      const auto expected_hex = QString::fromLatin1(QByteArray{expected.data(), static_cast<qsizetype>(expected.size())}.toHex());

      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).remove(QLatin1Char('\n')).contains(expected_hex), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(pane->screen.modes().kitty_keyboard_flags, telar::Byte{0}, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
      closeTemporaryTab({.count = original_tabs, .pane_id = original_identity});
      restore.dismiss();
    }

    [[qt::slot]] void runtimeNotificationDeliveryAndRoutedDismissal() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(peer.ready(), runtime_wait_ms);
      peer.showNotification({.request_id = 2, .notification = {.level = telar::NotificationLevel::success, .duration_ms = telar::max_notification_duration_ms, .title = "Runtime notice", .message = "Delivered over the real protocol", .link = "https://example.com/notice"}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->notifications()->center().items().empty() && client_->notifications()->center().items().front().title.view() == "Runtime notice", runtime_wait_ms);
      const auto id = client_->notifications()->center().items().front().id;

      QCOMPARE(client_->notifications()->center().items().front().link.view(), std::string_view{"https://example.com/notice"});
      QTRY_VERIFY_WITH_TIMEOUT(!telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("notificationCard")).empty(), runtime_wait_ms);
      const auto* body = telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("notificationBody")).front();
      const auto body_point = body->mapToScene({body->width() / 2, body->height() / 2}).toPoint();

      telar::qt::test::mouseMove(window_, body_point);
      QTRY_VERIFY_WITH_TIMEOUT(body->property("hovered").toBool(), runtime_wait_ms);
      const auto* underline = telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("notificationUnderline")).front();

      QTRY_VERIFY_WITH_TIMEOUT(underline->isVisible(), runtime_wait_ms);
      peer.request(telar::ClientCommand{.request_id = 3, .action = telar::ClientAction::notification_dismiss, .target_id = id.value});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QTRY_VERIFY_WITH_TIMEOUT(client_->notifications()->center().find(id) == nullptr, runtime_wait_ms);
      peer.request(telar::ClientCommand{.request_id = 4, .action = telar::ClientAction::notification_dismiss, .target_id = id.value});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("NotificationNotFound"));

      constexpr std::uint64_t focus_notice_request = 5;

      peer.showNotification({.request_id = focus_notice_request, .notification = {.level = telar::NotificationLevel::info, .duration_ms = telar::max_notification_duration_ms, .title = "Dismiss and type", .message = "Keep the terminal ready"}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->notifications()->center().items().empty() && client_->notifications()->center().items().front().title.view() == "Dismiss and type", runtime_wait_ms);
      const auto focus_id = client_->notifications()->center().items().front().id;
      const auto focus_key = client_->notifications()->identity(focus_id);
      const auto closes = [&] {
        auto items = telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("notificationClose"));

        items.removeIf([&](const QQuickItem* item) {
          return item->property("identity").toString() != focus_key || !item->isEnabled();
        });

        return items;
      };

      QTRY_COMPARE_WITH_TIMEOUT(closes().size(), 1, runtime_wait_ms);
      const auto trace_focus = qEnvironmentVariableIsSet("TELAR_GUI_TEST_FOCUS_TRACE");
      const auto observation = [this, trace_focus] {
        if (trace_focus) {
          const auto* terminal = terminalIn(window_->contentItem());

          qInfo().noquote() << "notification focus" << windowObservation(*window_) << "terminal=" << terminal << "visible=" << (terminal != nullptr && terminal->isVisible()) << "focus=" << (terminal != nullptr && terminal->hasActiveFocus()) << "dialog=" << static_cast<int>(client_->dialogs()->kind());
        }
      };

      const auto focus_connection = QObject::connect(window_, &QQuickWindow::activeFocusItemChanged, window_, observation);
      const auto stop_observation = qScopeGuard([&] {
        QObject::disconnect(focus_connection);
      });

      const auto* close = closes().front();
      const auto point = close->mapToScene({close->width() / 2, close->height() / 2}).toPoint();

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, point);
      auto release_click = qScopeGuard([&] {
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, point);
      });

      QVERIFY(client_->notifications()->center().find(focus_id) != nullptr);
      QCOMPARE(client_->notifications()->center().find(focus_id)->phase, telar::gui::features::notifications::NotificationItem::Phase::exiting);
      observation();
      QTRY_VERIFY2_WITH_TIMEOUT(window_->activeFocusItem() == terminalIn(window_->contentItem()), qPrintable(windowObservation(*window_)), runtime_wait_ms);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, point);
      release_click.dismiss();
      QTRY_VERIFY_WITH_TIMEOUT(client_->notifications()->center().items().empty(), runtime_wait_ms);
    }

    [[qt::slot]] void routedDismissalOfFocusedNotificationReturnsToTerminal() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(peer.ready(), runtime_wait_ms);
      peer.showNotification({.request_id = 1, .notification = {.level = telar::NotificationLevel::info, .duration_ms = telar::max_notification_duration_ms, .title = "Focused notice", .message = "Remove the focused widget"}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->notifications()->center().items().empty() && client_->notifications()->center().items().front().title.view() == "Focused notice", runtime_wait_ms);
      const auto identity = client_->notifications()->center().items().front().id;
      const auto key = client_->notifications()->identity(identity);
      const auto closes = [&] {
        auto items = test::visualItems(*window_->contentItem(), QStringLiteral("notificationClose"));

        items.removeIf([&](const QQuickItem* item) {
          return item->property("identity").toString() != key || !item->isEnabled();
        });

        return items;
      };

      QTRY_COMPARE_WITH_TIMEOUT(closes().size(), 1, runtime_wait_ms);
      const auto cleanup = qScopeGuard([this, key] {
        client_->notifications()->dismiss(key);
      });

      const QPointer<QQuickItem> close{closes().front()};

      QCOMPARE(close->property("identity").toString(), key);
      QVERIFY(close->isEnabled());
      close->forceActiveFocus(Qt::TabFocusReason);
      QTRY_VERIFY2_WITH_TIMEOUT(close != nullptr && window_->activeFocusItem() == close.data(), qPrintable(windowObservation(*window_)), runtime_wait_ms);
      peer.request(telar::ClientCommand{.request_id = 2, .action = telar::ClientAction::notification_dismiss, .target_id = identity.value});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QTRY_VERIFY_WITH_TIMEOUT(client_->notifications()->center().items().empty(), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(window_->activeFocusItem() == terminalIn(window_->contentItem()), qPrintable(windowObservation(*window_)), runtime_wait_ms);
      sendTextKeys(QLatin1StringView{"printf 'NOTICE_FOCUS_RESTORED\\n'"});
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      const auto restored_output = [this] {
        const auto rows = screenText(firstPane()->screen, ScreenTextLayout::logical).split(QLatin1Char('\n'));

        return std::ranges::any_of(rows, [](const QString& row) {
          return row.trimmed() == QLatin1StringView("NOTICE_FOCUS_RESTORED");
        });
      };

      QTRY_VERIFY2_WITH_TIMEOUT(restored_output(), qPrintable(screenText(firstPane()->screen, ScreenTextLayout::logical)), runtime_wait_ms);
    }

    [[qt::slot]] void removingFocusedNotificationWithoutDisabledFrameReturnsToTerminal() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      client_->notifications()->publish({.level = telar::NotificationLevel::info, .title = "Removed delivered control", .message = "No intermediate disabled record", .link = {}, .duration_ns = telar::max_notification_duration_ms * NotificationInput::nanoseconds_per_millisecond});
      const auto closes = [&] {
        return test::visualItems(*window_->contentItem(), QStringLiteral("notificationClose"));
      };

      QTRY_COMPARE_WITH_TIMEOUT(closes().size(), 1, runtime_wait_ms);
      const auto identity = client_->notifications()->identity(client_->notifications()->center().items().front().id);
      const auto cleanup = qScopeGuard([this, identity] {
        client_->notifications()->dismiss(identity);
      });

      auto* close = closes().front();

      QVERIFY(close->isEnabled());
      close->forceActiveFocus(Qt::TabFocusReason);
      QTRY_COMPARE_WITH_TIMEOUT(window_->activeFocusItem(), close, runtime_wait_ms);
      auto* owner = close->parentItem();

      while (owner != nullptr && qobject_cast<NotificationLayout*>(owner) == nullptr) {
        owner = owner->parentItem();
      }

      auto* layout = qobject_cast<NotificationLayout*>(owner);

      QVERIFY(layout != nullptr);
      auto* records = dynamic_cast<ListModel*>(layout->cards());

      QVERIFY(records != nullptr);
      QCOMPARE(records->rowCount(), 1);
      records->reconcile({});
      QTRY_VERIFY2_WITH_TIMEOUT(window_->activeFocusItem() == terminalIn(window_->contentItem()), qPrintable(windowObservation(*window_)), runtime_wait_ms);
    }

    // Lua bindings run on the Lua thread; wait until their results have been applied.
    void settleLua() {
      QTRY_VERIFY_WITH_TIMEOUT(test::ComponentActions::luaIdle(*client_), runtime_wait_ms);
      QCoreApplication::processEvents();
    }

    [[qt::slot]] void configuredBindings() {
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, binding_configuration);
      writeTestFile(directory.filePath(QStringLiteral("helper.lua")), "return function(context) assert(context.focused_pane_id > 0 and context.pane_count > 0) return telar.action.toggle_sidebar() end");
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      const auto commands = client_->commands()->list();

      QVERIFY(std::ranges::any_of(commands, [](const auto& entry) {
        const auto record = entry.toMap();

        const auto shortcut = platform::usesCommandKey() ? QStringLiteral("⌃A C") : QStringLiteral("Ctrl+a c");

        return record.value(QStringLiteral("action")).template value<window_actions::Action>() == window_actions::Action::new_tab && record.value(QStringLiteral("shortcut")) == shortcut;
      }));

      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      const auto clear_input = qScopeGuard([this, identity = pane->id] {
        client_->terminals()->input(identity, "\x15");
      });

      terminal->forceActiveFocus();
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;
      const auto visible = client_->display()->sidebarVisible();
      const QSignalSpy configuration_events{client_.get(), &ApplicationController::configurationChanged};
      const QSignalSpy focus_events{window_, &QQuickWindow::activeFocusItemChanged};

      telar::qt::test::keyClick(window_, Qt::Key_A, control);
      QVERIFY(client_->status()->prefixPending());
      const auto* mode_bar = window_->findChild<NativeModeLayout*>();

      QVERIFY(mode_bar != nullptr);
      QTRY_COMPARE_WITH_TIMEOUT(modeTitle(*mode_bar), QStringLiteral("PREFIX"), runtime_wait_ms);
      writeTestFile(directory.filePath(QStringLiteral("unused.lua")), "return {}");
      constexpr int prefix_wait_ms = 1100;

      QTest::qWait(prefix_wait_ms);
      QVERIFY(client_->status()->prefixPending());
      telar::qt::test::keyPress(window_, Qt::Key_S);
      QVERIFY(!client_->status()->prefixPending());
      settleLua();
      QCOMPARE(client_->status()->error(), QString{});
      QVERIFY2(client_->display()->sidebarVisible() == !visible, qPrintable(QStringLiteral("Configuration reloads: %1; focus changes: %2; dialog: %3; copy mode: %4").arg(configuration_events.count()).arg(focus_events.count()).arg(static_cast<int>(client_->dialogs()->kind())).arg(static_cast<int>(client_->copy()->active()))));
      QKeyEvent repeated{QEvent::KeyPress, Qt::Key_S, Qt::NoModifier, QStringLiteral("s"), true};

      QCoreApplication::sendEvent(window_, &repeated);
      QCOMPARE(client_->display()->sidebarVisible(), !visible);
      telar::qt::test::keyRelease(window_, Qt::Key_S);
      telar::qt::test::keyClick(window_, Qt::Key_A, control);
      QVERIFY(client_->status()->prefixPending());
      telar::qt::test::keyClick(window_, Qt::Key_S);
      QVERIFY(!client_->status()->prefixPending());
      settleLua();
      QCOMPARE(client_->display()->sidebarVisible(), visible);

      telar::qt::test::keyClick(window_, Qt::Key_A, control);
      QVERIFY(client_->status()->prefixPending());
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QVERIFY(!client_->status()->prefixPending());
      telar::qt::test::keyClick(window_, Qt::Key_A, control);
      QVERIFY(client_->status()->prefixPending());
      client_->commands()->execute(window_actions::Action::palette);
      QVERIFY(!client_->status()->prefixPending());
      client_->commands()->execute(window_actions::Action::cancel);
      terminal->forceActiveFocus();

      const auto collapsed = client_->display()->workspaceListCollapsed();

      sendTextKeys(QLatin1StringView("gg"));
      QCOMPARE(client_->display()->workspaceListCollapsed(), !collapsed);
      sendTextKeys(QLatin1StringView("gg"));
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      sendTextKeys(QLatin1StringView("gk"));
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).contains(QLatin1StringView("gk")), runtime_wait_ms);
      client_->terminals()->input(pane->id, "\x15");

      verifyExpressionBindings(*pane);
      QVERIFY(!QTest::currentTestFailed());
      QCOMPARE(client_->status()->error(), QString{});
    }

    // The expression bindings of binding_configuration paste text, type keys and consume a key.
    void verifyExpressionBindings(const application::Pane<telar::Memory>& pane) {
      telar::qt::test::keyClick(window_, Qt::Key_P, Qt::AltModifier);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane.screen).contains(QLatin1StringView("GUI_BINDING_PASTE")), runtime_wait_ms);
      client_->terminals()->input(pane.id, "printf '");
      telar::qt::test::keyClick(window_, Qt::Key_K, Qt::AltModifier);
      settleLua();
      client_->terminals()->input(pane.id, "\\n'\r");
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane.screen).contains(QLatin1StringView("\nGUI_BINDING_KEYS ")), runtime_wait_ms);
      QTest::qWait(frame_settle_ms);
      const auto before_consume = screenText(pane.screen);

      telar::qt::test::keyClick(window_, Qt::Key_V, Qt::AltModifier);
      QTest::qWait(frame_settle_ms);
      const auto after_consume = screenText(pane.screen);

      QVERIFY2(after_consume == before_consume, qPrintable(QStringLiteral("Before consume:\n%1\nAfter consume:\n%2\n%3").arg(before_consume, after_consume, windowObservation(*window_))));
    }

    [[qt::slot]] void bindingReloadOwnership() {
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, "return {api_version=2, client={prefix='ctrl+a', keybindings={telar.bind({'s'}, function() return telar.action.toggle_sidebar() end)}}}");
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(path, {}, {});
      auto* terminal = terminalIn(window_->contentItem());

      QVERIFY(terminal != nullptr);
      terminal->forceActiveFocus();
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;

      telar::qt::test::keyClick(window_, Qt::Key_A, control);
      telar::qt::test::keyPress(window_, Qt::Key_S);
      writeTestFile(path, "return {api_version=2, client={keybindings={telar.bind_global({'s'}, telar.action.toggle_workspace_list())}}}");
      client_->loadConfiguration(path, {}, {});
      const auto collapsed = client_->display()->workspaceListCollapsed();
      QKeyEvent repeated{QEvent::KeyPress, Qt::Key_S, Qt::NoModifier, QStringLiteral("s"), true};

      QCoreApplication::sendEvent(window_, &repeated);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      telar::qt::test::keyRelease(window_, Qt::Key_S);
      telar::qt::test::keyClick(window_, Qt::Key_S);
      QCOMPARE(client_->display()->workspaceListCollapsed(), !collapsed);
      telar::qt::test::keyClick(window_, Qt::Key_S);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void paneSurfacesShareTheChromeStyle() {
      client_->commands()->execute(window_actions::Action::split_horizontal);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::split_vertical);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 3, runtime_wait_ms);
      // A new pane grows from zero size while the layout animates; a loaded machine can still be
      // on the first animation frame after any fixed wait.
      const auto settled = [this] {
        const auto surfaces = test::visualItems(*window_->contentItem(), QStringLiteral("paneSurface"));

        return surfaces.size() == 3 && std::ranges::all_of(surfaces, [](const QQuickItem* surface) {
          return surface->isVisible() && !surface->parentItem()->property("resizing").toBool();
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(settled(), runtime_wait_ms);
      const auto surfaces = test::visualItems(*window_->contentItem(), QStringLiteral("paneSurface"));
      const auto frames = test::visualItems(*window_->contentItem(), QStringLiteral("paneFrame"));

      QCOMPARE(surfaces.size(), 3);
      QCOMPARE(frames.size(), surfaces.size());
      for (qsizetype index = 0; index < surfaces.size(); ++index) {
        const auto* surface = surfaces[index];
        const auto* frame = frames[index];

        QVERIFY(surface->isVisible());
        QCOMPARE(surface->position(), frame->position());
        QCOMPARE(surface->size(), frame->size());
        // A pane surface and its frame share one radius, the pane decoration's.
        QCOMPARE(surface->property("radius").toReal(), frame->property("radius").toReal());
        QCOMPARE(frame->property("radius").toReal(), telar::gui::features::workbench::PaneDecorationGeometry::frame_radius * WindowDisplay::chromeRatio());
      }

      // Focus is a full accent frame on one pane; the others keep a faint hairline.
      constexpr qreal accent_alpha_threshold = 0.5;

      QCOMPARE(std::ranges::count_if(frames, [](const auto* frame) {
        return frame->property("borderAlpha").toReal() > accent_alpha_threshold;
      }),
          1);
      captureArtifact(QStringLiteral("chrome-split-panes"));

      // The focused pane offers its four actions as visible buttons.
      auto actions = test::visualItems(*window_->contentItem(), QStringLiteral("paneAction"));

      actions.removeIf([](const QQuickItem* action) {
        return !action->isVisible();
      });

      QCOMPARE(actions.size(), 4);
      captureArtifact(QStringLiteral("chrome-pane-actions"));
      const auto split = std::ranges::find_if(actions, [](const auto* action) {
        return action->property("modelData").toMap().value(QStringLiteral("label")).toString() == QLatin1StringView("Split right");
      });

      QVERIFY(split != actions.end());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, (*split)->mapToScene((*split)->boundingRect().center()).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 4, runtime_wait_ms);
      while (client_->panes()->rows()->rowCount() > 1) {
        const auto count = client_->panes()->rows()->rowCount();
        const auto key = client_->panes()->rows()->data(client_->panes()->rows()->index(count - 1, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString();

        // Model projections can arrive before the acknowledgement releases the
        // preceding pane operation. Wait for that operation before closing again.
        QTRY_VERIFY_WITH_TIMEOUT(!test::FramePacing::requestsPending(*client_), runtime_wait_ms);
        client_->commands()->execute(window_actions::Action::close_pane, key);
        QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), count - 1, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      }

      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void paneTransitionsResizeTheTerminalOnlyOnce() {
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QPointer<TerminalItem> terminal{terminalIn(window_->contentItem())};

      QVERIFY(terminal != nullptr);
      const QSignalSpy widths{terminal, &QQuickItem::widthChanged};
      const QSignalSpy heights{terminal, &QQuickItem::heightChanged};

      client_->commands()->execute(window_actions::Action::split_horizontal);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      const auto split_id = client_->panes()->rows()->data(client_->panes()->rows()->index(1, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString();
      auto* layout = window_->findChild<PaneMotionLayout*>();

      QVERIFY(layout != nullptr);
      QTRY_COMPARE_WITH_TIMEOUT(layout->items()->rowCount(), 2, runtime_wait_ms);
      const auto settled = [&] {
        const auto* model = layout->items();

        for (int index = 0; index < model->rowCount(); ++index) {
          const auto record = model->data(model->index(index, 0), ListModel::record_role).toMap();
          if (record.value(QStringLiteral("visualBounds")).toRectF() != QRectF{record.value(QStringLiteral("x")).toReal(), record.value(QStringLiteral("y")).toReal(), record.value(QStringLiteral("width")).toReal(), record.value(QStringLiteral("height")).toReal()}) {
            return false;
          }
        }

        return true;
      };

      QTRY_VERIFY_WITH_TIMEOUT(settled(), runtime_wait_ms);
      QVERIFY(terminal != nullptr);
      QCOMPARE(widths.size(), 1);
      QVERIFY(heights.size() <= 1);
      client_->commands()->execute(window_actions::Action::close_pane, split_id);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(layout->items()->rowCount(), 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(settled(), runtime_wait_ms);
      QVERIFY(terminal != nullptr);
      QCOMPARE(widths.size(), 2);
      QVERIFY(heights.size() <= 2);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void splitCloseAndTabs() {
      auto* terminal = terminalIn(window_->contentItem());
      if (terminal == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;
      QKeyEvent prefix{QEvent::KeyPress, Qt::Key_B, control};
      QKeyEvent split{QEvent::KeyPress, Qt::Key_Percent, Qt::NoModifier, QStringLiteral("%")};

      QCoreApplication::sendEvent(terminal, &prefix);
      QCoreApplication::sendEvent(terminal, &split);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      QCOMPARE(client_->panes()->dividers()->rowCount(), 1);
      const auto divider = client_->panes()->dividers()->data(client_->panes()->dividers()->index(0, 0), ListModel::record_role).toMap();
      const auto first_width = client_->panes()->rows()->data(client_->panes()->rows()->index(0, 0), ListModel::record_role).toMap().value(QStringLiteral("width")).toReal();

      client_->panes()->resizeDivider(divider.value(QStringLiteral("key")).toString().toInt(), divider.value(QStringLiteral("x")).toReal() + divider_drag_pixels, divider.value(QStringLiteral("y")).toReal(), true);
      const auto resized_width = client_->panes()->rows()->data(client_->panes()->rows()->index(0, 0), ListModel::record_role).toMap().value(QStringLiteral("width")).toReal();

      QVERIFY(resized_width > first_width);
      const auto split_id = client_->panes()->rows()->data(client_->panes()->rows()->index(1, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString();

      QTRY_VERIFY_WITH_TIMEOUT(client_->pane(split_id.toULongLong())->screen.frameId() > 0, runtime_wait_ms);
      const auto first_index = client_->panes()->rows()->index(0, 0);
      const auto first_record = client_->panes()->rows()->data(first_index, ListModel::record_role).toMap();
      constexpr qsizetype bottom_band_index = 1;
      const auto bands = first_record.value(QStringLiteral("panels")).toList();

      QVERIFY(bands.size() > bottom_band_index);
      const auto bottom_band = bands[bottom_band_index].toRectF();
      const auto frame_origin = QPointF{first_record.value(QStringLiteral("x")).toReal(), first_record.value(QStringLiteral("y")).toReal()};
      const auto workbench_origin = client_->display()->geometry().value(QStringLiteral("terminal")).toRectF().topLeft();

      QTest::qWait(frame_settle_ms);
      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, (workbench_origin + frame_origin + bottom_band.center()).toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(client_->panes()->rows()->data(first_index, ListModel::record_role).toMap().value(QStringLiteral("focused")).toBool(), runtime_wait_ms);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, (workbench_origin + frame_origin + bottom_band.center()).toPoint());
      client_->commands()->execute(window_actions::Action::focus_pane, split_id);

      const QTemporaryDir configuration_directory;

      QVERIFY(configuration_directory.isValid());
      const auto configuration_path = configuration_directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(configuration_path, R"(
return {api_version=2, client={keybindings={
  telar.bind_global({'alt+h'}, function() return {telar.action.navigate_pane{direction='left'}} end),
  telar.bind_global({'alt+l'}, telar.action.navigate_pane{direction='right'})
}}}
)");
      const auto restore_configuration = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(configuration_path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      // alt+h runs a Lua callback, whose result reaches the event loop after the Lua thread
      // returns; alt+l waits behind it.
      telar::qt::test::keyClick(window_, Qt::Key_H, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->panes()->rows()->data(client_->panes()->rows()->index(0, 0), ListModel::record_role).toMap().value(QStringLiteral("focused")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_L, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->panes()->rows()->data(client_->panes()->rows()->index(1, 0), ListModel::record_role).toMap().value(QStringLiteral("focused")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
      client_->commands()->execute(window_actions::Action::close_pane, split_id);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), 2, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->screen.frameId() > 0, runtime_wait_ms);
      const auto first_tab = client_->tabs()->rows()->data(client_->tabs()->rows()->index(0, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString();

      client_->commands()->execute(window_actions::Action::select_tab, first_tab);
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->screen.frameId() > 0, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    // One change of the dialog that moves the line search to another pane and another kind
    // reaches every prompt line as one value: the line it leaves never hosts the new kind, not even
    // between the kind and the pane.
    [[qt::slot]] void lineSearchMovesBetweenPanesAtOnce() {
      auto* terminal = terminalIn(window_->contentItem());
      if (terminal == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;
      QKeyEvent prefix{QEvent::KeyPress, Qt::Key_B, control};
      QKeyEvent split{QEvent::KeyPress, Qt::Key_Percent, Qt::NoModifier, QStringLiteral("%")};

      QCoreApplication::sendEvent(terminal, &prefix);
      QCoreApplication::sendEvent(terminal, &split);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      const auto key = [this](int row) {
        return client_->panes()->rows()->data(client_->panes()->rows()->index(row, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString();
      };

      const auto first = key(0);
      const auto second = key(1);
      const auto line = [this](const QString& pane) -> QQuickItem* {
        for (auto* item : test::visualItems(*window_->contentItem(), QString{})) {
          if (item->property("scrollbackSearch").isValid() && item->property("paneId").toString() == pane) {
            return item;
          }
        }

        return nullptr;
      };

      // The search leaves the first pane, which has no focus, so its line hosts nothing before
      // or after.
      client_->commands()->execute(window_actions::Action::focus_pane, second);
      QTRY_VERIFY_WITH_TIMEOUT(client_->panes()->rows()->data(client_->panes()->rows()->index(1, 0), ListModel::record_role).toMap().value(QStringLiteral("focused")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(line(first) != nullptr && line(second) != nullptr, runtime_wait_ms);
      const auto* first_line = line(first);
      const auto* second_line = line(second);

      test::HistoryPresentation::showLineSearch(*client_, Store::Dialog::history, first.toULongLong());
      QVERIFY(!first_line->property("searching").toBool());
      const QSignalSpy first_scrollback{first_line, SIGNAL(scrollbackSearchChanged())};
      const QSignalSpy first_search{first_line, SIGNAL(searchChanged())};

      // The scrollback search would show on the first pane's line if the kind arrived before the
      // pane.
      test::HistoryPresentation::showLineSearch(*client_, Store::Dialog::copy_search, second.toULongLong());
      QVERIFY(second_line->property("scrollbackSearch").toBool());
      QCOMPARE(first_scrollback.count(), 0);
      QCOMPARE(first_search.count(), 0);

      test::HistoryPresentation::showLineSearch(*client_, Store::Dialog::none, 0);
      QVERIFY(!second_line->property("searching").toBool());
      client_->commands()->execute(window_actions::Action::close_pane, second);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void kittyGraphicsRendering() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      auto const* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required pane fixture is missing");
      }

      QByteArray pixels;
      constexpr unsigned source_pixels = 4;
      constexpr unsigned full_channel = 255;

      for (unsigned index = 0; index < source_pixels; ++index) {
        pixels.append(static_cast<char>(full_channel));
        pixels.append(static_cast<char>(0));
        pixels.append(static_cast<char>(0));
        pixels.append(static_cast<char>(full_channel));
      }

      const auto command = QByteArray{"printf '\\033_Ga=T,f=32,s=2,v=2,i=37,c=8,r=4,q=2;"} + pixels.toBase64() + "\\033\\\\'\r";

      client_->terminals()->input(pane->id, command);
      QTRY_VERIFY_WITH_TIMEOUT(!pane->graphics.placements().empty(), runtime_wait_ms);
      const auto placement = pane->graphics.placements().front();

      QTRY_VERIFY_WITH_TIMEOUT(pane->graphics.readyImage(placement.key) != nullptr, runtime_wait_ms);
      const auto* image = pane->graphics.readyImage(placement.key);
      if (image == nullptr) {
        QFAIL("Required image fixture is missing");
      }

      QCOMPARE(image->pixels().size(), std::size_t{16});
      auto const* terminal = terminalIn(window_->contentItem());
      if (terminal == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      const auto cell = terminal->cellSize();
      const auto geometry = ImageGeometry::resolve(placement, image->description(), {.x = static_cast<float>(cell.width()), .y = static_cast<float>(cell.height())}, static_cast<float>(window_->devicePixelRatio()));
      const auto back = static_cast<qint64>(pane->screen.scroll().total_rows) - pane->screen.rows() - pane->screen.scroll().offset;
      const auto point = terminal->mapToScene(QPointF{geometry.destination.x + (geometry.destination.width / 2), geometry.destination.y + (static_cast<qreal>(back) * cell.height()) + (geometry.destination.height / 2)});

      QTest::qWait(frame_settle_ms);
      const auto captured = window_->grabWindow();

      QVERIFY(!captured.isNull());
      const auto pixel = captured.pixelColor((point * window_->devicePixelRatio()).toPoint());
      const bool expected_pixel = pixel.red() > 200 && pixel.green() < 50 && pixel.blue() < 50;
      const auto failure_capture = qEnvironmentVariable("TELAR_GUI_TEST_FAILURE_CAPTURE");
      if (!expected_pixel && !failure_capture.isEmpty()) {
        QVERIFY(captured.save(failure_capture));
      }

      const auto diagnostic = QStringLiteral("pixel=%1 scene=%2,%3 terminal=%4,%5 back=%6 imageY=%7 capturedHeight=%8")
                                  .arg(pixel.name())
                                  .arg(point.x())
                                  .arg(point.y())
                                  .arg(terminal->width())
                                  .arg(terminal->height())
                                  .arg(back)
                                  .arg(geometry.destination.y)
                                  .arg(captured.height());

      QVERIFY2(expected_pixel, qPrintable(diagnostic));
      client_->terminals()->input(pane->id, "printf '\\033_Ga=d,d=I,i=37,q=2;\\033\\\\'\r");
      QTRY_VERIFY_WITH_TIMEOUT(pane->graphics.placements().empty(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void paletteModesKeepQueriesAndRejectStaleChoices() {
      const auto original_panes = client_->panes()->rows()->rowCount();

      client_->commands()->execute(window_actions::Action::palette);
      client_->palette()->search(QStringLiteral(">Split right"));
      QCOMPARE(client_->palette()->state().value(QStringLiteral("count")).toInt(), 1);
      const auto state = client_->palette()->state();
      const auto key = state.value(QStringLiteral("selectedKey")).toString();
      const auto revision = state.value(QStringLiteral("revision")).toString();

      QVERIFY(!key.isEmpty());
      client_->palette()->search(QStringLiteral(">no matching command exists here"));
      client_->palette()->activate({{QStringLiteral("key"), key}, {QStringLiteral("revision"), revision}});
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QCOMPARE(client_->panes()->rows()->rowCount(), original_panes);
      client_->palette()->search(QStringLiteral(">Split right"));
      const auto previous = client_->palette()->state();

      client_->commands()->execute(window_actions::Action::cancel);
      client_->commands()->execute(window_actions::Action::palette);
      client_->palette()->search(QStringLiteral(">Split right"));
      client_->palette()->activate({{QStringLiteral("key"), previous.value(QStringLiteral("selectedKey"))}, {QStringLiteral("revision"), previous.value(QStringLiteral("revision"))}});
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QCOMPARE(client_->panes()->rows()->rowCount(), original_panes);
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void paletteSearchesEveryKindWithoutPrefix() {
      const auto rows = [&] {
        return client_->palette()->geometry().value(QStringLiteral("rows")).toList();
      };

      client_->commands()->execute(window_actions::Action::palette);
      QCOMPARE(client_->palette()->state().value(QStringLiteral("editorText")).toString(), QString{});
      QCOMPARE(client_->palette()->state().value(QStringLiteral("mode")).toInt(), static_cast<int>(application::palette::PaletteMode::all));
      client_->palette()->search(QStringLiteral("Split right"));
      QCOMPARE(client_->palette()->state().value(QStringLiteral("selectedKind")).toString(), QStringLiteral("action"));
      QVERIFY(rows().size() >= 2);
      QCOMPARE(rows().back().toMap().value(QStringLiteral("key")).toString(), QStringLiteral("suggest:query"));

      // "cl" also matches Close tab and Close pane, which a two-letter guess must not preselect.
      client_->palette()->search(QStringLiteral("cl"));
      QVERIFY(!rows().empty());
      QVERIFY(!rows().front().toMap().value(QStringLiteral("destructive")).toBool());

      // A prefix narrows the search to one kind and drops the suggestion row.
      client_->palette()->search(QStringLiteral(">Split right"));
      QCOMPARE(client_->palette()->state().value(QStringLiteral("count")).toInt(), 1);
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void suggestionPaletteKeepsUnavailableRequestsEditable() {
      client_->commands()->execute(window_actions::Action::suggest_command);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QCOMPARE(client_->palette()->state().value(QStringLiteral("editorText")).toString(), QStringLiteral("?"));
      QVERIFY(!client_->palette()->suggestion().value(QStringLiteral("canSubmit")).toBool());
      client_->palette()->search(QStringLiteral("?list files"));
      auto const* search = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(search->text(), QStringLiteral("?list files"), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      const auto suggestion = [this] {
        return client_->palette()->suggestion();
      };

      QTRY_VERIFY_WITH_TIMEOUT(suggestion().value(QStringLiteral("failed")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QCOMPARE(suggestion().value(QStringLiteral("message")).toString(), QStringLiteral("Configure runtime.engine to enable suggestions."));
      const auto obsolete = suggestion().value(QStringLiteral("revision")).toString();

      client_->palette()->search(QStringLiteral("?new task"));
      QCOMPARE(suggestion().value(QStringLiteral("heading")).toString(), QStringLiteral("Start with a task"));
      client_->palette()->submitSuggestion(obsolete);
      QCOMPARE(suggestion().value(QStringLiteral("heading")).toString(), QStringLiteral("Start with a task"));
      QTRY_COMPARE_WITH_TIMEOUT(search->text(), QStringLiteral("?new task"), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(suggestion().value(QStringLiteral("failed")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void suggestionBackRestoresItsActionQueryAndEditorSelection() {
      client_->commands()->execute(window_actions::Action::palette);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        client_->commands()->execute(window_actions::Action::cancel);
      });

      const auto query = QStringLiteral(">Suggest a command");

      client_->palette()->search(query);
      QCOMPARE(client_->palette()->state().value(QStringLiteral("count")).toInt(), 1);
      const QPointer<NativeFormField> search{window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"))};

      QVERIFY(search != nullptr);
      QTRY_COMPARE_WITH_TIMEOUT(search->text(), query, runtime_wait_ms);
      constexpr int anchor = 7;
      constexpr int cursor = 3;

      search->select(anchor, cursor);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_COMPARE_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("editorText")).toString(), QStringLiteral("?"), runtime_wait_ms);
      QVERIFY(client_->palette()->suggestion().value(QStringLiteral("hasParent")).toBool());
      QVERIFY(search != nullptr);
      QCOMPARE(window_->findChild<NativeFormField*>(QStringLiteral("commandSearch")), search.data());
      client_->palette()->search(QStringLiteral("?child task"));
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_COMPARE_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("editorText")).toString(), query, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(search->text(), query, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(search->cursorPosition(), cursor, runtime_wait_ms);
      QCOMPARE(search->selectionStart(), cursor);
      QCOMPARE(search->selectionEnd(), anchor);
      QVERIFY(!client_->palette()->suggestion().value(QStringLiteral("hasParent")).toBool());
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void paletteNavigationChoosesAnExistingTab() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_pane = firstPane()->id;
      const auto original_tab = firstPane()->location.tab_id;
      const auto original_tabs = client_->tabs()->rows()->rowCount();

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_pane, runtime_wait_ms);
      const auto destination = firstPane()->id;
      const auto destination_tab = firstPane()->location.tab_id;

      client_->commands()->execute(window_actions::Action::rename_tab);
      client_->commands()->submitDialog({{QStringLiteral("text"), QStringLiteral("PALETTE_DESTINATION")}});
      client_->commands()->execute(window_actions::Action::select_tab, QString::number(original_tab));
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == original_pane, runtime_wait_ms);
      terminalIn(window_->contentItem())->forceActiveFocus();
      telar::qt::test::keyClick(window_, Qt::Key_B, NativeKeyAdapter::control_modifier);
      telar::qt::test::keyClick(window_, Qt::Key_G);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette, runtime_wait_ms);
      client_->palette()->search(QStringLiteral("@PLT_DST"));
      QTRY_COMPARE_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("count")).toInt(), 1, runtime_wait_ms);
      const auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), QStringLiteral("@PLT_DST"), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == destination, runtime_wait_ms);
      QCOMPARE(client_->tabs()->rows()->rowCount(), original_tabs + 1);
      client_->commands()->execute(window_actions::Action::close_tab, QString::number(destination_tab));
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::select_tab, QString::number(original_tab));
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == original_pane, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void pathPickerBrowsesAndInsertsWithoutExecuting() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && !firstPane()->cwd.empty(), runtime_wait_ms);
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto root = QFileInfo{directory.path()}.canonicalFilePath();

      QVERIFY(QDir{root}.mkdir(QStringLiteral("folder")));
      writeTestFile(root + QStringLiteral("/folder/a b'c.txt"), "path fixture");
      const auto original = toQString(firstPane()->cwd);
      const auto pane_id = firstPane()->id;
      const auto change_directory = [this, pane_id](QString path) {
        path.replace(QLatin1Char('\''), QLatin1StringView("'\\''"));
        client_->terminals()->input(pane_id, QByteArray{"\x15"
                                                        "cd '"} +
                                                 path.toUtf8() + "' && pwd\r");
      };

      const auto restore = qScopeGuard([&] {
        client_->commands()->execute(window_actions::Action::cancel);
        change_directory(original);
      });

      change_directory(root);
      QTRY_COMPARE_WITH_TIMEOUT(toQString(firstPane()->cwd), root, runtime_wait_ms);
      terminalIn(window_->contentItem())->forceActiveFocus();
      telar::qt::test::keyClick(window_, Qt::Key_B, NativeKeyAdapter::control_modifier);
      telar::qt::test::keyClick(window_, Qt::Key_F);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::paths, runtime_wait_ms);
      client_->paths()->search(QStringLiteral("folder/"));
      QTRY_VERIFY_WITH_TIMEOUT(client_->paths()->state().value(QStringLiteral("count")).toInt() >= 1, runtime_wait_ms);
      auto const* panel = window_->findChild<QQuickItem*>(QStringLiteral("pathPickerPanel"));

      QVERIFY(panel != nullptr);
      auto const* search = panel->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), QStringLiteral("folder/"), runtime_wait_ms);
      QVERIFY(!search->property("formControl").toBool());
      // With TELAR_PATH_PICKER_SHOT set to a file, the window with the search open is saved there.
      if (const auto shot = qEnvironmentVariable("TELAR_PATH_PICKER_SHOT"); !shot.isEmpty()) {
        constexpr int settle_ms = 320;

        // The list the panel draws, not only the session's count.
        QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(panel->findChildren<QQuickItem*>(), [](const QQuickItem* item) {
          return !item->property("listed").toList().isEmpty();
        }),
            runtime_wait_ms);
        QTest::qWait(settle_ms);
        QVERIFY(window_->grabWindow().save(shot));
      }

      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->paths()->state().value(QStringLiteral("root")).toString(), root + QStringLiteral("/folder"), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), QString{}, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->paths()->state().value(QStringLiteral("count")).toInt(), 1, runtime_wait_ms);
      const auto stale = client_->paths()->state().value(QStringLiteral("revision"));

      telar::qt::test::keyClick(window_, Qt::Key_Backtab, Qt::ShiftModifier);
      QTRY_COMPARE_WITH_TIMEOUT(client_->paths()->state().value(QStringLiteral("root")).toString(), root, runtime_wait_ms);
      client_->paths()->activate({{QStringLiteral("revision"), stale}, {QStringLiteral("path"), QStringLiteral("a b'c.txt")}});
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::paths);
      client_->paths()->search(QStringLiteral("a b"));
      QTRY_COMPARE_WITH_TIMEOUT(client_->paths()->state().value(QStringLiteral("count")).toInt(), 1, runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(screenText(firstPane()->screen, ScreenTextLayout::logical).contains(QStringLiteral("'folder/a b'\\''c.txt'")), qPrintable(screenText(firstPane()->screen, ScreenTextLayout::logical)), runtime_wait_ms);
      QCOMPARE(toQString(firstPane()->cwd), root);
      client_->terminals()->input(pane_id, "\x15");
      change_directory(original);
      QTRY_COMPARE_WITH_TIMEOUT(toQString(firstPane()->cwd), original, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void pathPickerQueryLimitPreservesCompleteUtf8() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && !firstPane()->cwd.empty(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::path_picker);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::paths);
      constexpr int path_query_bytes = 64;

      QCOMPARE(client_->paths()->state().value(QStringLiteral("maximumQueryBytes")).toInt(), path_query_bytes);
      auto const* panel = window_->findChild<QQuickItem*>(QStringLiteral("pathPickerPanel"));

      QVERIFY(panel != nullptr);
      auto* search = panel->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      const QString retained(path_query_bytes - 1, QLatin1Char('x'));
      QInputMethodEvent commit;

      commit.setCommitString(retained + QStringLiteral("🧵"));
      QCoreApplication::sendEvent(search, &commit);
      QCOMPARE(search->property("text").toString(), retained);
      QCOMPARE(client_->paths()->state().value(QStringLiteral("editorText")).toString(), retained);
      const auto notices = [this] {
        return std::ranges::find_if(client_->notifications()->center().items(), [](const auto& item) {
          return item.title.view() == "Limit reached" && item.message.view().contains("prompt.path_query_bytes");
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(notices() != client_->notifications()->center().items().end(), runtime_wait_ms);
      const auto identity = notices()->id;

      client_->notifications()->dismiss(client_->notifications()->identity(identity));
      QTRY_VERIFY_WITH_TIMEOUT(client_->notifications()->center().find(identity) == nullptr, runtime_wait_ms);
    }

    [[qt::slot]] void staleTabHitsDoNotCaptureConfiguredWidgets() {
      telar::ds::Option<QPoint> held;
      const auto cleanup = qScopeGuard([this, &held] {
        if (held) {
          sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, *held);
        }

        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        test::waitForSynchronizedFrame(*window_, runtime_wait_ms);
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t=require('telar')
      return {api_version=2,client={
        bars={bottom={left=t.bar.static(t.ui.group({on_click=t.action.open_panel('usage'),t.ui.label('Configured action')})),right=t.bar.tabs()}},
        panels={usage=t.panel({title='Tab-safe action',render=function() return t.ui.text('Widget retains its click') end})},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->dropSurface(WindowDisplay::chromeRatio()).count > 0, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* label = componentItem(QStringLiteral("label"), QStringLiteral("Configured action"));

      QVERIFY(label != nullptr);
      const auto bounds = label->mapRectToScene(label->boundingRect());
      const auto point = bounds.center().toPoint();
      const auto live = client_->tabs()->dropSurface(WindowDisplay::chromeRatio());

      QVERIFY(live.at({point.x() * live.scale, point.y() * live.scale}) == nullptr);
      auto stale = live;

      stale.count = 1;
      stale.create = {};
      stale.targets.atMut(0).bounds = {.x = static_cast<float>(bounds.x() * live.scale), .y = static_cast<float>(bounds.y() * live.scale), .width = static_cast<float>(bounds.width() * live.scale), .height = static_cast<float>(bounds.height() * live.scale)};
      client_->tabs()->present(stale);
      held = point;
      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, point);
      QVERIFY2(!client_->tabs()->capturedTab().hasValue(), "A stale tab hit must not capture a different configured widget");
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, point);
      held.reset();
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Tab-safe action"));
    }

    [[qt::slot]] void tabDragReordersOnlyAfterRelease() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original = QString::number(firstPane()->location.tab_id);
      QStringList created;
      const auto restore = qScopeGuard([&] {
        cleanupGestureTabs(created, original);
      });

      QVERIFY(prepareGestureTabs(created));
      const auto before = tabKeys();
      const auto* source = tabPill(created.front());
      const auto* destination = tabPill(created.back());

      QVERIFY(source != nullptr && destination != nullptr);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::NoButton, source->mapToScene({source->width() / 2, source->height() / 2}).toPoint());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto beginning = source->mapToScene({source->width() / 2, source->height() / 2}).toPoint();
      constexpr qreal trailing_half = 0.75;
      const auto ending = destination->mapToScene({destination->width() * trailing_half, destination->height() / 2}).toPoint();

      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, beginning);
      QCOMPARE(firstPane()->location.tab_id, created.front().toULongLong());
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, ending);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(tabKeys(), before);
      const auto* layout = window_->findChild<QQuickItem*>(QStringLiteral("tabStripLayout"));

      QVERIFY(layout != nullptr && layout->property("dropMarker").toRectF().width() > 0);
      QCOMPARE(layout->property("hoveredTab").toString(), created.back());
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, ending);
      auto expected = before;

      expected.removeOne(created.front());
      expected.insert(expected.indexOf(created.back()) + 1, created.front());
      QVERIFY(test::waitForGuiCondition([&] {
        return tabKeys() == expected;
      },
          runtime_wait_ms));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(layout->property("dropMarker").toRectF(), QRectF{});
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void tabDragEscapeRetiresHeldRelease() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original = QString::number(firstPane()->location.tab_id);
      QStringList created;
      const auto restore = qScopeGuard([&] {
        cleanupGestureTabs(created, original);
      });

      QVERIFY(prepareGestureTabs(created));
      const auto before = tabKeys();
      const auto* source = tabPill(created.front());
      const auto* destination = tabPill(created.back());

      QVERIFY(source != nullptr && destination != nullptr);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto beginning = source->mapToScene({source->width() / 2, source->height() / 2}).toPoint();
      constexpr qreal trailing_half = 0.75;
      const auto ending = destination->mapToScene({destination->width() * trailing_half, destination->height() / 2}).toPoint();

      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, beginning);
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, ending);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* layout = window_->findChild<QQuickItem*>(QStringLiteral("tabStripLayout"));

      QVERIFY(layout != nullptr && layout->property("dropMarker").toRectF().width() > 0);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(layout->property("dropMarker").toRectF(), QRectF{});
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, ending);
      QCOMPARE(tabKeys(), before);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      const auto* animation = window_->findChild<QTimer*>(QStringLiteral("agentStatusAnimation"));

      QVERIFY(animation != nullptr);
      QVERIFY(test::waitForGuiCondition([&] {
        return !layout->property("transitioning").toBool();
      },
          runtime_wait_ms));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      source = tabPill(created.front());
      destination = tabPill(created.back());
      QVERIFY(source != nullptr && destination != nullptr);
      const auto restarted = source->mapToScene({source->width() / 2, source->height() / 2}).toPoint();
      const auto restarted_ending = destination->mapToScene({destination->width() * trailing_half, destination->height() / 2}).toPoint();

      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, restarted);
      const auto captured = client_->tabs()->capturedTab();
      if (captured) {
        QCOMPARE(captured->tab_id, created.front().toULongLong());
      } else {
        QFAIL("The restarted gesture did not capture a tab");
      }

      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, restarted_ending);
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, restarted_ending);
      QVERIFY(test::waitForGuiCondition([&] {
        return tabKeys() != before;
      },
          runtime_wait_ms));
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void tabDragRetiresWhenTheCapturedSourceCloses() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original = QString::number(firstPane()->location.tab_id);
      QStringList created;
      const auto restore = qScopeGuard([&] {
        cleanupGestureTabs(created, original);
      });

      QVERIFY(prepareGestureTabs(created));
      auto expected = tabKeys();
      const auto* source = tabPill(created.front());
      const auto* destination = tabPill(created.back());

      QVERIFY(source != nullptr && destination != nullptr);
      const auto beginning = source->mapToScene({source->width() / 2, source->height() / 2}).toPoint();
      const auto ending = destination->mapToScene({destination->width() / 2, destination->height() / 2}).toPoint();

      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, beginning);
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, ending);
      QVERIFY(client_->tabs()->capturedTab().hasValue());
      client_->commands()->execute(window_actions::Action::close_tab, created.front());
      expected.removeOne(created.front());
      QVERIFY(test::waitForGuiCondition([&] {
        return tabKeys() == expected;
      },
          runtime_wait_ms));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(!client_->tabs()->capturedTab().hasValue());
      const auto* layout = window_->findChild<QQuickItem*>(QStringLiteral("tabStripLayout"));

      QVERIFY(layout != nullptr);
      QCOMPARE(layout->property("dropMarker").toRectF(), QRectF{});
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, ending);
      QCOMPARE(tabKeys(), expected);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void tabDragCancelsWhenViewportChanges() {
      verifyTabDragCancellation(TabDragInterruption::viewport);
    }

    [[qt::slot]] void tabDragCancelsWhenModalOpens() {
      verifyTabDragCancellation(TabDragInterruption::modal);
    }

    [[qt::slot]] void tabDragCancelsWhenTheWindowLosesFocus() {
      verifyTabDragCancellation(TabDragInterruption::focus);
    }

    [[qt::slot]] void hiddenCounterPressRetainsItsSourceThroughRevealAndDrop() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original = QString::number(firstPane()->location.tab_id);
      const auto size = window_->size();
      QStringList created;
      QPoint ending;
      bool held = false;
      const auto restore = qScopeGuard([&] {
        if (held) {
          sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, ending);
        }

        window_->resize(size);
        cleanupGestureTabs(created, original);
      });

      constexpr int fixture_tab_groups = 4;

      for (int group = 0; group < fixture_tab_groups; ++group) {
        QVERIFY(prepareGestureTabs(created));
      }

      window_->resize(window_->minimumWidth(), size.height());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* counter = window_->findChild<QQuickItem*>(QStringLiteral("hiddenTabCounter"));
      const auto* layout = window_->findChild<QQuickItem*>(QStringLiteral("tabStripLayout"));

      QVERIFY(counter != nullptr && layout != nullptr);
      QVERIFY(test::waitForGuiCondition([&] {
        return !layout->property("transitioning").toBool();
      },
          runtime_wait_ms));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QTRY_VERIFY_WITH_TIMEOUT(counter->isVisible() && counter->width() > 0, runtime_wait_ms);
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::NoButton, counter->mapToScene({counter->width() / 2, counter->height() / 2}).toPoint());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto key = layout->property("counter").toMap().value(QStringLiteral("key")).toString();
      const auto* destination = tabPill(created.back());

      QVERIFY(destination != nullptr);
      constexpr qreal trailing_half = 0.75;

      ending = destination->mapToScene({destination->width() * trailing_half, destination->height() / 2}).toPoint();
      const QRectF viewport{0, 0, static_cast<qreal>(window_->width()), static_cast<qreal>(window_->height())};

      QVERIFY(viewport.contains(ending));
      const auto beginning = counter->mapToScene({counter->width() / 2, counter->height() / 2}).toPoint();
      const auto before = tabKeys();

      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, beginning);
      held = true;
      const auto captured = client_->tabs()->capturedTab();
      if (captured) {
        QCOMPARE(captured->tab_id, key.toULongLong());
      } else {
        QFAIL("The delivered hidden counter did not capture its tab");
      }

      QCOMPARE(firstPane()->location.tab_id, key.toULongLong());
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, ending);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(tabKeys(), before);
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, ending);
      held = false;
      auto expected = before;

      expected.removeOne(key);
      expected.insert(expected.indexOf(created.back()) + 1, key);
      QVERIFY(test::waitForGuiCondition([&] {
        return tabKeys() == expected;
      },
          runtime_wait_ms));
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void paletteActionsUseOriginalLabelsAndReorderExistingTabs() {
      const auto commands = client_->commands()->list();

      QCOMPARE(commands.size(), qsizetype{49});
      QCOMPARE(commands.front().toMap().value(QStringLiteral("label")).toString(), QStringLiteral("Split right"));
      const QStringList tail{QStringLiteral("Copy process command"), QStringLiteral("Go to process pane"), QStringLiteral("Review process stack"), QStringLiteral("Review process open files"), QStringLiteral("Review process logs")};

      for (qsizetype index = 0; index < tail.size(); ++index) {
        QCOMPARE(commands[commands.size() - tail.size() + index].toMap().value(QStringLiteral("label")).toString(), tail[index]);
      }

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original_pane = firstPane()->id;
      const auto original_tab = firstPane()->location.tab_id;
      const auto original_count = client_->tabs()->rows()->rowCount();

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_count + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_pane, runtime_wait_ms);
      const auto destination_tab = firstPane()->location.tab_id;
      auto restore = qScopeGuard([this, original_tab, destination_tab] {
        client_->commands()->execute(window_actions::Action::cancel);
        client_->commands()->execute(window_actions::Action::close_tab, QString::number(destination_tab));
        client_->commands()->execute(window_actions::Action::select_tab, QString::number(original_tab));
      });

      const auto run = [this](const QString& label) {
        client_->commands()->execute(window_actions::Action::palette);
        client_->palette()->search(QLatin1Char('>') + label);
        const auto state = client_->palette()->state();

        client_->palette()->activate({{QStringLiteral("key"), state.value(QStringLiteral("selectedKey"))}, {QStringLiteral("revision"), state.value(QStringLiteral("revision"))}});
      };

      const auto tab_keys = [this] {
        QList<QString> keys;

        for (int index = 0; index < client_->tabs()->rows()->rowCount(); ++index) {
          keys.append(client_->tabs()->rows()->data(client_->tabs()->rows()->index(index, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString());
        }

        return keys;
      };

      const auto original_order = tab_keys();
      const auto destination_index = original_order.indexOf(QString::number(destination_tab));

      QVERIFY(destination_index > 0);
      const auto previous_tab = original_order[destination_index - 1].toULongLong();

      run(QStringLiteral("Previous tab"));
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->location.tab_id == previous_tab, runtime_wait_ms);
      run(QStringLiteral("Next tab"));
      QTRY_COMPARE_WITH_TIMEOUT(firstPane()->location.tab_id, destination_tab, runtime_wait_ms);
      auto moved_order = original_order;

      moved_order.swapItemsAt(destination_index, destination_index - 1);
      run(QStringLiteral("Move tab left"));
      QTRY_COMPARE_WITH_TIMEOUT(tab_keys(), moved_order, runtime_wait_ms);
      run(QStringLiteral("Move tab right"));
      QTRY_COMPARE_WITH_TIMEOUT(tab_keys(), original_order, runtime_wait_ms);
      QCOMPARE(client_->tabs()->rows()->rowCount(), original_count + 1);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QCOMPARE(client_->status()->error(), QString{});
      client_->commands()->execute(window_actions::Action::close_tab, QString::number(destination_tab));
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_count, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::select_tab, QString::number(original_tab));
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == original_pane, runtime_wait_ms);
      restore.dismiss();
    }

    [[qt::slot]] void machinePickerKeyboardRenamesAndRemovesSavedRows() {
      const auto path = directory_.filePath(QStringLiteral("machines.json"));
      QFile profiles{path};

      QVERIFY(profiles.open(QIODevice::WriteOnly));
      const QByteArray source{R"({"version":1,"machines":[{"id":"m-000000000001","label":"Offline","destination":"offline@fixture","enabled":false}]})"};

      QCOMPARE(profiles.write(source), source.size());
      QVERIFY(profiles.setPermissions(QFile::ReadOwner | QFile::WriteOwner));
      profiles.close();
      const auto cleanup = qScopeGuard([this, path] {
        client_->commands()->execute(window_actions::Action::cancel);
        static_cast<void>(QFile::remove(path));
      });

      client_->roster()->openProfiles(path);
      client_->commands()->execute(window_actions::Action::machine_picker);
      client_->palette()->search(QStringLiteral(":Offline"));
      QTRY_COMPARE_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("count")).toInt(), 2, runtime_wait_ms);
      auto* search = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_R, Qt::KeyboardModifiers{ApplicationController::superModifier()});
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      telar::qt::test::keyClick(window_, Qt::Key_R, Qt::KeyboardModifiers{ApplicationController::controlModifier()});
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::machine, runtime_wait_ms);
      search = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));
      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QCOMPARE(search->text(), QStringLiteral("Offline"));
      search->selectAll();
      QInputMethodEvent commit;

      commit.setCommitString(QStringLiteral("Renamed"));
      QCoreApplication::sendEvent(search, &commit);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT((client_->dialogs()->kind() == telar::gui::qt::ApplicationController::Dialog::none), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::machine_picker);
      client_->palette()->search(QStringLiteral(":Renamed"));
      QTRY_COMPARE_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("count")).toInt(), 2, runtime_wait_ms);
      search = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));
      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_D, Qt::KeyboardModifiers{ApplicationController::controlModifier()});
      QTRY_COMPARE_WITH_TIMEOUT(client_->palette()->state().value(QStringLiteral("count")).toInt(), 1, runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
    }

    // The wizard pairs a machine, sets it up and signs its agents in through the telar it runs,
    // here a stand-in that answers as `machine add` and `machine setup --events` do. With
    // TELAR_GUI_TEST_WIZARD_SCREENSHOTS naming a directory, it saves the window at each step.
    [[qt::slot]] void machineWizardPairsSetsUpAndSignsIn() {
      const QTemporaryDir stand_in;

      QVERIFY(stand_in.isValid());
      const auto program = stand_in.filePath(QStringLiteral("telar"));
      QFile script{program};

      QVERIFY(script.open(QIODevice::WriteOnly));
      QFile fixture{QStringLiteral(":/telar/machine-wizard/telar")};

      QVERIFY(fixture.open(QIODevice::ReadOnly));
      script.write(fixture.readAll());
      script.close();
      QVERIFY(script.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner));
      auto* wizard = client_->machineWizard();

      wizard->setProgram(program);
      const auto cleanup = qScopeGuard([this, wizard] {
        client_->commands()->execute(window_actions::Action::cancel);
        wizard->setProgram(QString{});
      });
      const auto shots = qEnvironmentVariable("TELAR_GUI_TEST_WIZARD_SCREENSHOTS");
      const auto shoot = [this, &shots](const char* name) {
        if (shots.isEmpty()) {
          return true;
        }

        // The dialog rises into place as it opens; the picture is of it at rest.
        QTest::qWait(600);
        return test::waitForSynchronizedFrame(*window_, runtime_wait_ms) && window_->grabWindow().save(QDir{shots}.filePath(QString::fromLatin1(name) + QStringLiteral(".png")), "PNG");
      };
      const auto state = [wizard](const char* key) {
        return wizard->state().value(QString::fromLatin1(key));
      };
      const auto key = QStringLiteral("6fae526f0c3b9d1e84a27f5b6c0d9e1f2a3b4c5d6e7f8091a2b3c4d5e6f7a9af");

      client_->commands()->execute(window_actions::Action::add_machine);
      QCOMPARE(client_->dialogs()->kind(), ApplicationController::Dialog::machine_wizard);
      QTRY_VERIFY_WITH_TIMEOUT(window_->findChild<QQuickItem*>(QStringLiteral("machineWizard")) != nullptr, runtime_wait_ms);
      QVERIFY(!state("canContinue").toBool());
      QVERIFY(shoot("01-pair"));

      // An address whose gateway does not answer: the wizard says so and keeps the name.
      wizard->setField(QStringLiteral("address"), QStringLiteral("telar://unreachable.example:8352#") + key + QStringLiteral(".1a30130599b22d1637980d5f11e4a982"));
      QCOMPARE(state("label").toString(), QStringLiteral("unreachable.example"));
      wizard->next();
      QTRY_VERIFY_WITH_TIMEOUT(!state("running").toBool() && state("failure").toString().contains(QStringLiteral("does not answer")), runtime_wait_ms);
      QVERIFY(!state("paired").toBool());
      QVERIFY(shoot("02-pair-failed"));

      // The help starts from the address that failed, and prints the command for a new one.
      wizard->openHelper(true);
      QVERIFY(state("helper").toBool());
      QCOMPARE(state("reachAs").toString(), QStringLiteral("unreachable.example"));
      wizard->setField(QStringLiteral("reach"), QStringLiteral("forward"));
      wizard->setField(QStringLiteral("reachAs"), QStringLiteral("203.0.113.7"));
      wizard->setField(QStringLiteral("dialPort"), QStringLiteral("9000"));
      QCOMPARE(state("command").toString(), QStringLiteral("curl -fsSL https://github.com/adriangs1996/telar/releases/latest/download/install.sh | sh -s -- --headless --serve --host 203.0.113.7 --port 9000"));
      QVERIFY(shoot("03-prepare-the-machine"));
      wizard->next();
      QVERIFY(!state("helper").toBool());
      QCOMPARE(state("address").toString(), QString{});

      // The address the machine printed pairs and saves it.
      wizard->setField(QStringLiteral("address"), QStringLiteral("telar://box.example:8352#") + key + QStringLiteral(".9c41e07d2b5a8f3e6d1c0b9a8f7e6d5c"));
      wizard->setField(QStringLiteral("label"), QStringLiteral("box"));
      QVERIFY(state("canContinue").toBool());
      QVERIFY(shoot("04-pair-address"));
      wizard->next();
      QTRY_VERIFY_WITH_TIMEOUT(state("paired").toBool(), runtime_wait_ms);
      QVERIFY(shoot("05-paired"));
      wizard->next();
      QCOMPARE(state("step").toInt(), static_cast<int>(MachineWizardController::Step::telar));
      QCOMPARE(state("source").toString(), QStringLiteral("release"));
      QVERIFY(shoot("06-telar"));
      wizard->next();
      QCOMPARE(state("step").toInt(), static_cast<int>(MachineWizardController::Step::agents));
      QVERIFY(shoot("07-agents"));

      // Setup asks before it stops a runtime of another build, and goes on once it may.
      wizard->next();
      QTRY_VERIFY_WITH_TIMEOUT(state("question").toMap().value(QStringLiteral("kind")).toString() == QStringLiteral("stop_runtime"), runtime_wait_ms);
      QVERIFY(shoot("08-apply-question"));
      wizard->answer(QStringLiteral("true"));
      QTRY_VERIFY_WITH_TIMEOUT(state("applied").toBool(), runtime_wait_ms);
      QVERIFY(shoot("09-applied"));

      // Signing in shows the agent's page and takes the code it gives.
      wizard->next();
      QTRY_VERIFY_WITH_TIMEOUT(state("question").toMap().value(QStringLiteral("kind")).toString() == QStringLiteral("login_code"), runtime_wait_ms);
      QCOMPARE(state("logins").toList().size(), 1);
      QVERIFY(shoot("10-sign-in"));
      wizard->answer(QStringLiteral("fixture-code"));
      QTRY_VERIFY_WITH_TIMEOUT(state("signedIn").toBool() && !state("running").toBool(), runtime_wait_ms);
      wizard->next();
      QCOMPARE(state("step").toInt(), static_cast<int>(MachineWizardController::Step::ready));
      QCOMPARE(state("telarPath").toString(), QStringLiteral("/home/dev/.local/share/telar/versions/0.0.1/telar"));
      QVERIFY(shoot("11-ready"));
      wizard->next();
      QTRY_VERIFY_WITH_TIMEOUT(client_->dialogs()->kind() == ApplicationController::Dialog::none, runtime_wait_ms);
    }

    // The wizard's address field takes the window's focus, keeps a composition until it is
    // committed, and passes what is committed to the wizard.
    [[qt::slot]] void machineWizardKeepsComposition() {
      client_->commands()->execute(window_actions::Action::add_machine);
      const auto cleanup = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      auto* search = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QInputMethodEvent preedit{QStringLiteral("中"), {{QInputMethodEvent::Cursor, 1, 1, {}}}};

      QCoreApplication::sendEvent(search, &preedit);
      QTRY_VERIFY_WITH_TIMEOUT(search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->machineWizard()->state().value(QStringLiteral("address")).toString(), QString{});
      QInputMethodEvent commit;

      commit.setCommitString(QStringLiteral("telar://box.example:8352"));
      QCoreApplication::sendEvent(search, &commit);
      QTRY_VERIFY_WITH_TIMEOUT(!search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->machineWizard()->state().value(QStringLiteral("address")).toString(), QStringLiteral("telar://box.example:8352"));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::machine_wizard);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(client_->dialogs()->kind() == telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
    }

    [[qt::slot]] void paletteCompositionAndUtf8LimitsKeepTheEditorOwned() {
      client_->commands()->execute(window_actions::Action::goto_picker);
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QInputMethodEvent preedit{QStringLiteral("中"), {{QInputMethodEvent::Cursor, 1, 1, {}}}};

      QCoreApplication::sendEvent(search, &preedit);
      QTRY_VERIFY_WITH_TIMEOUT(search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QTRY_VERIFY_WITH_TIMEOUT(!search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      const auto maximum = client_->palette()->state().value(QStringLiteral("maximumQueryBytes")).toInt();
      const QString retained(maximum - 1, QLatin1Char('x'));

      QVERIFY(QMetaObject::invokeMethod(search, "selectAll"));
      QInputMethodEvent commit;

      commit.setCommitString(retained + QStringLiteral("🧵"));
      QCoreApplication::sendEvent(search, &commit);
      QCOMPARE(search->property("text").toString(), retained);
      QCOMPARE(client_->palette()->state().value(QStringLiteral("editorText")).toString(), retained);
      const auto find_notice = [this] {
        return std::ranges::find_if(client_->notifications()->center().items(), [](const auto& notice) {
          return notice.title.view() == "Limit reached" && notice.message.view().find("prompt.field_bytes") != std::string_view::npos;
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(find_notice() != client_->notifications()->center().items().end(), runtime_wait_ms);
      const auto identity = find_notice()->id;

      client_->notifications()->dismiss(client_->notifications()->identity(identity));
      QTRY_VERIFY_WITH_TIMEOUT(client_->notifications()->center().find(identity) == nullptr, runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void dialogsAndHistory() {
      client_->commands()->execute(window_actions::Action::palette);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QTest::qWait(frame_settle_ms);
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      client_->commands()->execute(window_actions::Action::history);
      QTRY_VERIFY_WITH_TIMEOUT(client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyKeyboardSubmission() {
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      client_->commands()->execute(window_actions::Action::history);
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required history search fixture is missing");
      }

      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      search->forceActiveFocus();
      QKeyEvent paste{QEvent::KeyPress, Qt::Key_Return, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &paste);
      QTRY_COMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QTRY_VERIFY2_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo GUI_HISTORY_FIXTURE")), qPrintable(QStringLiteral("columns=%1 contents=%2").arg(pane->screen.columns()).arg(screenText(pane->screen))), runtime_wait_ms);
      client_->terminals()->input(pane->id, "\x15");

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      search->forceActiveFocus();
      QKeyEvent run{QEvent::KeyPress, Qt::Key_Return, Qt::ShiftModifier};

      QCoreApplication::sendEvent(search, &run);
      QTRY_COMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      const auto has_output = [&] {
        const auto lines = screenText(pane->screen).split(QLatin1Char('\n'));

        return std::ranges::any_of(lines, [](const auto& line) {
          return line.trimmed() == QLatin1StringView("GUI_HISTORY_FIXTURE");
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(has_output(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyPointerSelectionNeverSubmits() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo GUI_HISTORY_POINTER_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo GUI_HISTORY_POINTER_SECOND"},
      };

      importHistory(entries, "gui-history-pointer");
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_POINTER"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      if (!window_->isActive()) {
        test::activateWindow(*window_);
      }

      QQuickItem* older = nullptr;
      const auto locate = [&] {
        for (auto* row : test::visualItems(*window_->contentItem(), QStringLiteral("historyResult"))) {
          if (row->property("index").toInt() == 1) {
            older = row;
            return true;
          }
        }

        return false;
      };

      QTRY_VERIFY_WITH_TIMEOUT(locate(), runtime_wait_ms);
      if (older == nullptr) {
        QFAIL("Required older history row is missing");
      }

      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      test::FramePacing::presentSwapped(*client_);
      const auto position = older->mapToScene(QPointF{older->width() / 2, older->height() / 2}).toPoint();

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, position);
      QTRY_COMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      QVERIFY(client_->history()->state().value(QStringLiteral("canSubmit")).toBool());
      telar::qt::test::mouseDClick(window_, Qt::LeftButton, Qt::NoModifier, position);
      QTest::qWait(frame_settle_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      QQuickItem* copy = nullptr;
      const auto locate_copy = [&] {
        for (auto* hint : test::visualItems(*older, QStringLiteral("historyHint"))) {
          if (hint->isVisible() && hint->property("label").toMap().value(QStringLiteral("action")).toString() == QStringLiteral("copy")) {
            copy = hint;

            return true;
          }
        }

        return false;
      };

      QTRY_VERIFY_WITH_TIMEOUT(locate_copy(), runtime_wait_ms);
      auto* clipboard = QGuiApplication::clipboard();
      auto saved_clipboard = test::copyClipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved_clipboard)] mutable {
        clipboard->setMimeData(saved.release());
      });

      QTRY_VERIFY_WITH_TIMEOUT(test::HistoryPresentation::actionCenter(*client_, application::history::HistoryCardAction::copy).hasValue(), runtime_wait_ms);
      const auto copy_position = test::HistoryPresentation::actionCenter(*client_, application::history::HistoryCardAction::copy);

      QVERIFY(copy_position.hasValue());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, copy_position->toPoint());
      QCOMPARE(clipboard->text(), QStringLiteral("echo GUI_HISTORY_POINTER_FIRST"));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
    }

    [[qt::slot]] void historyCardActionsSurviveSelectionChanges() {
      importRetainedHistory();
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RETAINED"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      test::activateWindow(*window_);

      QTRY_VERIFY_WITH_TIMEOUT(selectedHistoryCopy() != nullptr, runtime_wait_ms);
      QPointer<QQuickItem> previous = selectedHistoryCopy();

      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* clipboard = QGuiApplication::clipboard();
      auto saved = test::copyClipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved)] mutable {
        clipboard->setMimeData(saved.release());
      });

      const auto sentinel = QStringLiteral("GUI_HISTORY_RETAINED_UNCHANGED");

      clipboard->setText(sentinel);
      HeldCardPress press{.position = previous->mapToScene(QPointF{previous->width() / 2, previous->height() / 2}).toPoint(), .held = true};
      const auto release = qScopeGuard([&] {
        if (press.held) {
          telar::qt::test::mouseRelease(window_, press.button, Qt::NoModifier, press.position);
        }
      });

      const test::HistoryCardWaitTrace trace{*window_};

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, press.position);
      client_->history()->select(1);
      QTRY_COMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      QTRY_VERIFY_WITH_TIMEOUT(previous.isNull(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(selectedHistoryCopy() != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      test::FramePacing::presentSwapped(*client_);
      const auto* current = selectedHistoryCopy();

      press.position = current->mapToScene(QPointF{current->width() / 2, current->height() / 2}).toPoint();
      telar::qt::test::mouseMove(window_, press.position);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, press.position);
      press.held = false;
      // The zero-open frame retires card targets and consumes this old release.
      QCOMPARE(clipboard->text(), sentinel);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, press.position);
      QCOMPARE(clipboard->text(), QStringLiteral("echo GUI_HISTORY_RETAINED_ONE"));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      previous = selectedHistoryCopy();
      clipboard->setText(sentinel);
      press.position = previous->mapToScene(QPointF{previous->width() / 2, previous->height() / 2}).toPoint();
      press.held = true;
      telar::qt::test::mousePress(window_, press.button, Qt::NoModifier, press.position);
      client_->commands()->execute(window_actions::Action::cancel);
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RETAINED"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(previous.isNull(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(selectedHistoryCopy() != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      current = selectedHistoryCopy();
      press.position = current->mapToScene(QPointF{current->width() / 2, current->height() / 2}).toPoint();
      telar::qt::test::mouseMove(window_, press.position);
      telar::qt::test::mouseRelease(window_, press.button, Qt::NoModifier, press.position);
      press.held = false;
      QCOMPARE(clipboard->text(), sentinel);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      for (const auto button : {Qt::MiddleButton, Qt::RightButton}) {
        verifyHeldCopyOutlivesSelection(press, button, sentinel);
        QVERIFY(!QTest::currentTestFailed());
      }

      verifyHeldCopyOutlivesHiddenWindow(press, sentinel);
    }

    [[nodiscard]] QQuickItem* selectedHistoryCopy() const {
      return historyCardHint(*window_, client_->history()->state().value(QStringLiteral("selection")).toInt(), QStringLiteral("copy"));
    }

    // A button held over the selected card's copy action while the selection moves releases
    // over the new card without copying.
    void verifyHeldCopyOutlivesSelection(HeldCardPress& press, Qt::MouseButton button, const QString& sentinel) {
      const QPointer<QQuickItem> previous = selectedHistoryCopy();

      press.position = previous->mapToScene(QPointF{previous->width() / 2, previous->height() / 2}).toPoint();
      press.button = button;
      press.held = true;
      telar::qt::test::mousePress(window_, press.button, Qt::NoModifier, press.position);
      const auto next = 1 - client_->history()->state().value(QStringLiteral("selection")).toInt();

      client_->history()->select(next);
      QTRY_COMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), next);
      QTRY_VERIFY_WITH_TIMEOUT(previous.isNull(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(selectedHistoryCopy() != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* current = selectedHistoryCopy();

      press.position = current->mapToScene(QPointF{current->width() / 2, current->height() / 2}).toPoint();
      telar::qt::test::mouseMove(window_, press.position);
      telar::qt::test::mouseRelease(window_, press.button, Qt::NoModifier, press.position);
      press.held = false;
      QCOMPARE(QGuiApplication::clipboard()->text(), sentinel);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
    }

    // A left button held over the copy action while the window hides and returns releases
    // without copying.
    void verifyHeldCopyOutlivesHiddenWindow(HeldCardPress& press, const QString& sentinel) {
      const auto* previous = selectedHistoryCopy();

      press.button = Qt::LeftButton;
      press.position = previous->mapToScene(QPointF{previous->width() / 2, previous->height() / 2}).toPoint();
      press.held = true;
      telar::qt::test::mousePress(window_, press.button, Qt::NoModifier, press.position);
      test::hideWindow(*window_);
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isActive(), runtime_wait_ms);
      window_->show();
      test::activateWindow(*window_);
      QTRY_VERIFY_WITH_TIMEOUT(window_->isActive(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* current = selectedHistoryCopy();
      if (current == nullptr) {
        QFAIL("Required selected history copy action is missing");
      }

      press.position = current->mapToScene(QPointF{current->width() / 2, current->height() / 2}).toPoint();
      telar::qt::test::mouseRelease(window_, press.button, Qt::NoModifier, press.position);
      press.held = false;
      QCOMPARE(QGuiApplication::clipboard()->text(), sentinel);
    }

    [[qt::slot]] void historySelectionLeavesTheWorkbenchProjectionsAlone() {
      importRetainedHistory();
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RETAINED"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      const auto workspaces = client_->workspaces()->rebuilds();
      const auto tabs = client_->tabs()->rebuilds();
      const auto panes = client_->panes()->rebuilds();
      const auto activity = client_->activity()->rebuilds();
      const auto palette = client_->palette()->rebuilds();
      // The window refreshes, but no property of it moves, so QML reads none of them again.
      const QSignalSpy refreshes{client_->terminals(), &TerminalController::refreshed};
      const QSignalSpy title{client_->status(), &WindowStatus::titleChanged};
      const QSignalSpy diagnostic{client_->status(), &WindowStatus::diagnosticChanged};
      const QSignalSpy copy_mode{client_->copy(), &CopyController::activeChanged};
      const QSignalSpy attachments{client_->attachments(), &AttachmentsController::geometryChanged};
      const QSignalSpy element_bars{client_->components(), &ComponentsController::elementBarsChanged};

      // Each selection commits and flushes before it returns; no runtime message runs in between.
      for (const auto row : {1, 0, 1}) {
        client_->history()->select(row);
        QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), row);
      }

      QCOMPARE(client_->workspaces()->rebuilds(), workspaces);
      QCOMPARE(client_->tabs()->rebuilds(), tabs);
      QCOMPARE(client_->panes()->rebuilds(), panes);
      QCOMPARE(client_->activity()->rebuilds(), activity);
      QCOMPARE(client_->palette()->rebuilds(), palette);
      QCOMPARE(refreshes.count(), 3);
      QCOMPARE(title.count(), 0);
      QCOMPARE(diagnostic.count(), 0);
      QCOMPARE(copy_mode.count(), 0);
      QCOMPARE(attachments.count(), 0);
      QCOMPARE(element_bars.count(), 0);
    }

    [[qt::slot]] void historyCardPressCannotFollowAReplacedRecord() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo GUI_REUSE_PRESS_A_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo GUI_REUSE_PRESS_A_SECOND"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(102), .command = "echo GUI_REUSE_PRESS_B_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(103), .command = "echo GUI_REUSE_PRESS_B_SECOND"},
      };

      importHistory(entries, "gui-reuse-press");
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_REUSE_PRESS_A_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      const auto selected_copy = [this] {
        return historyCardHint(*window_, 0, QStringLiteral("copy"));
      };

      test::activateWindow(*window_);
      QTRY_VERIFY_WITH_TIMEOUT(selected_copy() != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto rows = test::visualItems(*window_->contentItem(), QStringLiteral("historyResult"));

      QVERIFY(!rows.isEmpty());
      const QPointer<QQuickItem> retained{rows.front()};
      auto* clipboard = QGuiApplication::clipboard();
      auto saved = test::copyClipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved)] mutable {
        clipboard->setMimeData(saved.release());
      });

      const auto sentinel = QStringLiteral("GUI_REUSE_PRESS_UNCHANGED");

      clipboard->setText(sentinel);
      const auto* copy = selected_copy();
      auto position = copy->mapToScene(QPointF{copy->width() / 2, copy->height() / 2}).toPoint();
      bool held = true;
      const auto release = qScopeGuard([&] {
        if (held) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, position);
        }
      });

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, position);
      client_->history()->search(QStringLiteral("GUI_REUSE_PRESS_B_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(selected_copy() != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(!retained.isNull());
      copy = selected_copy();
      position = copy->mapToScene(QPointF{copy->width() / 2, copy->height() / 2}).toPoint();
      telar::qt::test::mouseMove(window_, position);
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, position);
      held = false;
      QCOMPARE(clipboard->text(), sentinel);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, position);
      QCOMPARE(clipboard->text(), QStringLiteral("echo GUI_REUSE_PRESS_B_SECOND"));

      clipboard->setText(sentinel);
      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, position);
      client_->history()->select(1);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      // Release before another frame can present the changed selection.
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, position);
      QCOMPARE(clipboard->text(), sentinel);
    }

    [[qt::slot]] void historySelectionProgressesInEventLoops() {
      const bool native_loop = !qEnvironmentVariableIsSet("TELAR_GUI_TEST_MANUAL_EVENT_LOOP_CONTROL");

      importRetainedHistory();
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RETAINED"));
      QVERIFY(test::waitForGuiCondition([this] {
        return !client_->history()->loading() && client_->history()->rows()->rowCount() == 2;
      },
          runtime_wait_ms));
      const auto selected_copy = [this] {
        return historyCardHint(*window_, client_->history()->state().value(QStringLiteral("selection")).toInt(), QStringLiteral("copy"));
      };

      test::activateWindow(*window_);
      QVERIFY(test::waitForGuiCondition([&] {
        return selected_copy() != nullptr;
      },
          runtime_wait_ms));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* clipboard = QGuiApplication::clipboard();
      auto saved = test::copyClipboard();
      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved)] mutable {
        clipboard->setMimeData(saved.release());
      });

      const auto sentinel = QStringLiteral("GUI_HISTORY_NATIVE_LOOP_UNCHANGED");

      clipboard->setText(sentinel);
      const test::HistoryCardWaitTrace trace{*window_};

      for (const auto button : {Qt::LeftButton, Qt::MiddleButton, Qt::RightButton}) {
        const QPointer<QQuickItem> previous = selected_copy();

        QVERIFY(!previous.isNull());
        auto position = previous->mapToScene(QPointF{previous->width() / 2, previous->height() / 2}).toPoint();
        bool held = true;
        const auto release = qScopeGuard([&] {
          if (held) {
            telar::qt::test::mouseRelease(window_, button, Qt::NoModifier, position);
          }
        });

        telar::qt::test::mousePress(window_, button, Qt::NoModifier, position);
        const auto next = 1 - client_->history()->state().value(QStringLiteral("selection")).toInt();
        const auto started = system::AwakeClock::nowNanoseconds();

        client_->history()->select(next);
        const auto ready = [&] {
          return previous.isNull() && selected_copy() != nullptr;
        };

        if (native_loop) {
          QVERIFY(test::waitForGuiCondition(ready, runtime_wait_ms));
        } else {
          QTRY_VERIFY_WITH_TIMEOUT(ready(), runtime_wait_ms);
        }

        qInfo() << "History selection progress: native loop" << native_loop << "button" << button << "elapsed ns" << system::AwakeClock::nowNanoseconds() - started;
        QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), next);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        const auto* current = selected_copy();

        QVERIFY(current != nullptr);
        position = current->mapToScene(QPointF{current->width() / 2, current->height() / 2}).toPoint();
        telar::qt::test::mouseMove(window_, position);
        telar::qt::test::mouseRelease(window_, button, Qt::NoModifier, position);
        held = false;
        QCOMPARE(clipboard->text(), sentinel);
        QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      }
    }

    [[qt::slot]] void historyFooterHintsUseCurrentActions() {
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      auto* footer = window_->findChild<QQuickItem*>(QStringLiteral("historyFooter"));

      QVERIFY(footer != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(!test::visualItems(*footer, QStringLiteral("historyHint")).isEmpty(), runtime_wait_ms);
      const auto click = [&](const QString& action) {
        const auto hints = test::visualItems(*footer, QStringLiteral("historyHint"));
        const auto found = std::ranges::find_if(hints, [&](const auto* hint) {
          return hint->isVisible() && hint->property("label").toMap().value(QStringLiteral("action")).toString() == action;
        });
        if (found == hints.end()) {
          return false;
        }

        const auto* hint = *found;

        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, hint->mapToScene(QPointF{hint->width() / 2, hint->height() / 2}).toPoint());

        return true;
      };

      if (!window_->isActive()) {
        test::activateWindow(*window_);
      }

      QVERIFY(click(QStringLiteral("inspect")));
      QTRY_VERIFY_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("inspecting")).toBool(), runtime_wait_ms);
      constexpr int inspect_hints = 4;

      QCOMPARE(footer->property("hints").toList().size(), inspect_hints);
      QVERIFY(click(QStringLiteral("inspect")));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->state().value(QStringLiteral("inspecting")).toBool(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      test::FramePacing::presentSwapped(*client_);
      QVERIFY(!client_->history()->state().value(QStringLiteral("enterRuns")).toBool());
      QVERIFY(click(QStringLiteral("submit")));
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo GUI_HISTORY_FIXTURE")), runtime_wait_ms);
    }

    [[qt::slot]] void historyFooterRequiresDeliveredChoices() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo GUI_HISTORY_DELIVERY_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo GUI_HISTORY_DELIVERY_SECOND"},
      };

      importHistory(entries, "gui-history-delivery");
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        client_->setWindow(*window_);
        QVERIFY(test::showWindow(*window_, runtime_wait_ms));
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_DELIVERY"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      window_->hide();
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed(), runtime_wait_ms);
      test::FramePacing::presentSwapped(*client_);
      window_->beforeSynchronizing();
      window_->frameSwapped();
      test::FramePacing::presentSwapped(*client_);
      auto* footer = window_->findChild<QQuickItem*>(QStringLiteral("historyFooter"));

      QVERIFY(footer != nullptr);
      const auto activate = [&](const QString& action) {
        const auto revision = client_->history()->state().value(QStringLiteral("revision")).toString();

        return QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, action), Q_ARG(QString, revision));
      };

      client_->history()->select(1);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      for (const auto& action : {QStringLiteral("submit"), QStringLiteral("alternate")}) {
        QVERIFY(activate(action));
        QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      }

      window_->beforeSynchronizing();
      QVERIFY(activate(QStringLiteral("submit")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      window_->frameSwapped();
      QVERIFY(activate(QStringLiteral("submit")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      test::FramePacing::presentSwapped(*client_);
      client_->history()->search(QStringLiteral("GUI_HISTORY_DELIVERY_FIRST"));
      QVERIFY(activate(QStringLiteral("alternate")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      QVERIFY(activate(QStringLiteral("submit")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      window_->beforeSynchronizing();
      window_->frameSwapped();
      client_->commands()->execute(window_actions::Action::cancel);
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_DELIVERY_FIRST"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      QVERIFY(activate(QStringLiteral("submit")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      window_->beforeSynchronizing();
      window_->frameSwapped();
      test::FramePacing::presentSwapped(*client_);
      QQuickWindow replacement;

      client_->setWindow(replacement);
      client_->setWindow(*window_);
      QVERIFY(activate(QStringLiteral("submit")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      window_->beforeSynchronizing();
      window_->frameSwapped();
      test::FramePacing::presentSwapped(*client_);
      for (const auto& revision : {QString{}, QStringLiteral("not-a-revision"), QStringLiteral("18446744073709551616")}) {
        QVERIFY(QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, QStringLiteral("submit")), Q_ARG(QString, revision)));
        QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      }

      QCOMPARE(client_->history()->state().value(QStringLiteral("error")).toString(), QString{});
      QVERIFY(activate(QStringLiteral("submit")));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo GUI_HISTORY_DELIVERY_FIRST")), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyRowsRequireTheDeliveredContentRevision() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo GUI_ROW_PRESENTATION_A_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo GUI_ROW_PRESENTATION_A_SECOND"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(102), .command = "echo GUI_ROW_PRESENTATION_B_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(103), .command = "echo GUI_ROW_PRESENTATION_B_SECOND"},
      };

      importHistory(entries, "gui-row-presentation");
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        client_->setWindow(*window_);
        QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_ROW_PRESENTATION_A_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      auto* results = window_->findChild<QQuickItem*>(QStringLiteral("historyResults"));

      QVERIFY(results != nullptr);
      QVERIFY(QMetaObject::invokeMethod(results, "forceLayout"));
      QTRY_COMPARE(test::visualItems(*window_->contentItem(), QStringLiteral("historyResult")).size(), 2);
      window_->hide();
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed(), runtime_wait_ms);
      test::FramePacing::presentSwapped(*client_);
      QQuickWindow replacement;

      client_->setWindow(replacement);
      client_->setWindow(*window_);
      const auto activate = [&](int index, const QString& revision) {
        for (const auto* result : test::visualItems(*window_->contentItem(), QStringLiteral("historyResult"))) {
          if (result->property("index").toInt() != index) {
            continue;
          }

          auto* row = result->findChild<QQuickItem*>(QStringLiteral("historyRow"));

          return row != nullptr && QMetaObject::invokeMethod(row, "activated", Q_ARG(QString, revision));
        }

        return false;
      };

      const auto original_revision = client_->history()->state().value(QStringLiteral("revision")).toString();

      QVERIFY(activate(1, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      window_->beforeSynchronizing();
      QVERIFY(activate(1, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      window_->frameSwapped();
      QVERIFY(activate(1, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      test::FramePacing::presentSwapped(*client_);
      client_->history()->selectPresented(-1, original_revision);
      client_->history()->selectPresented(client_->history()->rows()->rowCount(), original_revision);
      QVERIFY(activate(1, QStringLiteral("not-a-revision")));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(activate(1, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      QVERIFY(activate(0, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      client_->history()->search(QStringLiteral("GUI_ROW_PRESENTATION_B_"));
      QVERIFY(activate(1, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QCOMPARE(client_->history()->rows()->rowCount(), 2);
      // Row retirement restores the QML model through a queued call.
      QTRY_COMPARE(results->property("count").toInt(), 2);
      QVERIFY(QMetaObject::invokeMethod(results, "forceLayout"));
      QTRY_COMPARE(test::visualItems(*window_->contentItem(), QStringLiteral("historyResult")).size(), 2);
      const auto current_revision = client_->history()->state().value(QStringLiteral("revision")).toString();

      QVERIFY(current_revision != original_revision);
      QVERIFY(activate(1, original_revision));
      QVERIFY(activate(1, current_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      window_->beforeSynchronizing();
      window_->frameSwapped();
      test::FramePacing::presentSwapped(*client_);
      QVERIFY(activate(1, original_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(activate(1, current_revision));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      QCOMPARE(client_->history()->command(), QStringLiteral("echo GUI_ROW_PRESENTATION_B_FIRST"));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QCOMPARE(client_->history()->state().value(QStringLiteral("error")).toString(), QString{});
    }

    [[qt::slot]] void historyReplacementNeedsDeliveryAfterWindowShown() {
      verifyHistoryReplacementAfterRestore(false);
    }

    [[qt::slot]] void historyReplacementNeedsDeliveryAfterWindowUnminimized() {
      if (QGuiApplication::platformName() == QLatin1StringView("offscreen")) {
        QSKIP("Native minimization requires a window-system plugin");
      }

      verifyHistoryReplacementAfterRestore(true);
    }

    void verifyHistoryReplacementAfterRestore(bool minimize) {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo GUI_HISTORY_RESTORE_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo GUI_HISTORY_RESTORE_SECOND"},
      };

      importHistory(entries, "gui-history-restore");
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        window_->showNormal();
        QVERIFY(test::showWindow(*window_, runtime_wait_ms));
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RESTORE_FIRST"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      QVERIFY(waitForHistoryPresentation());
      const auto original_revision = client_->history()->state().value(QStringLiteral("revision")).toString();

      if (minimize) {
        window_->showMinimized();
        QTRY_COMPARE_WITH_TIMEOUT(window_->visibility(), QWindow::Minimized, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed() || window_->visibility() != QWindow::Minimized, runtime_wait_ms);
        if (window_->visibility() != QWindow::Minimized) {
          QSKIP("The window system declined the minimization request");
        }
      } else {
        window_->hide();
      }

      QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed(), runtime_wait_ms);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RESTORE_SECOND"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      QCOMPARE(client_->history()->command(), QStringLiteral("echo GUI_HISTORY_RESTORE_SECOND"));
      const auto replacement_revision = client_->history()->state().value(QStringLiteral("revision")).toString();

      QVERIFY(replacement_revision != original_revision);
      QVERIFY(!test::HistoryPresentation::current(*client_));
      auto* footer = window_->findChild<QQuickItem*>(QStringLiteral("historyFooter"));

      QVERIFY(footer != nullptr);
      QVERIFY(QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, QStringLiteral("submit")), Q_ARG(QString, replacement_revision)));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);

      const QSignalSpy frames{window_, &QQuickWindow::frameSwapped};

      window_->showNormal();
      QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      QVERIFY(waitForHistoryPresentation());
      QVERIFY(!frames.empty());
      QVERIFY(QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, QStringLiteral("submit")), Q_ARG(QString, original_revision)));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QVERIFY(QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, QStringLiteral("submit")), Q_ARG(QString, replacement_revision)));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo GUI_HISTORY_RESTORE_SECOND")), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyFooterPastesInPasteMode() {
      // Disjoint digit suffixes keep fuzzy queries separate from earlier shell input.
      verifyPresentedHistorySubmitMode(false, false, QStringLiteral("paste-primary-00000000"));
    }

    [[qt::slot]] void historyFooterRunsTheAlternateInPasteMode() {
      verifyPresentedHistorySubmitMode(false, true, QStringLiteral("paste-alternate-11111111"));
    }

    [[qt::slot]] void historyFooterRunsInRunMode() {
      verifyPresentedHistorySubmitMode(true, false, QStringLiteral("run-primary-22222222"));
    }

    [[qt::slot]] void historyFooterPastesTheAlternateInRunMode() {
      verifyPresentedHistorySubmitMode(true, true, QStringLiteral("run-alternate-33333333"));
    }

    [[qt::slot]] void historyFooterCaptureSurvivesPresentedEnterModeChanges() {
      for (const bool enter_runs : {false, true}) {
        for (const bool alternate : {false, true}) {
          verifyPresentedHistorySubmitMode(enter_runs, alternate, QStringLiteral("held-%1-%2").arg(static_cast<int>(enter_runs)).arg(static_cast<int>(alternate)), true);
        }
      }
    }

    void verifyPresentedHistorySubmitMode(bool enter_runs, bool alternate, const QString& tag, bool retain_capture = false) {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto* original = firstPane();

      QVERIFY(original != nullptr);
      const auto original_pane = original->id;

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      const auto restore_tab = qScopeGuard([this, original_tabs, original_pane] {
        closeTemporaryTab({.count = original_tabs, .pane_id = original_pane});
      });

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_pane, runtime_wait_ms);
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto initial_path = directory.filePath(QStringLiteral("initial.lua"));
      const auto final_path = directory.filePath(QStringLiteral("final.lua"));
      const char* paste_configuration = "return {api_version=2,client={history={enter='paste'}}}";
      const char* run_configuration = "return {api_version=2,client={history={enter='run'}}}";

      writeTestFile(initial_path, enter_runs ? paste_configuration : run_configuration);
      writeTestFile(final_path, enter_runs ? run_configuration : paste_configuration);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        QVERIFY(test::showWindow(*window_, runtime_wait_ms));
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }

        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(initial_path, {}, {});
      QTRY_COMPARE_WITH_TIMEOUT(client_->configuration().history.enter_runs, !enter_runs, runtime_wait_ms);
      openRenderedHistoryCommand(tag);
      QVERIFY(!QTest::currentTestFailed());
      const auto action = alternate ? QStringLiteral("alternate") : QStringLiteral("submit");
      QPointer<QQuickItem> pressed;
      bool held = false;
      QPoint position;
      const auto release = qScopeGuard([&] {
        if (held) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, position);
        }
      });

      if (retain_capture) {
        QVERIFY(waitForHistoryPresentation());
        pressed = historyFooterHint(*window_, action);
        QVERIFY(pressed != nullptr);
        position = pressed->mapToScene(QPointF{pressed->width() / 2, pressed->height() / 2}).toPoint();
        telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, position);
        held = true;
      } else {
        presentWhileHidden();
        QVERIFY(!QTest::currentTestFailed());
      }

      const auto previous_revision = client_->history()->state().value(QStringLiteral("revision")).toString();

      client_->loadConfiguration(final_path, {}, {});
      QTRY_COMPARE_WITH_TIMEOUT(client_->configuration().history.enter_runs, enter_runs, runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("enterRuns")).toBool(), enter_runs);
      auto* footer = window_->findChild<QQuickItem*>(QStringLiteral("historyFooter"));

      QVERIFY(footer != nullptr);
      const auto revision = client_->history()->state().value(QStringLiteral("revision")).toString();

      QCOMPARE(revision, previous_revision);
      if (retain_capture) {
        QVERIFY(waitForHistoryPresentation());
        auto* updated = historyFooterHint(*window_, action);

        QVERIFY(pressed != nullptr);
        QCOMPARE(updated, pressed.data());
        position = updated->mapToScene(QPointF{updated->width() / 2, updated->height() / 2}).toPoint();
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, position);
        held = false;
      } else {
        QVERIFY(QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, action), Q_ARG(QString, revision)));
        QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
        window_->beforeSynchronizing();
        window_->frameSwapped();
        test::FramePacing::presentSwapped(*client_);
        QVERIFY(QMetaObject::invokeMethod(footer, "actionTriggered", Q_ARG(QString, action), Q_ARG(QString, revision)));
      }

      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      verifyRenderedHistorySubmission(tag, enter_runs != alternate);
      QVERIFY(!QTest::currentTestFailed());
      QCOMPARE(client_->status()->error(), QString{});
    }

    // Imports the command tagged `tag` as the only entry of its source and opens history on it.
    void openRenderedHistoryCommand(const QString& tag) {
      const auto encoded = renderedHistoryCommand(tag).toUtf8();
      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = std::string_view{encoded.constData(), static_cast<std::size_t>(encoded.size())}}};
      const auto source = QByteArray{"gui-history-render-"} + tag.toUtf8();

      importHistory(entries, source.constData());
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_RENDER_%s_%1").arg(tag));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
    }

    // Hides the window and presents frames while it is hidden.
    void presentWhileHidden() {
      window_->hide();
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed(), runtime_wait_ms);
      test::FramePacing::presentSwapped(*client_);
      window_->beforeSynchronizing();
      window_->frameSwapped();
      test::FramePacing::presentSwapped(*client_);
    }

    // A command history ran shows its output in the pane; one it pasted shows only its text.
    void verifyRenderedHistorySubmission(const QString& tag, bool ran) {
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      const auto output = QStringLiteral("GUI_HISTORY_RENDER_DONE_%1").arg(tag);

      if (ran) {
        QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(output), runtime_wait_ms);
      } else {
        QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(renderedHistoryCommand(tag)), runtime_wait_ms);
        QVERIFY(!screenText(pane->screen, ScreenTextLayout::logical).contains(output));
      }
    }

    [[qt::slot]] void historyPagesAndActions() {
      seedHistoryPages();
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_BROWSER_PAGE"));
      constexpr auto page_entries = static_cast<int>(application::history::HistoryLimits::page_entries);

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == page_entries, runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("canOlder")).toBool());
      captureHistoryArtifact(QStringLiteral("history-page"));
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required command search fixture is missing");
      }

      QKeyEvent select_older{QEvent::KeyPress, Qt::Key_Up, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &select_older);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1);
      QKeyEvent select_newer{QEvent::KeyPress, Qt::Key_Down, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &select_newer);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);

      QKeyEvent older{QEvent::KeyPress, Qt::Key_PageUp, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &older);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("offset")).toULongLong(), static_cast<qulonglong>(page_entries));
      const auto selected = client_->history()->rows()->data(client_->history()->rows()->index(0, 0), ListModel::record_role).toMap();

      QKeyEvent inspect{QEvent::KeyPress, Qt::Key_O, NativeKeyAdapter::control_modifier};

      QCoreApplication::sendEvent(search, &inspect);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("outputPhase")).toString(), QStringLiteral("ready"), runtime_wait_ms);
      QCOMPARE(client_->history()->output(), QString{});
      captureHistoryArtifact(QStringLiteral("history-inspection"));
      QKeyEvent close_output{QEvent::KeyPress, Qt::Key_Escape, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &close_output);
      QVERIFY(!client_->history()->state().value(QStringLiteral("inspecting")).toBool());
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);

      auto* clipboard = QGuiApplication::clipboard();
      auto saved_clipboard = test::copyClipboard();

      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved_clipboard)] mutable {
        clipboard->setMimeData(saved.release());
      });

      QKeyEvent copy{QEvent::KeyPress, Qt::Key_C, NativeKeyAdapter::super_modifier};

      search->setProperty("text", QStringLiteral("selected query"));
      QVERIFY(QMetaObject::invokeMethod(search, "selectAll"));
      QCoreApplication::sendEvent(search, &copy);
      QCOMPARE(clipboard->text(), QStringLiteral("selected query"));
      QVERIFY(QMetaObject::invokeMethod(search, "deselect"));
      search->setProperty("text", QString{});
      QCoreApplication::sendEvent(search, &copy);
      QCOMPARE(clipboard->text(), selected.value(QStringLiteral("command")).toString());
      QKeyEvent erase{QEvent::KeyPress, Qt::Key_Backspace, NativeKeyAdapter::super_modifier};

      QCoreApplication::sendEvent(search, &erase);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == page_entries, runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("offset")).toULongLong(), qulonglong{0});
      QVERIFY(!client_->history()->state().value(QStringLiteral("canOlder")).toBool());

      client_->history()->setFilters({{QStringLiteral("author"), QStringLiteral("agent")}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      client_->history()->setFilters({{QStringLiteral("author"), QStringLiteral("human")}, {QStringLiteral("failedOnly"), true}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("pane")}, {QStringLiteral("failedOnly"), false}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("effectiveScope")).toString(), QStringLiteral("pane"));
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyScopeLabelsFollowTheFocusedContext() {
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && !firstPane()->cwd.empty(), runtime_wait_ms);
      const auto pane_id = firstPane()->id;
      const auto original_directory = QFileInfo{toQString(firstPane()->cwd)}.canonicalFilePath();

      QVERIFY(!original_directory.isEmpty());
      const auto change_directory = [this, pane_id](QString directory) {
        directory.replace(QLatin1Char('\''), QLatin1StringView("'\\''"));
        client_->terminals()->input(pane_id, QByteArray{"\x15"
                                                        "cd '"} +
                                                 directory.toUtf8() + "' && pwd\r");
      };

      const auto restore = qScopeGuard([&] {
        change_directory(original_directory);
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("cwd")}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("effectiveScope")).toString(), QStringLiteral("cwd"));
      QCOMPARE(client_->history()->state().value(QStringLiteral("scopeValue")).toString(), toQString(application::history::HistoryPath::compact(std::string_view{firstPane()->cwd}).view()));
      const auto revision = client_->history()->state().value(QStringLiteral("revision"));
      const QTemporaryDir changed_directory;

      QVERIFY(changed_directory.isValid());
      const auto changed_path = QFileInfo{changed_directory.path()}.canonicalFilePath();

      QVERIFY(!changed_path.isEmpty());
      change_directory(changed_path);
      QTRY_VERIFY2_WITH_TIMEOUT(toQString(firstPane()->cwd) == changed_path, qPrintable(screenText(firstPane()->screen, ScreenTextLayout::logical)), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("scopeValue")).toString(), toQString(application::history::HistoryPath::compact(std::string_view{firstPane()->cwd}).view()), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("revision")), revision);
      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("global")}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("scopeValue")).toString().isEmpty());
      change_directory(original_directory);
      QTRY_COMPARE_WITH_TIMEOUT(toQString(firstPane()->cwd), original_directory, runtime_wait_ms);
    }

    [[qt::slot]] void historyControllerUpdatesKeepTheVisibleQuerySynchronized() {
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      const auto query = QStringLiteral("!  GUI_HISTORY_FIXTURE");

      client_->history()->search(query);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), query, runtime_wait_ms);
      QVERIFY(QMetaObject::invokeMethod(search, "select", Q_ARG(int, 0), Q_ARG(int, 1)));
      QInputMethodEvent preedit{QStringLiteral("中"), {{QInputMethodEvent::Cursor, 1, 1, {}}}};

      QCoreApplication::sendEvent(search, &preedit);
      client_->history()->setFilters({{QStringLiteral("author"), QStringLiteral("agent")}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QCOMPARE(search->property("text").toString(), query);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(search->property("layout").toMap().value(QStringLiteral("composing")).toBool());
      QCOMPARE(search->property("selectionStart").toInt(), 0);
      QCOMPARE(search->property("selectionEnd").toInt(), 1);
      const auto replacement = QStringLiteral("GUI_HISTORY_NEW_QUERY");

      client_->history()->search(replacement);
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), replacement, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
    }

    // Failed commands are a filter of their own, typed as exit:fail: a leading ! stays in the
    // search, for the matcher to read as fzf does.
    [[qt::slot]] void historyFailedFilterIsAWordOfItsOwn() {
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->history()->search(QStringLiteral("!GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QVERIFY(!client_->history()->state().value(QStringLiteral("failedOnly")).toBool());
      client_->history()->search(QStringLiteral("exit:fail GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("failedOnly")).toBool());
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), QStringLiteral("GUI_HISTORY_FIXTURE"), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("11-failed-filter-typed"));
      client_->history()->setFilters({{QStringLiteral("failedOnly"), false}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QVERIFY(!client_->history()->state().value(QStringLiteral("failedOnly")).toBool());
    }

    // While the history is open its ages move on, and a running command is read again; closing
    // it stops both.
    [[qt::slot]] void historyAgesMoveOnWhileOpen() {
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      QVERIFY(test::HistoryPresentation::aging(*client_));
      int changes = 0;
      const auto counted = connect(client_->history(), &HistoryController::changed, [&] {
        ++changes;
      });

      test::HistoryPresentation::age(*client_);
      disconnect(counted);
      QVERIFY(changes > 0);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::cancel);
      QVERIFY(!test::HistoryPresentation::aging(*client_));
    }

    // Closing the history stops the search its debounce still held: none goes out after it.
    [[qt::slot]] void historyCloseStopsThePendingSearch() {
      client_->commands()->execute(window_actions::Action::history);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      client_->history()->search(QStringLiteral("GUI_HISTORY_CLOSED_BEFORE_SENT"));
      QVERIFY(client_->history()->loading());
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QVERIFY(!client_->history()->loading());
      QTest::qWait(200);
      QVERIFY(!client_->history()->loading());
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyQueryOverflowPublishesTheExistingLimitNotice() {
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      const auto maximum = client_->history()->state().value(QStringLiteral("maximumQueryBytes")).toInt();
      const QString typed(maximum + 1, QLatin1Char('x'));
      // The notice reaches the window, not only the session.
      const QSignalSpy presented{client_->notifications(), &NotificationsController::changed};
      QInputMethodEvent commit;

      commit.setCommitString(typed);
      QCoreApplication::sendEvent(search, &commit);
      QCOMPARE(search->property("text").toString(), typed.first(maximum));
      QVERIFY(presented.count() > 0);
      const auto reached = [this] {
        return std::ranges::any_of(client_->notifications()->center().items(), [](const auto& notice) {
          return notice.title.view() == "Limit reached" && notice.message.view().find("prompt.history_query_bytes") != std::string_view::npos;
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(reached(), runtime_wait_ms);
      const auto notice = std::ranges::find_if(client_->notifications()->center().items(), [](const auto& item) {
        return item.title.view() == "Limit reached" && item.message.view().find("prompt.history_query_bytes") != std::string_view::npos;
      });

      const auto identity = notice->id;

      captureHistoryArtifact(QStringLiteral("history-query-limit"));
      client_->notifications()->dismiss(client_->notifications()->identity(identity));
      QTRY_VERIFY_WITH_TIMEOUT(client_->notifications()->center().find(identity) == nullptr, runtime_wait_ms);

      const QString retained(maximum - 1, QLatin1Char('x'));

      client_->history()->search(retained + QStringLiteral("🧵"));
      QTRY_COMPARE_WITH_TIMEOUT(search->property("text").toString(), retained, runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("editorText")).toString(), retained);
    }

    [[qt::slot]] void historyMalformedUtf16UsesTheEncodedByteLimit() {
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        const auto notices = client_->notifications()->center().items();
        const auto found = std::ranges::find_if(notices, [](const auto& notice) {
          return notice.title.view() == "Limit reached" && notice.message.view().find("prompt.history_query_bytes") != std::string_view::npos;
        });
        if (found != notices.end()) {
          const auto identity = found->id;

          client_->notifications()->dismiss(client_->notifications()->identity(identity));
        }

        client_->commands()->execute(window_actions::Action::cancel);
      });

      const auto maximum = client_->history()->state().value(QStringLiteral("maximumQueryBytes")).toInt();
      constexpr int reserved_bytes = 8;
      constexpr int invalid_units = 12;
      constexpr int tail_units = 20;
      const QString prefix(maximum - reserved_bytes, QLatin1Char('a'));
      const QString invalid(invalid_units, QChar{Utf16Prefix::first_low_surrogate});
      const QString tail(tail_units, QLatin1Char('b'));
      const auto query = prefix + invalid + QStringLiteral("🧵") + tail;

      QVERIFY(!query.isValidUtf16());
      const auto encoded = query.toUtf8();
      const auto expected = telar::runtime::utf8Prefix({encoded.constData(), static_cast<std::size_t>(encoded.size())}, static_cast<std::size_t>(maximum));

      client_->history()->search(query);
      const auto retained = client_->history()->state().value(QStringLiteral("editorText")).toString();

      QCOMPARE(retained.toUtf8(), QByteArray(expected.data(), static_cast<qsizetype>(expected.size())));
      QVERIFY(retained.isValidUtf16());
      QVERIFY(retained.toUtf8().size() <= maximum);
    }

    [[qt::slot]] void historyShiftTabCyclesAuthorsForBothQtKeyForms() {
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("global")}, {QStringLiteral("author"), QStringLiteral("human")}});
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("History query field must exist");
      }

      search->forceActiveFocus();
      telar::qt::test::keyClick(window_, Qt::Key_Tab, Qt::ShiftModifier);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("author")).toString(), QStringLiteral("agent"), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("scope")).toString(), QStringLiteral("global"));
      telar::qt::test::keyClick(window_, Qt::Key_Backtab, Qt::ShiftModifier);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("author")).toString(), QStringLiteral("all"), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("scope")).toString(), QStringLiteral("global"));
      QVERIFY(search->hasActiveFocus());
    }

    [[qt::slot]] void historyEmptyRecoveryPreservesQueryAndFocus() {
      seedHistoryScroll();
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      const auto query = QStringLiteral("GUI_SCROLL_HISTORY_NO_MATCH");

      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("workspace")}, {QStringLiteral("author"), QStringLiteral("all")}});
      client_->history()->search(query);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("effectiveScope")).toString(), QStringLiteral("workspace"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(window_->findChild<QQuickItem*>(QStringLiteral("historyEmptyTitle")) != nullptr, runtime_wait_ms);
      const auto* title = window_->findChild<QQuickItem*>(QStringLiteral("historyEmptyTitle"));
      const auto* button = window_->findChild<QQuickItem*>(QStringLiteral("historySearchEverywhere"));
      const auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (title == nullptr || button == nullptr || search == nullptr) {
        QFAIL("Empty history controls and the query field must exist");
      }

      QCOMPARE(title->property("text").toString(), QStringLiteral("No matches in workspace ") + client_->workspaces()->context().value(QStringLiteral("name")).toString());
      QVERIFY(waitForHistoryPresentation());
      QVERIFY(button->isVisible());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, button->mapToScene({button->width() / 2, button->height() / 2}).toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->state().value(QStringLiteral("effectiveScope")).toString() == QStringLiteral("global"), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("editorText")).toString(), query);
      QVERIFY(search->hasActiveFocus());
      QTRY_COMPARE_WITH_TIMEOUT(title->property("text").toString(), QStringLiteral("No matching commands"), runtime_wait_ms);
      QVERIFY(!button->isVisible());
      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_A_"));
      constexpr int count = 4;

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == count, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(window_->findChild<QQuickItem*>(QStringLiteral("historyEmptyTitle")) == nullptr, runtime_wait_ms);
    }

    [[qt::slot]] void historyWheelMovesSelectionAcrossTheWholeModal() {
      seedHistoryScroll();
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_A_"));
      constexpr int count = 4;

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == count, runtime_wait_ms);
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (panel == nullptr || search == nullptr) {
        QFAIL("History panel and search field must exist");
      }

      search->forceActiveFocus();
      constexpr int half_notch = 60;

      for (const auto* region : {"header", "results", "search", "footer"}) {
        client_->history()->select(0);
        QVERIFY(waitForHistoryPresentation());
        const auto area = client_->history()->geometry().value(QString::fromLatin1(region)).toRectF();
        const auto position = panel->mapToScene(area.center());

        QVERIFY(sendHistoryWheel(position, {}, {0, half_notch}, Qt::ScrollBegin));
        QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
        QVERIFY(sendHistoryWheel(position, {}, {0, half_notch}, Qt::ScrollUpdate));
        QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1, runtime_wait_ms);
        QVERIFY(search->hasActiveFocus());
        QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      }

      client_->history()->select(0);
      QVERIFY(waitForHistoryPresentation());
      auto row_height = std::numeric_limits<qreal>::max();

      for (const auto* row : test::visualItems(*window_->contentItem(), QStringLiteral("historyRow"))) {
        if (row->isVisible()) {
          row_height = std::min(row_height, row->property("layout").toMap().value(QStringLiteral("frame")).toRectF().height());
        }
      }

      if (row_height == std::numeric_limits<qreal>::max()) {
        QFAIL("A delivered history row must exist");
      }

      const auto grid = client_->display()->geometry().value(QStringLiteral("typography")).toMap().value(QStringLiteral("grid")).toMap();
      const auto cell_pixels = static_cast<int>(std::ceil(grid.value(QStringLiteral("cellHeight")).toDouble()));
      const auto row_pixels = static_cast<int>(std::ceil(row_height));

      QVERIFY(cell_pixels > 0 && cell_pixels < row_pixels);
      const auto position = panel->mapToScene(client_->history()->geometry().value(QStringLiteral("header")).toRectF().center());

      QVERIFY(sendHistoryWheel(position, {0, cell_pixels}, {0, cell_pixels * 2}, Qt::ScrollBegin));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(sendHistoryWheel(position, {0, row_pixels - cell_pixels}, {0, (row_pixels - cell_pixels) * 2}, Qt::ScrollUpdate));
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1, runtime_wait_ms);

      const auto selected = client_->history()->state().value(QStringLiteral("selection")).toInt();

      QVERIFY(sendHistoryWheel(panel->mapToScene({panel->width() + 1, panel->height() / 2}), {}, {0, half_notch * 2}, Qt::ScrollBegin));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), selected);
    }

    [[qt::slot]] void historyWheelKeepsFractionThroughAnEmptyPresentedPage() {
      seedHistoryScroll();
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_NO_MATCH"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      QVERIFY(waitForHistoryPresentation());
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      if (panel == nullptr) {
        QFAIL("History panel must exist");
      }

      const auto position = panel->mapToScene(client_->history()->geometry().value(QStringLiteral("header")).toRectF().center());
      constexpr int half_notch = 60;

      QVERIFY(sendHistoryWheel(position, {}, {0, half_notch}, Qt::ScrollBegin));
      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_A_"));
      constexpr int count = 4;

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == count, runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(waitForHistoryPresentation());
      QVERIFY(sendHistoryWheel(position, {}, {0, half_notch}, Qt::ScrollUpdate));
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1, runtime_wait_ms);
    }

    [[qt::slot]] void historyWheelScrollsInspectionFromEveryBand() {
      std::string command;
      constexpr int command_lines = 80;

      for (int index = 0; index < command_lines; ++index) {
        command += "printf GUI_SCROLL_INSPECTION_" + std::to_string(index) + "\n";
      }

      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = command}};

      importHistory(entries, "gui-wheel-inspection");
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->history()->search(QStringLiteral("GUI_SCROLL_INSPECTION_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      client_->history()->execute(HistoryController::Action::inspect);
      QTRY_VERIFY_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("commandLoaded")).toBool(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("outputPhase")).toString(), QStringLiteral("ready"), runtime_wait_ms);
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      if (panel == nullptr) {
        QFAIL("History panel must exist");
      }

      QTRY_VERIFY_WITH_TIMEOUT(window_->findChild<QQuickItem*>(QStringLiteral("historyInspector")) != nullptr, runtime_wait_ms);
      const auto* inspector = window_->findChild<QQuickItem*>(QStringLiteral("historyInspector"));
      if (inspector == nullptr) {
        QFAIL("History inspector must exist");
      }

      QTRY_VERIFY_WITH_TIMEOUT(inspector->property("layout").toMap().value(QStringLiteral("maximumScroll")).toInt() > 0, runtime_wait_ms);
      QVERIFY(waitForHistoryPresentation());
      constexpr int notch = 120;
      int expected_scroll = 0;

      for (const auto* region : {"header", "results", "search", "footer"}) {
        const auto area = client_->history()->geometry().value(QString::fromLatin1(region)).toRectF();

        QVERIFY(sendHistoryWheel(panel->mapToScene(area.center()), {}, {0, -notch}, Qt::ScrollBegin));
        ++expected_scroll;
        QTRY_COMPARE_WITH_TIMEOUT(inspector->property("scroll").toInt(), expected_scroll, runtime_wait_ms);
        QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      }

      const auto grid = client_->display()->geometry().value(QStringLiteral("typography")).toMap().value(QStringLiteral("grid")).toMap();
      const auto whole_cell = static_cast<int>(std::ceil(grid.value(QStringLiteral("cellHeight")).toDouble()));

      QVERIFY(whole_cell > 1);
      const auto half_cell = whole_cell / 2;
      const auto position = panel->mapToScene(client_->history()->geometry().value(QStringLiteral("header")).toRectF().center());

      QVERIFY(sendHistoryWheel(position, {0, -half_cell}, {0, -half_cell * 2}, Qt::ScrollBegin));
      QCOMPARE(inspector->property("scroll").toInt(), expected_scroll);
      QVERIFY(sendHistoryWheel(position, {0, -(whole_cell - half_cell)}, {0, -(whole_cell - half_cell) * 2}, Qt::ScrollUpdate));
      QTRY_COMPARE_WITH_TIMEOUT(inspector->property("scroll").toInt(), expected_scroll + 1, runtime_wait_ms);
    }

    [[qt::slot]] void historyWheelWaitsForPresentedRowsAndDialogGeneration() {
      seedHistoryScroll();
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      });

      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_A_"));
      constexpr int count = 4;

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == count, runtime_wait_ms);
      QVERIFY(waitForHistoryPresentation());
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      if (panel == nullptr) {
        QFAIL("History panel must exist");
      }

      const auto position = panel->mapToScene(client_->history()->geometry().value(QStringLiteral("header")).toRectF().center());

      window_->hide();
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed(), runtime_wait_ms);
      test::FramePacing::presentSwapped(*client_);
      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_B_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == count, runtime_wait_ms);
      constexpr int notch = 120;

      QVERIFY(sendHistoryWheel(position, {}, {0, notch}, Qt::ScrollBegin));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      window_->beforeSynchronizing();
      QVERIFY(sendHistoryWheel(position, {}, {0, notch}, Qt::ScrollUpdate));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      QVERIFY(waitForHistoryPresentation());
      QVERIFY(sendHistoryWheel(position, {}, {0, notch}, Qt::ScrollBegin));
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1, runtime_wait_ms);
      window_->hide();
      QTRY_VERIFY_WITH_TIMEOUT(!window_->isExposed(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::cancel);
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_SCROLL_HISTORY_B_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == count, runtime_wait_ms);
      QVERIFY(sendHistoryWheel(position, {}, {0, notch}, Qt::ScrollBegin));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(test::showWindow(*window_, runtime_wait_ms));
      QVERIFY(waitForHistoryPresentation());
      QVERIFY(sendHistoryWheel(position, {}, {0, notch}, Qt::ScrollBegin));
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("selection")).toInt(), 1, runtime_wait_ms);
    }

    [[qt::slot]] void historyWheelStopsAtPageAdmission() {
      constexpr auto page_count = application::history::HistoryLimits::page_entries;
      constexpr auto entry_count = page_count + 2;
      telar::ds::Array<std::string, entry_count> commands;
      telar::ds::Array<telar::ImportHistoryEntry, entry_count> entries{};

      for (std::size_t index = 0; index < entries.size(); ++index) {
        commands.atMut(index) = "echo GUI_SCROLL_PAGE_" + std::to_string(index);
        entries.atMut(index) = {.started_at_ms = recentMs(static_cast<std::int64_t>(index)), .command = commands[index]};
      }

      importHistory(entries, "gui-wheel-page");
      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->history()->search(QStringLiteral("GUI_SCROLL_PAGE_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == page_count, runtime_wait_ms);
      client_->history()->select(page_count - 2);
      QVERIFY(waitForHistoryPresentation());
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      if (panel == nullptr) {
        QFAIL("History panel must exist");
      }

      const auto position = panel->mapToScene(client_->history()->geometry().value(QStringLiteral("header")).toRectF().center());
      constexpr int notch = 120;

      QVERIFY(sendHistoryWheel(position, {}, {0, notch * 2}, Qt::ScrollBegin));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->state().value(QStringLiteral("offset")).toInt() == page_count, runtime_wait_ms);
      QCOMPARE(client_->history()->rows()->rowCount(), 2);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 0);
      QVERIFY(waitForHistoryPresentation());
      QVERIFY(sendHistoryWheel(position, {}, {0, -notch}, Qt::ScrollBegin));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->state().value(QStringLiteral("offset")).toInt() == 0, runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), page_count - 1);
    }

    [[qt::slot]] void historyCompositionConsumesTheFirstEscape() {
      verifyHistoryCompositionEscape(HistoryView::results);
    }

    [[qt::slot]] void historyInspectionCompositionConsumesTheFirstEscape() {
      verifyHistoryCompositionEscape(HistoryView::inspector);
    }

    [[qt::slot]] void historyInspectionTracksTabRenamingAndPaneClosure() {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto* original = firstPane();

      QVERIFY(original != nullptr);
      const auto original_identity = original->id;
      const auto restore = qScopeGuard([this, original_tabs, original_identity] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (client_->tabs()->rows()->rowCount() > original_tabs) {
          closeTemporaryTab({.count = original_tabs, .pane_id = original_identity});
        }
      });

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == original_tabs + 1 && terminalReady() && firstPane()->id != original_identity, runtime_wait_ms);
      const auto pane_id = firstPane()->id;

      client_->terminals()->input(pane_id, "printf 'GUI_HISTORY_LIVE_METADATA\\n'\n");
      const auto printed = [&] {
        const auto lines = screenText(firstPane()->screen, ScreenTextLayout::logical).split(QLatin1Char('\n'));

        return std::ranges::any_of(lines, [](const auto& line) {
          return line.trimmed() == QLatin1StringView("GUI_HISTORY_LIVE_METADATA");
        });
      };

      QTRY_VERIFY_WITH_TIMEOUT(printed(), runtime_wait_ms);
      client_->terminals()->input(pane_id, "\x15");
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_LIVE_METADATA"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("paneOpen")).toBool());
      client_->history()->execute(HistoryController::Action::inspect);
      QTRY_VERIFY_WITH_TIMEOUT(window_->findChild<QQuickItem*>(QStringLiteral("historyInspector")) != nullptr, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("outputPhase")).toString() != QLatin1StringView("loading") && client_->history()->state().value(QStringLiteral("commandPhase")).toString() != QLatin1StringView("loading"), runtime_wait_ms);
      QVERIFY(waitForHistoryPresentation());
      const QPointer<QQuickItem> inspector = window_->findChild<QQuickItem*>(QStringLiteral("historyInspector"));
      const auto pane_fact = [&] {
        if (!inspector) {
          return QString{};
        }

        for (const auto& fact : inspector->property("details").toMap().value(QStringLiteral("facts")).toList()) {
          const auto entry = fact.toMap();
          if (entry.value(QStringLiteral("label")).toString() == QLatin1StringView("Pane")) {
            return entry.value(QStringLiteral("text")).toString();
          }
        }

        return QString{};
      };

      const auto revision = client_->history()->state().value(QStringLiteral("revision")).toString();
      const auto query = client_->history()->state().value(QStringLiteral("editorText")).toString();
      const auto command = client_->history()->command();
      const QSignalSpy rows_changed{client_->history()->rows(), &QAbstractItemModel::dataChanged};

      test::HistoryPresentation::renameTab(*client_, "Live history tab");
      const auto tab_renamed = [&] {
        for (int index = 0; index < client_->tabs()->rows()->rowCount(); ++index) {
          if (client_->tabs()->rows()->data(client_->tabs()->rows()->index(index, 0), ListModel::record_role).toMap().value(QStringLiteral("label")).toString() == QLatin1StringView("Live history tab")) {
            return true;
          }
        }

        return false;
      };

      QTRY_VERIFY_WITH_TIMEOUT(tab_renamed(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(pane_fact(), QString::number(pane_id) + QStringLiteral("  ·  tab Live history tab"), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::close_tab);
      QTRY_VERIFY_WITH_TIMEOUT(client_->tabs()->rows()->rowCount() == original_tabs && client_->pane(pane_id) == nullptr, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(pane_fact(), QString::number(pane_id) + QStringLiteral("  ·  closed"), runtime_wait_ms);
      QVERIFY(!inspector->property("browserState").toMap().value(QStringLiteral("paneOpen")).toBool());
      QVERIFY(!client_->history()->state().value(QStringLiteral("paneOpen")).toBool());
      QCOMPARE(client_->history()->state().value(QStringLiteral("revision")).toString(), revision);
      QCOMPARE(client_->history()->state().value(QStringLiteral("editorText")).toString(), query);
      QCOMPARE(client_->history()->command(), command);
      QCOMPARE(client_->history()->rows()->rowCount(), 1);
      QCOMPARE(rows_changed.size(), 0);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void historyEmptyReplyRetiresPendingDelegatesBeforeTheirRows() {
      verifyHistoryDelegateRetirement(QStringLiteral("GUI_HISTORY_GEOMETRY_NO_MATCH"), 0);
    }

    [[qt::slot]] void historyFilteredReplyRetiresPendingDelegatesBeforeTheirRows() {
      verifyHistoryDelegateRetirement(QStringLiteral("GUI_BROWSER_PAGE_DELEGATE_SINGLE_TARGET"), 1);
    }

    [[qt::slot]] void historyEqualSizedReplyUpdatesPendingDelegates() {
      constexpr auto entry_count = application::history::HistoryLimits::page_entries;
      telar::ds::Array<std::string, entry_count> commands;
      telar::ds::Array<telar::ImportHistoryEntry, entry_count> entries{};

      for (std::size_t index = 0; index < entries.size(); ++index) {
        commands.atMut(index) = "echo GUI_REPLACEMENT_TARGET_" + std::to_string(index);
        entries.atMut(index) = {.started_at_ms = recentMs(static_cast<std::int64_t>(index) + 1), .command = commands[index]};
      }

      importHistory(entries, "gui-replacement-target");
      verifyHistoryDelegateRetirement(QStringLiteral("GUI_REPLACEMENT_TARGET"), static_cast<int>(entry_count));
    }

    [[qt::slot]] void historyGeometryAndFocusSurviveInspection() {
      const auto previous_size = window_->size();
      const auto restore = qScopeGuard([this, previous_size] {
        client_->commands()->execute(window_actions::Action::cancel);
        window_->resize(previous_size);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      const auto* results = window_->findChild<QQuickItem*>(QStringLiteral("historyResults"));

      QVERIFY(search != nullptr && panel != nullptr && results != nullptr);
      const auto search_bounds = [&] {
        return search->mapRectToScene(QRectF{QPointF{}, search->size()});
      };

      const auto expected_search = [&] {
        const auto geometry = client_->history()->geometry();

        return geometry.value(QStringLiteral("search")).toRectF().translated(geometry.value(QStringLiteral("bounds")).toRectF().topLeft());
      };

      search->forceActiveFocus();
      QTRY_COMPARE(search_bounds().top(), expected_search().top());
      QCOMPARE(search_bounds().height(), expected_search().height());
      QVERIFY(expected_search().contains(search_bounds()));
      QVERIFY(search_bounds().y() > static_cast<qreal>(window_->height()) / 2);
      const auto original_search = search_bounds();
      const auto original_panel_size = panel->size();

      client_->history()->execute(HistoryController::Action::inspect);
      QTRY_COMPARE(search_bounds(), original_search);
      QCOMPARE(panel->size(), original_panel_size);
      QVERIFY(search->hasActiveFocus());
      captureHistoryArtifact(QStringLiteral("history-geometry-wide"));

      constexpr int narrow_width = 600;

      window_->resize(narrow_width, previous_size.height());
      QTRY_COMPARE_WITH_TIMEOUT(window_->width(), narrow_width, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QTRY_COMPARE(search_bounds().top(), expected_search().top());
      QTRY_COMPARE(search_bounds().height(), expected_search().height());
      QVERIFY(expected_search().contains(search_bounds()));
      QTRY_VERIFY_WITH_TIMEOUT(!results->isVisible(), runtime_wait_ms);
      const auto narrow_search = search_bounds();
      const auto search_observation = [&] {
        QString result;
        QDebug stream{&result};

        stream.nospace() << windowObservation(*window_) << " expected=" << narrow_search << " observed=" << search_bounds() << " model=" << expected_search();

        return result;
      };

      client_->history()->execute(HistoryController::Action::inspect);
      QTRY_VERIFY_WITH_TIMEOUT(results->isVisible(), runtime_wait_ms);
      QVERIFY2(search_bounds() == narrow_search, qPrintable(search_observation()));
      QVERIFY(search->hasActiveFocus());
      captureHistoryArtifact(QStringLiteral("history-geometry-narrow"));

      client_->history()->search(QStringLiteral("GUI_HISTORY_GEOMETRY_NO_MATCH"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      QVERIFY2(search_bounds() == narrow_search, qPrintable(search_observation()));
      QVERIFY(search->hasActiveFocus());
    }

    [[qt::slot]] void historyValidationFeedback() {
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required history search fixture is missing");
      }

      QKeyEvent scope{QEvent::KeyPress, Qt::Key_Tab, Qt::NoModifier};

      QCoreApplication::sendEvent(search, &scope);
      QCOMPARE(client_->history()->state().value(QStringLiteral("scope")).toString(), QStringLiteral("workspace"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QKeyEvent author{QEvent::KeyPress, Qt::Key_Backtab, Qt::ShiftModifier};

      QCoreApplication::sendEvent(search, &author);
      QCOMPARE(client_->history()->state().value(QStringLiteral("author")).toString(), QStringLiteral("agent"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("global")}, {QStringLiteral("author"), QStringLiteral("human")}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;
      QKeyEvent inspect{QEvent::KeyPress, Qt::Key_O, control};

      QCoreApplication::sendEvent(search, &inspect);
      QVERIFY(client_->history()->state().value(QStringLiteral("inspecting")).toBool());
      QKeyEvent close_output{QEvent::KeyPress, Qt::Key_Escape, Qt::NoModifier};

      QCoreApplication::sendEvent(window_, &close_output);
      QVERIFY(!client_->history()->state().value(QStringLiteral("inspecting")).toBool());
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);

      client_->history()->use(0);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      client_->terminals()->input(pane->id, "\x15");
    }

    // Enter while the search is still loading runs the best match of what was typed once its
    // page arrives, as fzf does; typing again first cancels it.
    [[qt::slot]] void historyEnterWhileLoading() {
      client_->commands()->execute(window_actions::Action::history);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);

      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      QVERIFY(client_->history()->loading());
      client_->history()->use(0);
      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE "));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);

      client_->history()->search(QStringLiteral("GUI_HISTORY_FIXTURE"));
      client_->history()->use(0);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      client_->terminals()->input(pane->id, "\x15");
    }

    // Three commands of one search, newest first, the dialog open on them.
    void openHistoryOn(std::string_view source, std::span<const telar::ImportHistoryEntry> entries, const QString& query) {
      importHistory(entries, source);
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(query);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && std::cmp_equal(client_->history()->rows()->rowCount(), entries.size()), runtime_wait_ms);
    }

    [[nodiscard]] QString selectedHistoryCommand() const {
      auto* rows = client_->history()->rows();
      const auto selection = client_->history()->state().value(QStringLiteral("selection")).toInt();

      return rows->data(rows->index(selection, 0), ListModel::record_role).toMap().value(QStringLiteral("command")).toString();
    }

    // Runs deleted from a page already read, by another client, take nothing from the pages after
    // it: each next page starts right after the last run the one before it showed.
    [[qt::slot]] void historyDeletesBetweenPagesSkipNothing() {
      constexpr std::size_t page_entries = application::history::HistoryLimits::page_entries;
      constexpr std::size_t entry_count = (2 * page_entries) + (page_entries / 2);
      telar::ds::Array<std::string, entry_count> commands;
      telar::ds::Array<telar::ImportHistoryEntry, entry_count> entries{};
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      for (std::size_t index = 0; index < entries.size(); ++index) {
        commands.atMut(index) = "echo GUI_KEYSET_" + std::to_string(index);
        entries.atMut(index) = {.started_at_ms = recentMs(static_cast<std::int64_t>(index) + 1000), .command = commands[index]};
      }

      importHistory(entries, "gui-history-keyset");
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("sort:time GUI_KEYSET_"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && std::cmp_equal(client_->history()->rows()->rowCount(), page_entries), runtime_wait_ms);
      const auto newest = [this] {
        return historyRecordAt(0).value(QStringLiteral("command")).toString();
      };
      telar::ds::Array<std::uint64_t, 3> deleted{};

      for (std::size_t index = 0; index < deleted.size(); ++index) {
        deleted.atMut(index) = historyRecordAt(static_cast<int>(index)).value(QStringLiteral("key")).toString().toULongLong();
      }

      client_->history()->execute(HistoryController::Action::older);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && newest() == QStringLiteral("echo GUI_KEYSET_%1").arg(entry_count - page_entries - 1), runtime_wait_ms);

      // Three runs of the first page go while the second is shown: the runtime tells the panel,
      // which reads the second page anew, from where it began.
      for (const auto id : deleted) {
        deleteHistory(id);
      }

      QTest::qWait(500);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QCOMPARE(newest(), QStringLiteral("echo GUI_KEYSET_%1").arg(entry_count - page_entries - 1));
      QCOMPARE(client_->history()->rows()->rowCount(), static_cast<int>(page_entries));

      client_->history()->execute(HistoryController::Action::older);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && newest() != QStringLiteral("echo GUI_KEYSET_%1").arg(entry_count - page_entries - 1), runtime_wait_ms);
      QCOMPARE(newest(), QStringLiteral("echo GUI_KEYSET_%1").arg(entry_count - (2 * page_entries) - 1));
      QCOMPARE(client_->history()->rows()->rowCount(), static_cast<int>(entry_count - (2 * page_entries)));
    }

    // Enter while the open page is read anew runs the row the person chose, not the first one:
    // only a query typed since makes Enter wait for its best match.
    [[qt::slot]] void historyEnterRunsTheSelectedRowDuringARefresh() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7REFRESH_OLDEST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7REFRESH_MIDDLE"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(102), .command = "echo W7REFRESH_NEWEST"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      openHistoryOn("gui-history-refresh-enter", entries, QStringLiteral("W7REFRESH"));
      client_->history()->select(1);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7REFRESH_MIDDLE"));
      // The dialog's periodic refresh, sent now; Enter comes before its page.
      test::HistoryPresentation::age(*client_);
      QVERIFY(!client_->history()->loading());
      client_->history()->use(1);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo W7REFRESH_MIDDLE")), runtime_wait_ms);
      QVERIFY(!screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo W7REFRESH_NEWEST")));
    }

    // Control+R steps to an older match and Control+S to a newer one, in the dialog, whose rows
    // run up from the search, as under the prompt line, whose rows run down.
    [[qt::slot]] void historyControlRMovesToAnOlderMatch() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7STEP_OLDER"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7STEP_NEWER"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-step", entries, QStringLiteral("W7STEP"));
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required history search fixture is missing");
      }

      search->forceActiveFocus();
      QCOMPARE(selectedHistoryCommand(), QStringLiteral("echo W7STEP_NEWER"));
      QKeyEvent older{QEvent::KeyPress, Qt::Key_R, NativeKeyAdapter::control_modifier};

      QCoreApplication::sendEvent(search, &older);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7STEP_OLDER"));
      QKeyEvent newer{QEvent::KeyPress, Qt::Key_S, NativeKeyAdapter::control_modifier};

      QCoreApplication::sendEvent(search, &newer);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7STEP_NEWER"));
    }

    // A refresh keeps the selection on the command chosen, wherever the commands recorded since
    // put it.
    [[qt::slot]] void historySelectionStaysOnItsCommandAfterARefresh() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7KEEP_OLDEST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7KEEP_CHOSEN"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(102), .command = "echo W7KEEP_NEWEST"},
      };
      const telar::ds::Array later{telar::ImportHistoryEntry{.started_at_ms = recentMs(103), .command = "echo W7KEEP_LATER"}};
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-keep", entries, QStringLiteral("W7KEEP"));
      client_->history()->select(1);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7KEEP_CHOSEN"));
      importHistory(later, "gui-history-keep-later");
      test::HistoryPresentation::age(*client_);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->rows()->rowCount(), 4, runtime_wait_ms);
      QCOMPARE(selectedHistoryCommand(), QStringLiteral("echo W7KEEP_CHOSEN"));
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), 2);
      captureHistoryArtifact(QStringLiteral("09-selection-kept-after-refresh"));
    }

    // Moves made while the rows of a new query load apply to those rows, and Enter after them
    // runs the row they reached.
    [[qt::slot]] void historyMovesWhileTypingApplyToTheNewRows() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7TYPED_THIRD"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7TYPED_SECOND"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(102), .command = "echo W7TYPED_FIRST"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      openHistoryOn("gui-history-typed", entries, QStringLiteral("W7TYPE"));
      client_->history()->search(QStringLiteral("W7TYPED"));
      QVERIFY(client_->history()->loading());
      client_->history()->move(1);
      client_->history()->move(1);
      client_->history()->use(0);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo W7TYPED_THIRD")), runtime_wait_ms);
    }

    // Copying while the rows of a new query load copies the command the person sees selected.
    [[qt::slot]] void historyCopyWhileTypingCopiesTheShownCommand() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7COPYSHOWN"},
      };
      auto* clipboard = QGuiApplication::clipboard();
      auto saved_clipboard = test::copyClipboard();
      const auto restore = qScopeGuard([this, clipboard, saved = std::move(saved_clipboard)] mutable {
        clipboard->setMimeData(saved.release());
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-copy-typing", entries, QStringLiteral("W7COPYSHOWN"));
      client_->history()->search(QStringLiteral("W7COPYSHOWNX"));
      QVERIFY(client_->history()->loading());
      client_->history()->execute(telar::gui::qt::HistoryController::Action::copy);
      QCOMPARE(clipboard->text(), QStringLiteral("echo W7COPYSHOWN"));
    }

    // A filter typed as a word becomes a chip, leaves the query and filters; Backspace's removal
    // brings the rows back.
    [[qt::slot]] void historyTypedFiltersBecomeChips() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7CHIP_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7CHIP_SECOND"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-chip", entries, QStringLiteral("W7CHIP"));
      client_->history()->search(QStringLiteral("cwd:/telar/no/such/directory W7CHIP"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      const auto chips = client_->history()->state().value(QStringLiteral("chips")).toList();

      QCOMPARE(chips.size(), 1);
      QCOMPARE(chips.front().toMap().value(QStringLiteral("label")).toString(), QStringLiteral("cwd:/telar/no/such/directory"));
      QCOMPARE(client_->history()->state().value(QStringLiteral("editorText")).toString(), QStringLiteral("W7CHIP"));
      client_->history()->search(QStringLiteral("since:today W7CHIP"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("01-typed-filters-become-chips"));
      client_->history()->removeChip(-1);
      client_->history()->removeChip(-1);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->rows()->rowCount(), 2, runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("chips")).toList().isEmpty());
    }

    // A search that finds nothing offers filters to try, which apply as if typed.
    [[qt::slot]] void historyEmptySearchOffersFilters() {
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("W7NOTHINGMATCHES"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 0, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!test::visualItems(*window_->contentItem(), QStringLiteral("historyEmptyFilter")).isEmpty(), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("02-empty-search-offers-filters"));
      client_->history()->applyFilter(QStringLiteral("exit:fail"));
      QTRY_VERIFY(client_->history()->state().value(QStringLiteral("failedOnly")).toBool());
    }

    // Commands marked go together: run, joined by && in the order they were marked.
    [[qt::slot]] void historyMarkedCommandsRunTogether() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7MARK_ONE"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7MARK_TWO"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      openHistoryOn("gui-history-mark", entries, QStringLiteral("W7MARK"));
      client_->history()->select(1);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7MARK_ONE"));
      client_->history()->execute(telar::gui::qt::HistoryController::Action::mark);
      client_->history()->select(0);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7MARK_TWO"));
      client_->history()->execute(telar::gui::qt::HistoryController::Action::mark);
      QTRY_COMPARE(client_->history()->state().value(QStringLiteral("marks")).toList().size(), 2);
      captureHistoryArtifact(QStringLiteral("03-marked-commands"));
      client_->history()->use(0, true);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo W7MARK_ONE && echo W7MARK_TWO")), runtime_wait_ms);
    }

    // A delete takes its row away at once and waits for its undo, which brings it back.
    [[qt::slot]] void historyDeleteWaitsForItsUndo() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7UNDO_KEPT"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7UNDO_DELETED"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-undo", entries, QStringLiteral("W7UNDO"));
      client_->history()->execute(telar::gui::qt::HistoryController::Action::erase);
      QTRY_COMPARE(client_->history()->rows()->rowCount(), 1);
      QVERIFY(client_->history()->state().value(QStringLiteral("hidden")).toBool());
      QCOMPARE(client_->history()->state().value(QStringLiteral("hiddenCommand")).toString(), QStringLiteral("echo W7UNDO_DELETED"));
      captureHistoryArtifact(QStringLiteral("04-delete-with-undo"));
      client_->history()->execute(telar::gui::qt::HistoryController::Action::undo);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->rows()->rowCount(), 2, runtime_wait_ms);
      QVERIFY(!client_->history()->state().value(QStringLiteral("hidden")).toBool());
    }

    // Alt and a digit run that row of the page at once.
    [[qt::slot]] void historyQuickSelectRunsTheRow() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7QUICK_SECOND"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7QUICK_FIRST"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      openHistoryOn("gui-history-quick", entries, QStringLiteral("W7QUICK"));
      captureHistoryArtifact(QStringLiteral("05-quick-select-digits"));
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required history search fixture is missing");
      }

      search->forceActiveFocus();
      QKeyEvent second{QEvent::KeyPress, Qt::Key_2, Qt::AltModifier};

      QCoreApplication::sendEvent(search, &second);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo W7QUICK_SECOND")), runtime_wait_ms);
    }

    // A pinned command shows first, and runs from its pin.
    [[qt::slot]] void historyPinnedCommandsShowFirst() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7PINNED"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo W7PINOTHER"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
        if (const auto* pane = firstPane()) {
          client_->terminals()->input(pane->id, "\x15");
        }
      });

      openHistoryOn("gui-history-pin", entries, QStringLiteral("W7PIN"));
      client_->history()->select(1);
      QTRY_COMPARE(selectedHistoryCommand(), QStringLiteral("echo W7PINNED"));
      client_->history()->execute(telar::gui::qt::HistoryController::Action::pin);
      QTRY_COMPARE(client_->history()->state().value(QStringLiteral("pins")).toList().size(), 1);
      captureHistoryArtifact(QStringLiteral("06-pinned-commands-first"));
      client_->history()->search(QStringLiteral("W7PINOTHER"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("pins")).toList().isEmpty());
      client_->history()->search(QStringLiteral("W7PIN"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading(), runtime_wait_ms);
      client_->history()->usePin(0);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
      const auto* pane = firstPane();
      if (pane == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen, ScreenTextLayout::logical).contains(QLatin1StringView("echo W7PINNED")), runtime_wait_ms);
      // The pin goes, so the window's other cases find none.
      client_->terminals()->input(pane->id, "\x15");
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("W7PINNED"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      client_->history()->execute(telar::gui::qt::HistoryController::Action::pin);
      QTRY_VERIFY(client_->history()->state().value(QStringLiteral("pins")).toList().isEmpty());
    }

    // The highlight marks what matched beyond ASCII, in the dialog and under the prompt line.
    [[qt::slot]] void historyHighlightsNonAsciiMatches() {
      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7ÜBER_ÉCOLE"}};
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-unicode", entries, QStringLiteral("w7über_éc"));
      const auto matched = [&] {
        QString text;

        for (const auto* item : test::visualItems(*window_->contentItem(), QStringLiteral("historyMatch"))) {
          if (item->isVisible()) {
            text.append(item->property("text").toString());
          }
        }

        return text;
      };

      QTRY_VERIFY_WITH_TIMEOUT(matched().contains(QStringLiteral("Ü")) && matched().contains(QStringLiteral("É")), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("07-highlight-non-ascii"));
      // Under the prompt line, the bytes the runtime marked, whatever UTF-16 makes of the
      // characters before them: İ takes two, 𝒜 four.
      const auto runs = client_->history()->marked(QStringLiteral("İ 𝒜 ÉCOLE"), QVariantList{8, 11});
      QString marked;

      for (const auto& run : runs) {
        if (run.toMap().value(QStringLiteral("marked")).toBool()) {
          marked.append(run.toMap().value(QStringLiteral("text")).toString());
        }
      }

      QCOMPARE(marked, QStringLiteral("ÉC"));
    }

    // Runs `command` in the first pane and waits for `printed` on a line of its own.
    void runInFirstPane(const QString& command, const QString& printed) {
      const auto pane_id = firstPane()->id;

      client_->terminals()->input(pane_id, (command + QLatin1Char(0x0A)).toUtf8());
      QTRY_VERIFY_WITH_TIMEOUT(std::ranges::any_of(screenText(firstPane()->screen, ScreenTextLayout::logical).split(QLatin1Char('\n')), [&printed](const auto& line) {
        return line.trimmed() == printed;
      }),
          runtime_wait_ms);
    }

    // The value of the inspector's fact `label`; empty when it shows none.
    [[nodiscard]] QStringList inspectorFacts(const QString& label) const {
      QStringList texts;

      for (const auto& fact : client_->history()->inspection().value(QStringLiteral("facts")).toList()) {
        if (fact.toMap().value(QStringLiteral("label")).toString() == label) {
          texts.append(fact.toMap().value(QStringLiteral("text")).toString());
        }
      }

      return texts;
    }

    [[nodiscard]] QVariantMap historyRecordAt(int row) const {
      auto* rows = client_->history()->rows();

      return rows->data(rows->index(row, 0), ListModel::record_role).toMap();
    }

    [[nodiscard]] QStringList historyChipLabels() const {
      QStringList labels;

      for (const auto& chip : client_->history()->state().value(QStringLiteral("chips")).toList()) {
        labels.append(chip.toMap().value(QStringLiteral("label")).toString());
      }

      return labels;
    }

    // A command run while the panel is open shows in it at once: the runtime tells the window of
    // each change, long before the ages are told anew.
    [[qt::slot]] void historyShowsCommandsRecordedWhileOpen() {
      QVERIFY(terminalReady());
      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo W7LIVE_IMPORTED"}};
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-live", entries, QStringLiteral("W7LIVE"));
      client_->terminals()->input(firstPane()->id, "echo W7LIVE_RAN\n");
      QTRY_VERIFY_WITH_TIMEOUT(client_->history()->rows()->rowCount() == 2 && historyRecordAt(0).value(QStringLiteral("command")).toString() == QStringLiteral("echo W7LIVE_RAN"), runtime_wait_ms);
    }

    // The shell a command ran in, by its name, and the time it ran before narrow the search as
    // chips: a command imported hours ago ran in no shell the history knows, one just run ran in
    // the pane's, /bin/sh.
    [[qt::slot]] void historyShellAndUntilChipsNarrowTheRuns() {
      QVERIFY(terminalReady());
      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo X4SHELL_IMPORTED"}};
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });
      const auto commands = [this] {
        QStringList shown;

        for (int row = 0; row < client_->history()->rows()->rowCount(); ++row) {
          shown.append(historyRecordAt(row).value(QStringLiteral("command")).toString());
        }

        return shown;
      };

      openHistoryOn("gui-history-shell", entries, QStringLiteral("X4SHELL"));
      client_->terminals()->input(firstPane()->id, "echo X4SHELL_RAN\n");
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->rows()->rowCount(), 2, runtime_wait_ms);

      client_->history()->search(QStringLiteral("shell:sh X4SHELL"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands() == QStringList{QStringLiteral("echo X4SHELL_RAN")}, runtime_wait_ms);
      client_->history()->search(QStringLiteral("until:2099-12-31 X4SHELL"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands() == QStringList{QStringLiteral("echo X4SHELL_RAN")}, runtime_wait_ms);
      QCOMPARE(historyChipLabels(), (QStringList{QStringLiteral("shell:sh"), QStringLiteral("until:2099-12-31")}));
      captureHistoryArtifact(QStringLiteral("39-history-shell-until-chips"));
      client_->history()->removeChip(-1);
      client_->history()->removeChip(-1);
      client_->history()->search(QStringLiteral("shell:fish X4SHELL"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands().isEmpty(), runtime_wait_ms);
      client_->history()->removeChip(-1);
      client_->history()->search(QStringLiteral("until:-1h shell:sh X4SHELL"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands().isEmpty(), runtime_wait_ms);
      client_->history()->removeChip(-1);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands() == QStringList{QStringLiteral("echo X4SHELL_IMPORTED")}, runtime_wait_ms);
      QCOMPARE(historyChipLabels(), QStringList{QStringLiteral("until:-1h")});
    }

    // The person chooses how the query matches: typed as a chip, or stepped with Alt+M, and the
    // footer tells the mode the search matches with and the key that steps it.
    [[qt::slot]] void historyMatchModeIsTypedOrStepped() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(300), .command = "echo X4MODE_ab12"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(301), .command = "git X4MODE_cd"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });
      const auto commands = [this] {
        QStringList shown;

        for (int row = 0; row < client_->history()->rows()->rowCount(); ++row) {
          shown.append(historyRecordAt(row).value(QStringLiteral("command")).toString());
        }

        return shown;
      };
      const auto footer = [this] {
        const auto* range = window_->findChild<QQuickItem*>(QStringLiteral("historyRange"));

        return range == nullptr ? QString{} : range->property("text").toString();
      };
      const auto key = platform::usesCommandKey() ? QStringLiteral("⌥M ") : QStringLiteral("Alt+M ");

      openHistoryOn("gui-history-mode", entries, QStringLiteral("X4MODE"));
      QTRY_VERIFY_WITH_TIMEOUT(footer().endsWith(key + QStringLiteral("fuzzy")), runtime_wait_ms);

      client_->history()->search(QStringLiteral("mode:prefix echo X4MODE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands() == QStringList{QStringLiteral("echo X4MODE_ab12")}, runtime_wait_ms);
      QCOMPARE(historyChipLabels(), QStringList{QStringLiteral("mode:prefix")});
      client_->history()->search(QStringLiteral("mode:regex X4MODE_[a-z]+$"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands() == QStringList{QStringLiteral("git X4MODE_cd")}, runtime_wait_ms);
      QCOMPARE(historyChipLabels(), QStringList{QStringLiteral("mode:regex")});
      QTRY_VERIFY_WITH_TIMEOUT(footer().endsWith(key + QStringLiteral("regex")), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("38-history-match-mode-chip"));

      // Alt+M steps from regex back to fuzzy: the regex typed is now a fuzzy query.
      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));
      if (search == nullptr) {
        QFAIL("Required command search fixture is missing");
      }

      QKeyEvent step{QEvent::KeyPress, Qt::Key_M, Qt::AltModifier};

      QCoreApplication::sendEvent(search, &step);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && historyChipLabels() == QStringList{QStringLiteral("mode:fuzzy")}, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(footer().endsWith(key + QStringLiteral("fuzzy")), runtime_wait_ms);
      QCoreApplication::sendEvent(search, &step);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && historyChipLabels() == QStringList{QStringLiteral("mode:substring")}, runtime_wait_ms);
      client_->history()->search(QStringLiteral("X4MODE_c"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && commands() == QStringList{QStringLiteral("git X4MODE_cd")}, runtime_wait_ms);
      QVERIFY(footer().endsWith(key + QStringLiteral("substring")));
    }

    // A command that arrives on top of the rows shown, while the person looks at older ones,
    // leaves them as they are: the same rows on screen, in the same places, the same one selected.
    [[qt::slot]] void historyRowsStayPutWhenACommandArrivesOnTop() {
      verifyRowsStayPut("X4STAY", 30);
    }

    void verifyRowsStayPut(std::string_view prefix, std::size_t entry_count) {
      constexpr int selected_row = 20;
      std::vector<std::string> names(entry_count);
      std::vector<telar::ImportHistoryEntry> entries(entry_count);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      for (std::size_t index = 0; index < entries.size(); ++index) {
        names[index] = "echo " + std::string{prefix} + "_" + std::to_string(index);
        entries[index] = {.started_at_ms = recentMs(static_cast<std::int64_t>(index) + 500), .command = names[index]};
      }

      openHistoryOn(prefix, entries, QStringLiteral("sort:time %1_").arg(QString::fromUtf8(prefix)));
      auto* const results = window_->findChild<QQuickItem*>(QStringLiteral("historyResults"));
      if (results == nullptr) {
        QFAIL("Required history result view is missing");
      }

      // The rows' places once the selected card has opened: two looks a moment apart agree.
      const auto settled = [&] {
        QList<qreal> before;
        QList<qreal> after;

        for (const auto* item : test::visualItems(*results, QStringLiteral("historyResult"))) {
          before.append(item->mapToScene({}).y());
        }

        QTest::qWait(100);
        for (const auto* item : test::visualItems(*results, QStringLiteral("historyResult"))) {
          after.append(item->mapToScene({}).y());
        }

        return before == after;
      };

      client_->history()->select(selected_row);
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("selection")).toInt(), selected_row, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(settled(), runtime_wait_ms);
      const auto selected = selectedHistoryCommand();
      QHash<QString, QPointer<QQuickItem>> shown;
      QHash<QString, qreal> places;

      const auto view = results->mapRectToScene(results->boundingRect());
      const auto inside = [&view](const QQuickItem& item) {
        return view.contains(item.mapRectToScene(item.boundingRect()));
      };

      for (auto* item : test::visualItems(*results, QStringLiteral("historyResult"))) {
        const auto key = item->property("record").toMap().value(QStringLiteral("key")).toString();

        if (inside(*item)) {
          shown.insert(key, item);
          places.insert(key, item->mapToScene({}).y());
        }
      }

      QVERIFY(shown.size() > 3);
      const auto newest = "echo " + std::string{prefix} + "_NEWER";
      const telar::ds::Array newer{telar::ImportHistoryEntry{.started_at_ms = recentMs(600), .command = newest}};
      const auto expected_rows = static_cast<int>(std::min(entry_count + 1, std::size_t{application::history::HistoryLimits::page_entries}));

      importHistory(newer, std::string{prefix} + "-newer");
      QTRY_COMPARE_WITH_TIMEOUT(historyRecordAt(0).value(QStringLiteral("command")).toString(), QString::fromStdString(newest), runtime_wait_ms);
      QCOMPARE(client_->history()->rows()->rowCount(), expected_rows);
      QTRY_VERIFY_WITH_TIMEOUT(settled(), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("selection")).toInt(), selected_row + 1);
      QCOMPARE(selectedHistoryCommand(), selected);

      for (auto* item : test::visualItems(*results, QStringLiteral("historyResult"))) {
        const auto key = item->property("record").toMap().value(QStringLiteral("key")).toString();

        if (shown.contains(key)) {
          QVERIFY2(shown.value(key) == item, "a row shown before keeps its delegate");
          QCOMPARE(item->mapToScene({}).y(), places.value(key));
        }
      }
    }

    // A raw listing shows the runs around each match, which do not match, dimmed.
    [[qt::slot]] void historyRawListingShowsNeighbours() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(9'000'000), .command = "echo ZQRAWJX_FIRST"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(9'000'001), .command = "echo zq in between"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(9'000'002), .command = "echo ZQRAWJX_SECOND"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      importHistory(entries, "gui-history-raw");
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("ZQRAWJX"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
      client_->history()->toggle(QStringLiteral("raw"));
      const auto neighbour = [this](const QString& command) {
        for (int row = 0; row < client_->history()->rows()->rowCount(); ++row) {
          if (historyRecordAt(row).value(QStringLiteral("command")).toString() == command) {
            return historyRecordAt(row).value(QStringLiteral("neighbour")).toBool() ? 1 : 0;
          }
        }

        return -1;
      };

      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && neighbour(QStringLiteral("echo zq in between")) == 1, runtime_wait_ms);
      QCOMPARE(neighbour(QStringLiteral("echo ZQRAWJX_FIRST")), 0);
      QCOMPARE(neighbour(QStringLiteral("echo ZQRAWJX_SECOND")), 0);
      QVERIFY(historyChipLabels().contains(QStringLiteral("raw:3")));
      captureHistoryArtifact(QStringLiteral("14-raw-neighbours"));
      client_->history()->toggle(QStringLiteral("raw"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 2, runtime_wait_ms);
    }

    // The order flips between rank and time, and shows as a chip.
    [[qt::slot]] void historySortTogglesBetweenRankAndTime() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(200), .command = "echo W7SORT"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(201), .command = "echo W7SORxT"},
      };
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-sort", entries, QStringLiteral("W7SORT"));
      QCOMPARE(historyRecordAt(0).value(QStringLiteral("command")).toString(), QStringLiteral("echo W7SORT"));
      client_->history()->toggle(QStringLiteral("sort"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && historyChipLabels().contains(QStringLiteral("sort:time")) && historyRecordAt(0).value(QStringLiteral("command")).toString() == QStringLiteral("echo W7SORxT"), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("15-sort-chip"));
      client_->history()->toggle(QStringLiteral("sort"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && historyChipLabels().contains(QStringLiteral("sort:rank")) && historyRecordAt(0).value(QStringLiteral("command")).toString() == QStringLiteral("echo W7SORT"), runtime_wait_ms);
    }

    // The pane's commands and those from before it started are a scope of their own.
    [[qt::slot]] void historySessionScopeReadsThePaneAndBefore() {
      QVERIFY(terminalReady());
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      client_->commands()->execute(window_actions::Action::history);
      client_->history()->setFilters({{QStringLiteral("scope"), QStringLiteral("session")}});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->state().value(QStringLiteral("effectiveScope")).toString() == QStringLiteral("session"), runtime_wait_ms);
      QCOMPARE(client_->history()->state().value(QStringLiteral("scopeLabel")).toString(), QStringLiteral("Session"));
      captureHistoryArtifact(QStringLiteral("16-session-scope"));
    }

    // The inspector tells of the command's runs and of the commands run around it in its pane.
    [[qt::slot]] void historyInspectorTellsRunsAndContext() {
      QVERIFY(terminalReady());
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      runInFirstPane(QStringLiteral("echo W7CTX_BEFORE"), QStringLiteral("W7CTX_BEFORE"));
      runInFirstPane(QStringLiteral("echo W7STATS_RUN"), QStringLiteral("W7STATS_RUN"));
      runInFirstPane(QStringLiteral("echo W7CTX_AFTER"), QStringLiteral("W7CTX_AFTER"));
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("W7STATS_RUN"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      client_->history()->execute(HistoryController::Action::inspect);
      QTRY_VERIFY_WITH_TIMEOUT(!inspectorFacts(QStringLiteral("Runs")).isEmpty() && inspectorFacts(QStringLiteral("Before")).contains(QStringLiteral("echo W7CTX_BEFORE")) && inspectorFacts(QStringLiteral("Then")).contains(QStringLiteral("echo W7CTX_AFTER")), runtime_wait_ms);
      // The test's shell tells no status, so the inspector has no success rate to tell.
      QCOMPARE(inspectorFacts(QStringLiteral("Runs")), QStringList{QStringLiteral("1 run")});
      QVERIFY(waitForHistoryPresentation());
      captureHistoryArtifact(QStringLiteral("17-inspector-runs-context"));
    }

    // The inspector tells every run of the command as the runtime counts them, and a bar for the
    // runs of each of the last days, today the last.
    [[qt::slot]] void historyInspectorTellsEachDaysRuns() {
      constexpr std::int64_t two_seconds = 2'000'000'000;
      const auto at = [](int days_ago, int second) {
        return QDateTime{QDate::currentDate().addDays(-days_ago), QTime{0, 0, second}}.toMSecsSinceEpoch();
      };
      // Five runs three days ago, one yesterday and three today, the newest of them failed.
      std::vector<telar::ImportHistoryEntry> entries;

      for (int run = 0; run < 5; ++run) {
        entries.push_back({.started_at_ms = at(3, run + 1), .command = "echo X4STATS_DAILY", .exit_code = 0, .duration_ns = two_seconds});
      }

      entries.push_back({.started_at_ms = at(1, 1), .command = "echo X4STATS_DAILY", .exit_code = 0, .duration_ns = two_seconds});
      for (int run = 0; run < 3; ++run) {
        entries.push_back({.started_at_ms = at(0, run + 1), .command = "echo X4STATS_DAILY", .exit_code = run == 2 ? 1 : 0, .duration_ns = two_seconds});
      }

      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      importHistory(entries, "gui-history-daily");
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("X4STATS_DAILY"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == 1, runtime_wait_ms);
      client_->history()->execute(HistoryController::Action::inspect);
      QTRY_VERIFY_WITH_TIMEOUT(!inspectorFacts(QStringLiteral("Per day")).isEmpty(), runtime_wait_ms);
      QCOMPARE(inspectorFacts(QStringLiteral("Runs")), QStringList{QStringLiteral("9 runs")});
      QCOMPARE(inspectorFacts(QStringLiteral("Mean")), QStringList{QStringLiteral("2.0s")});
      QCOMPARE(inspectorFacts(QStringLiteral("Success")), QStringList{QStringLiteral("88% of 9")});
      QVERIFY(inspectorFacts(QStringLiteral("Last")).value(0).endsWith(QStringLiteral("exit 1")));
      QCOMPARE(inspectorFacts(QStringLiteral("Per day")), QStringList{QStringLiteral("··········█·▂▅  3 today")});
      QVERIFY(waitForHistoryPresentation());
      captureHistoryArtifact(QStringLiteral("40-history-inspector-per-day"));
    }

    // The card of a long command shows it in the shell's colours.
    [[qt::slot]] void historyCardShowsShellSyntax() {
      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "for f in W7SYNTAX_*; do\n  echo \"$f\" --verbose # each\ndone"}};
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      openHistoryOn("gui-history-syntax", entries, QStringLiteral("W7SYNTAX"));
      QTRY_VERIFY_WITH_TIMEOUT(test::visualItems(*window_->contentItem(), QStringLiteral("historySyntax")).size() > 3, runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("08-card-shell-syntax"));
    }

    [[qt::slot]] void historyLongCommands() {
      using Storage = application::history::HistoryLimits;
      constexpr std::size_t command_bytes = std::size_t{48} * 1024;
      constexpr auto cached_entries = Storage::command_cache_bytes / command_bytes;
      constexpr auto entry_count = cached_entries + 1;
      telar::ds::Array<std::string, entry_count> commands;
      telar::ds::Array<telar::ImportHistoryEntry, entry_count> entries{};

      for (std::size_t index = 0; index < entries.size(); ++index) {
        commands.atMut(index) = "echo GUI_LONG_COMMAND_" + std::to_string(index) + " ";
        commands.atMut(index).resize(command_bytes, 'x');
        entries.atMut(index) = {.started_at_ms = recentMs(static_cast<std::int64_t>(index) + 1), .command = commands[index]};
      }

      importHistory(entries, "gui-long-command");
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_LONG_COMMAND"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == static_cast<int>(entry_count), runtime_wait_ms);
      const auto last = client_->history()->rows()->data(client_->history()->rows()->index(static_cast<int>(cached_entries), 0), ListModel::record_role).toMap();

      QVERIFY(last.value(QStringLiteral("command")).toString().toUtf8().size() <= static_cast<qsizetype>(Storage::command_preview_bytes));
      client_->history()->select(static_cast<int>(cached_entries));
      QTRY_COMPARE_WITH_TIMEOUT(client_->history()->state().value(QStringLiteral("commandPhase")).toString(), QStringLiteral("ready"), runtime_wait_ms);
      QVERIFY(client_->history()->state().value(QStringLiteral("canSubmit")).toBool());

      auto* clipboard = QGuiApplication::clipboard();
      auto saved_clipboard = test::copyClipboard();

      const auto restore_clipboard = qScopeGuard([clipboard, saved = std::move(saved_clipboard)] mutable {
        clipboard->setMimeData(saved.release());
      });

      client_->history()->execute(HistoryController::Action::copy);
      const auto* const expected = std::ranges::find_if(commands, [&](const auto& command) {
        return toQString(command).startsWith(last.value(QStringLiteral("command")).toString());
      });

      QVERIFY(expected != commands.end());
      QCOMPARE(clipboard->text(), toQString(*expected));
      QCOMPARE(client_->history()->command(), toQString(*expected));
      const auto selected_card = [&] {
        const auto cards = test::visualItems(*window_->contentItem(), QStringLiteral("historyRow"));
        const auto found = std::ranges::find_if(cards, [](const auto* card) {
          return card->property("selected").toBool();
        });

        return found == cards.end() ? nullptr : *found;
      };

      QTRY_VERIFY_WITH_TIMEOUT(selected_card() != nullptr, runtime_wait_ms);
      const auto* card = selected_card();
      if (card == nullptr) {
        QFAIL("Required selected history card is missing");
      }

      QCOMPARE(card->property("commandText").toString(), toQString(*expected));
      QTRY_COMPARE_WITH_TIMEOUT(card->property("layout").toMap().value(QStringLiteral("more")).toInt(), static_cast<int>(application::history::HistoryCard::more_bound), runtime_wait_ms);
      const auto* results = window_->findChild<QQuickItem*>(QStringLiteral("historyResults"));
      if (results == nullptr) {
        QFAIL("Required history results viewport is missing");
      }

      constexpr qreal geometry_epsilon = 0.001;
      const auto card_is_visible = [&] {
        const auto top = card->mapToItem(results, QPointF{}).y();
        const auto bottom = card->mapToItem(results, QPointF{0, card->height()}).y();

        return top >= -geometry_epsilon && bottom <= results->height() + geometry_epsilon;
      };

      QTRY_VERIFY_WITH_TIMEOUT(card_is_visible(), runtime_wait_ms);
      captureHistoryArtifact(QStringLiteral("history-selected-command"));
      client_->history()->execute(HistoryController::Action::inspect);
      const auto* command_area = window_->findChild<QQuickItem*>(QStringLiteral("historyCommand"));

      QVERIFY(command_area != nullptr);
      QCOMPARE(command_area->property("text").toString(), toQString(*expected));
      captureHistoryArtifact(QStringLiteral("history-long-command"));
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void routedGoto() {
      const auto cleanup = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto stale_query = QStringLiteral("> stale query before routed goto");

      client_->commands()->execute(window_actions::Action::palette);
      client_->palette()->search(stale_query);
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);

      // Goto does not open over another prompt and leaves it as it was.
      peer.request(telar::ClientAction::client_open_goto, 1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{1}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("ClientPromptUnavailable"));
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QCOMPARE(client_->palette()->state().value(QStringLiteral("editorText")).toString(), stale_query);
      client_->commands()->execute(window_actions::Action::cancel);

      peer.request(telar::ClientAction::client_open_goto, 2);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QCOMPARE(peer.result().text, QString{});
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::palette);
      QCOMPARE(client_->palette()->state().value(QStringLiteral("mode")).toInt(), static_cast<int>(application::palette::PaletteMode::navigate));
      QCOMPARE(client_->palette()->state().value(QStringLiteral("editorText")).toString(), QStringLiteral("@"));
      QCOMPARE(client_->palette()->state().value(QStringLiteral("query")).toString(), QString{});
      QVERIFY(client_->palette()->state().value(QStringLiteral("count")).toInt() > 0);
      const auto* search = window_->findChild<NativeFormField*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(search->hasActiveFocus(), runtime_wait_ms);
      QCOMPARE(search->text(), QStringLiteral("@"));
      client_->commands()->execute(window_actions::Action::cancel);
      client_->commands()->execute(window_actions::Action::copy_mode);
      QVERIFY(client_->copy()->active());
      peer.request(telar::ClientAction::client_open_goto, 3);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("ClientPromptUnavailable"));
      QVERIFY(client_->copy()->active());
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none);
      QCOMPARE(peer.error(), QString{});
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void routedHistory() {
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::client_open_history, 2);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QCOMPARE(peer.result().text, QString{});
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QTRY_VERIFY_WITH_TIMEOUT(client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::cancel);
      QCOMPARE(peer.error(), QString{});
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void routedSidebarResize() {
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      constexpr std::int64_t maximum_width = 65535;

      peer.request(telar::ClientAction::sidebar_resize, 2, {}, maximum_width);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      constexpr std::int64_t minimum_width = 42;

      QVERIFY(peer.result().value >= minimum_width && peer.result().value < maximum_width);
      const auto width = peer.result().value;
      const auto visibility = peer.result().text;
      const QSignalSpy unchanged{client_->display(), &WindowDisplay::changed};

      QVERIFY(unchanged.isValid());
      peer.request(telar::ClientAction::sidebar_resize, 3, {}, width);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().value, width);
      QCOMPARE(peer.result().text, visibility);
      QCOMPARE(unchanged.count(), 0);
      peer.request(telar::ClientAction::sidebar_get, 4);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().value, width);
      constexpr std::uint64_t rejected_request = 5;

      peer.request(telar::ClientAction::sidebar_resize, rejected_request, {}, -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, rejected_request, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("InvalidWidth"));
      QCOMPARE(unchanged.count(), 0);
      QCOMPARE(peer.error(), QString{});
    }

    [[qt::slot]] void translucentWindowBackgroundPreservesColor() {
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      auto* background = window_->findChild<QQuickItem*>(QStringLiteral("workspaceBackground"));

      QVERIFY(background != nullptr);
      constexpr telar::ds::Array opacities{0.25, 0.75, 1.0, 0.25};
      constexpr int channel_tolerance = 2;

      for (const auto opacity : opacities) {
        const auto source = QStringLiteral("return {api_version=2,gui={window={background_opacity=%1}}}").arg(opacity).toUtf8();

        writeTestFile(path, source.constData());
        client_->loadConfiguration(path, {}, {});
        QCOMPARE(client_->status()->error(), QString{});
        QCOMPARE(window_->color(), QColor{Qt::transparent});
        const auto expected = client_->colors().value(QStringLiteral("workbenchBackground")).value<QColor>();

        QCOMPARE(background->property("color").value<QColor>(), expected);
        const auto capture = background->grabToImage(QSize{64, 64});

        QVERIFY(!capture.isNull());
        QTRY_VERIFY_WITH_TIMEOUT(!capture->image().isNull(), runtime_wait_ms);
        const auto actual = capture->image().pixelColor(0, 0);

        QVERIFY(std::abs(actual.alpha() - expected.alpha()) <= 1);
        QVERIFY(std::abs(actual.red() - expected.red()) <= channel_tolerance);
        QVERIFY(std::abs(actual.green() - expected.green()) <= channel_tolerance);
        QVERIFY(std::abs(actual.blue() - expected.blue()) <= channel_tolerance);
      }
    }

    [[qt::slot]] void independentSurfaceOpacityDoesNotStack() {
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      writeTestFile(path, "return {api_version=2,gui={window={background_opacity=1},opacity={topbar=0.2,sidebar=0.4,bottombar=0.6,workspace=0.8,pane=0.3}}}");
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto geometry = client_->display()->geometry();
      const auto sidebar = geometry.value(QStringLiteral("sidebar")).toRectF();
      const auto navigation = geometry.value(QStringLiteral("navigation")).toRectF();
      const auto status = geometry.value(QStringLiteral("status")).toRectF();
      const auto frame = window_->grabWindow();

      QVERIFY(!frame.isNull());
      // The opacities the configuration above gives each surface.
      constexpr qreal topbar_opacity = 0.2;
      constexpr qreal sidebar_opacity = 0.4;
      constexpr qreal bottombar_opacity = 0.6;
      constexpr qreal workspace_opacity = 0.8;
      constexpr qreal pane_opacity = 0.3;
      // Samples sit this far inside a surface's edge, clear of its border.
      constexpr qreal edge_inset = 2.0;
      const auto verify = [&](QPointF logical, double opacity) {
        const auto position = (logical * window_->devicePixelRatio()).toPoint();
        const auto actual = frame.pixelColor(position).alphaF();

        QVERIFY2(std::abs(actual - opacity) <= 1.0 / 255, qPrintable(QStringLiteral("At %1,%2: alpha %3, expected %4").arg(logical.x()).arg(logical.y()).arg(actual).arg(opacity)));
      };

      verify({window_->width() - edge_inset, navigation.bottom() - edge_inset}, topbar_opacity);
      verify({sidebar.right() - edge_inset, sidebar.bottom() - edge_inset}, sidebar_opacity);
      verify({window_->width() - edge_inset, status.bottom() - edge_inset}, bottombar_opacity);
      // The sidebar runs the full height and the bottom bar starts at its right edge,
      // so the workspace shows just above the bottom bar.
      verify({sidebar.right() + 4, status.top() - edge_inset}, workspace_opacity);
      const auto backgrounds = test::visualItems(*window_->contentItem(), QStringLiteral("paneTerminalBackground"));

      QVERIFY(!backgrounds.isEmpty());
      for (const auto* background : backgrounds) {
        verify(background->mapToScene({background->width() - edge_inset, background->height() - edge_inset}), pane_opacity);
      }

      captureArtifact(QStringLiteral("chrome-independent-opacity"));
    }

    [[qt::slot]] void appearanceChangesPreserveInputAndLayout() {
      const telar::gui::test::AppearanceFixture appearance;
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, "return {api_version=2,theme='terminal',gui={window={background_opacity=0.75}},client={prefix='ctrl+a',appearance={light={colors={text='#010203',accent='#040506',panel_bg='#070809'}}},keybindings={telar.bind({'s'},telar.action.toggle_sidebar())}}}");
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      telar::gui::test::AppearanceFixture::set(Qt::ColorScheme::Unknown);
      auto* terminal = terminalIn(window_->contentItem());

      QVERIFY(terminal != nullptr);
      terminal->forceActiveFocus();
      constexpr qreal retained_width = 317;

      client_->display()->setSidebarWidth(retained_width);
      const auto before_width = client_->display()->sidebarWidth();
      const auto visible = client_->display()->sidebarVisible();
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;

      telar::qt::test::keyClick(window_, Qt::Key_A, control);
      telar::gui::test::AppearanceFixture::set(Qt::ColorScheme::Light);
      const QColor light_text{1, 2, 3};

      QCOMPARE(client_->colors().value(QStringLiteral("foreground")).value<QColor>(), light_text);
      constexpr auto panel_rgb = 0x070809;

      QCOMPARE(client_->colors().value(QStringLiteral("panelBackground")).value<QColor>(), QColor{Qt::transparent});
      QCOMPARE(client_->colors().value(QStringLiteral("panel_bg")).value<QColor>(), QColor::fromRgb(panel_rgb));
      QCOMPARE(client_->display()->sidebarWidth(), before_width);
      telar::qt::test::keyClick(window_, Qt::Key_S);
      QCOMPARE(client_->display()->sidebarVisible(), !visible);
      telar::gui::test::AppearanceFixture::set(Qt::ColorScheme::Dark);
      QCOMPARE(client_->display()->sidebarVisible(), !visible);
      QCOMPARE(client_->display()->sidebarWidth(), before_width);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void sidebarLayoutLeavesTheConfigurationAlone() {
      const auto visible = client_->display()->sidebarVisible();
      const auto width = client_->display()->sidebarWidth();
      const auto collapsed = client_->display()->workspaceListCollapsed();
      const auto restore = qScopeGuard([this, visible, width, collapsed] {
        if (client_->display()->sidebarVisible() != visible) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }

        if (client_->display()->workspaceListCollapsed() != collapsed) {
          client_->commands()->execute(window_actions::Action::toggle_workspace_list);
        }

        client_->display()->setSidebarWidth(width);
      });

      if (!visible) {
        client_->commands()->execute(window_actions::Action::toggle_sidebar);
      }

      // The fonts, the theme and the mods stay; only what is laid out around the sidebar moves.
      const QSignalSpy configuration{client_.get(), &ApplicationController::configurationChanged};
      const QSignalSpy sidebar{client_->display(), &WindowDisplay::changed};
      const auto terminal = [this] {
        return client_->display()->geometry().value(QStringLiteral("terminal")).toRectF().width();
      };

      const auto terminal_width = terminal();
      constexpr qreal widened = 40;

      client_->display()->setSidebarWidth(client_->display()->sidebarWidth() + widened);
      QVERIFY(terminal() < terminal_width);
      client_->commands()->execute(window_actions::Action::toggle_workspace_list);
      QCOMPARE(client_->display()->workspaceListCollapsed(), !collapsed);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QVERIFY(!client_->display()->sidebarVisible());
      QVERIFY(terminal() > terminal_width);
      QVERIFY(sidebar.count() >= 3);
      QCOMPARE(configuration.count(), 0);
    }

    [[qt::slot]] void newTabsRecoverTheFullGridAfterNestedSplits() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const TabRestorePoint before{.count = client_->tabs()->rows()->rowCount(), .pane_id = firstPane()->id};
      const auto restore = qScopeGuard([this, before] {
        closeExtraTabs(before.count);
      });

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), before.count + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != before.pane_id, runtime_wait_ms);
      const auto bounds = client_->display()->geometry().value(QStringLiteral("terminal")).toRectF();
      const auto resolved = client_->display()->resolveFont(window_->devicePixelRatio());
      const TerminalGrid grid{.cell_width_px = resolved.grid.width, .cell_height_px = resolved.grid.height, .scale = window_->devicePixelRatio()};
      // The rows the workbench lays out: all but the half column it keeps at its foot.
      const auto foot = std::min(resolved.grid.width, resolved.grid.height) / (2 * window_->devicePixelRatio());
      const auto full = grid.fit(bounds.width(), bounds.height() - foot);

      QVERIFY(full.hasValue());
      constexpr std::uint16_t border_cells = 2;
      // Over its rows a pane has its header, and under them no row of its own.
      const auto vertical_chrome = static_cast<std::uint16_t>(std::ceil(ChromeMetrics::logical_pane_header * window_->devicePixelRatio() / resolved.grid.height));
      const auto single_columns = full->cols - border_cells;
      const auto single_rows = full->rows - vertical_chrome;

      QTRY_COMPARE_WITH_TIMEOUT(firstPane()->screen.columns(), single_columns, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(firstPane()->screen.rows(), single_rows, runtime_wait_ms);
      const auto source_id = firstPane()->id;

      client_->commands()->execute(window_actions::Action::split_horizontal);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      const auto gutter = static_cast<std::uint16_t>(client_->configuration().pane_gaps);
      const auto first_outer_columns = (full->cols - gutter) / 2;
      const auto second_outer_columns = full->cols - gutter - first_outer_columns;

      QTRY_COMPARE_WITH_TIMEOUT(client_->pane(source_id)->screen.columns(), first_outer_columns - border_cells, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->pane(source_id)->screen.rows(), full->rows - vertical_chrome, runtime_wait_ms);
      const auto second_record = client_->panes()->rows()->data(client_->panes()->rows()->index(1, 0), ListModel::record_role).toMap();
      const auto second_id = second_record.value(QStringLiteral("key")).toString().toULongLong();

      QTRY_COMPARE_WITH_TIMEOUT(client_->pane(second_id)->screen.columns(), second_outer_columns - border_cells, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->pane(second_id)->screen.rows(), full->rows - vertical_chrome, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::split_vertical);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 3, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), before.count + 2, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != source_id, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(firstPane()->screen.columns(), single_columns, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(firstPane()->screen.rows(), single_rows, runtime_wait_ms);
      const auto expected = QStringLiteral("GUI_WORKBENCH_SIZE %1 %2").arg(single_rows).arg(single_columns);

      client_->terminals()->input(firstPane()->id, "printf 'GUI_WORKBENCH_SIZE '; stty size\r");
      QTRY_VERIFY2_WITH_TIMEOUT(screenText(firstPane()->screen).contains(expected), qPrintable(screenText(firstPane()->screen)), runtime_wait_ms);
      QCOMPARE(firstPane()->size.cell_width_px, full->cell_width_px);
      QCOMPARE(firstPane()->size.cell_height_px, full->cell_height_px);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void zoomCapsuleSwitchesHiddenPanesAndRestoresTiling() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const TabRestorePoint before{.count = client_->tabs()->rows()->rowCount(), .pane_id = firstPane()->id};
      const auto restore = qScopeGuard([this, before] {
        closeTemporaryTab(before);
      });

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), before.count + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto source_id = firstPane()->id;

      client_->commands()->execute(window_actions::Action::split_horizontal);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::fullscreen);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      const auto entries = [&] {
        return telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("fullscreenPaneEntry"));
      };

      QTRY_COMPARE_WITH_TIMEOUT(entries().size(), 2, runtime_wait_ms);
      const QQuickItem* hidden = nullptr;

      for (const auto* entry : entries()) {
        const auto data = entry->property("entry").toMap();
        if (data.value(QStringLiteral("key")).toString() == QString::number(source_id)) {
          QVERIFY(!data.value(QStringLiteral("focused")).toBool());
          hidden = entry;
        }
      }

      if (hidden == nullptr) {
        QFAIL("Required hidden pane entry is missing");
      }

      QVERIFY(hidden->isVisible());
      const auto* terminal = terminalIn(window_->contentItem());
      if (terminal == nullptr) {
        QFAIL("Required terminal fixture is missing");
      }

      // The selectors live in the pane's header, above its content.
      QVERIFY(hidden->mapToScene({0, hidden->height()}).y() <= terminal->mapToScene({0, 0}).y());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, hidden->mapToScene({hidden->width() / 2, hidden->height() / 2}).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(firstPane()->id, source_id, runtime_wait_ms);
      QCOMPARE(client_->panes()->rows()->rowCount(), 1);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && entries().size() == 2, runtime_wait_ms);
      const auto leave = [&] -> const QQuickItem* {
        for (const auto* action : telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("paneAction"))) {
          if (action->isVisible() && action->property("modelData").toMap().value(QStringLiteral("label")).toString() == QLatin1StringView("Restore panes")) {
            return action;
          }
        }

        return nullptr;
      };

      QTRY_VERIFY_WITH_TIMEOUT(leave() != nullptr, runtime_wait_ms);
      const auto* button = leave();

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, button->mapToScene({button->width() / 2, button->height() / 2}).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(entries().isEmpty(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    // Reports `title` for the agent in pane `pane_id` through the runtime's command line.
    void reportAgentTitle(std::uint64_t pane_id, const QString& title) {
      QProcess title_report;

      title_report.start(runtime_.program(), {QStringLiteral("agent"), QStringLiteral("report-title"), QString::number(pane_id), title, QStringLiteral("--socket"), socket_});
      QVERIFY(title_report.waitForFinished(runtime_wait_ms));
      QCOMPARE(title_report.exitCode(), 0);
    }

    [[qt::slot]] void attentionRingsFollowUnfocusedAttachedPanes() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const TabRestorePoint before{.count = client_->tabs()->rows()->rowCount(), .pane_id = firstPane()->id};
      const auto original_window_size = window_->size();
      const auto restore = qScopeGuard([this, before, original_window_size] {
        window_->resize(original_window_size);
        closeTemporaryTab(before);
      });

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), before.count + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != before.pane_id, runtime_wait_ms);
      const auto source_id = firstPane()->id;
      const telar::gui::features::workbench::PaneAttentionKey attachment{.pane_id = source_id, .attachment_generation = firstPane()->attachment_generation};
      const QPointer<TerminalItem> source_terminal{terminalIn(window_->contentItem())};

      QVERIFY(source_terminal != nullptr);
      client_->commands()->execute(window_actions::Action::split_horizontal);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      const QPointer<TerminalItem> other_terminal{focusedTerminalBeside(*window_, *source_terminal)};

      QVERIFY(other_terminal != nullptr);
      const auto other_id = other_terminal->paneIdentity();
      const auto report = QStringLiteral("stty -echo; %1 --report-blocked %2 %3 %4\r").arg(shellLiteral(QCoreApplication::applicationFilePath()), shellLiteral(socket_)).arg(source_id).arg(firstPane()->generation);

      client_->terminals()->input(source_id, report.toUtf8());
      QTRY_VERIFY2_WITH_TIMEOUT(screenText(client_->pane(source_id)->screen, ScreenTextLayout::logical).contains(QStringLiteral("GUI_ATTENTION_READY")), qPrintable(screenText(client_->pane(source_id)->screen)), runtime_wait_ms);
      reportAgentTitle(source_id, QStringLiteral("Visual state check"));
      QVERIFY(!QTest::currentTestFailed());
      // The header names the program and, beside it, what the agent reports.
      const auto captions = test::visualItems(*source_terminal->parentItem()->parentItem(), QStringLiteral("paneProgram"));
      const auto contexts = test::visualItems(*source_terminal->parentItem()->parentItem(), QStringLiteral("paneContext"));

      QCOMPARE(captions.size(), 1);
      QCOMPARE(contexts.size(), 1);
      QTRY_COMPARE_WITH_TIMEOUT(captions.front()->property("text").toString(), QStringLiteral("gui-quick-test"), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(contexts.front()->property("text").toString(), QStringLiteral("Visual state check"), runtime_wait_ms);
      const auto rings = [&] {
        return telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("paneAttentionRing"));
      };

      QTRY_VERIFY2_WITH_TIMEOUT(rings().size() == 1, qPrintable(screenText(client_->pane(source_id)->screen)), runtime_wait_ms);
      QCOMPARE(telar::gui::qt::paneAttentionKey(rings().front()->property("attachment")).valueOr(telar::gui::features::workbench::PaneAttentionKey{}), attachment);
      QTRY_COMPARE_WITH_TIMEOUT(rings().front()->property("alpha").toDouble(), 1, runtime_wait_ms);
      captureArtifact(QStringLiteral("chrome-attention"));
      const QPointer<QQuickItem> retired{rings().front()};

      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(source_id));
      QTRY_VERIFY_WITH_TIMEOUT(source_terminal->hasActiveFocus(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(rings().isEmpty() && retired.isNull(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      captureArtifact(QStringLiteral("question-focused"));
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(other_id));
      QTRY_COMPARE_WITH_TIMEOUT(rings().size(), 1, runtime_wait_ms);
      QCOMPARE(telar::gui::qt::paneAttentionKey(rings().front()->property("attachment")).valueOr(telar::gui::features::workbench::PaneAttentionKey{}), attachment);

      QTRY_COMPARE_WITH_TIMEOUT(rings().front()->property("alpha").toDouble(), 1, runtime_wait_ms);
      captureArtifact(QStringLiteral("question-unfocused"));
      // The header words no state: the tile carries it as a dot in the state's color.
      const auto states = test::visualItems(*source_terminal->parentItem()->parentItem(), QStringLiteral("applicationStatus"));

      QCOMPARE(states.size(), 1);
      QCOMPARE(states.front()->parentItem()->property("statusColor").toString(), QStringLiteral("yellow"));
      client_->terminals()->input(source_id, "ready\r");
      QTRY_COMPARE_WITH_TIMEOUT(states.front()->parentItem()->property("statusColor").toString(), QStringLiteral("green"), runtime_wait_ms);
      QCOMPARE(contexts.front()->property("text").toString(), QStringLiteral("Visual state check"));
      QTRY_VERIFY_WITH_TIMEOUT(rings().isEmpty(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      captureArtifact(QStringLiteral("ready-unfocused"));
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(source_id));
      QTRY_VERIFY_WITH_TIMEOUT(source_terminal->hasActiveFocus(), runtime_wait_ms);
      captureArtifact(QStringLiteral("ready-focused"));
      constexpr int wide_window_width = 1600;

      window_->resize(wide_window_width, original_window_size.height());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(source_terminal != nullptr && other_terminal != nullptr);
      captureArtifact(QStringLiteral("ready-focused-wide"));
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(other_id));
      QTRY_VERIFY_WITH_TIMEOUT(other_terminal->hasActiveFocus(), runtime_wait_ms);
      captureArtifact(QStringLiteral("ready-unfocused-wide"));
      client_->terminals()->input(source_id, "question\r");
      QTRY_COMPARE_WITH_TIMEOUT(states.front()->parentItem()->property("statusColor").toString(), QStringLiteral("yellow"), runtime_wait_ms);
      QCOMPARE(contexts.front()->property("text").toString(), QStringLiteral("Visual state check"));
      QTRY_COMPARE_WITH_TIMEOUT(rings().size(), 1, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(rings().front()->property("alpha").toDouble(), 1, runtime_wait_ms);
      captureArtifact(QStringLiteral("question-unfocused-wide"));
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(source_id));
      QTRY_VERIFY_WITH_TIMEOUT(source_terminal->hasActiveFocus() && rings().isEmpty(), runtime_wait_ms);
      captureArtifact(QStringLiteral("question-focused-wide"));
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(other_id));
      QTRY_VERIFY_WITH_TIMEOUT(other_terminal->hasActiveFocus(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::fullscreen);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(rings().isEmpty(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::fullscreen);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(rings().size(), 1, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredCommandsOpenAndCloseTheirOwnTabs() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const TabRestorePoint before{.count = client_->tabs()->rows()->rowCount(), .pane_id = firstPane()->id};
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local function command(marker,label,argument)
        return telar.action.command_tab{label=label,command={'/bin/sh','-c',
          [[printf 'GUI_COMMAND_%s:%s:%s\n' "$2" "$PWD" "$1"; IFS= read -r line]],
          'telar-command',argument,marker}}
      end
      local n=0
      return {api_version=2,client={keybindings={
        telar.bind_global({'alt+s'},command('STATIC','command-static','quoted "中" $HOME $(printf IGNORED)')),
        telar.bind_global({'alt+c'},function()
          n=n+1;return {command('CALLBACK','command-callback','callback '..n),telar.action.toggle_sidebar()}
        end)}}}
    )");
      const auto restore = qScopeGuard([this, before] {
        client_->loadConfiguration({}, {}, {});
        client_->roster()->configureLaunch(directory_.path(), {QStringLiteral("/bin/sh")}, true);
        closeExtraTabs(before.count);
      });

      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), before.count + 1, runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(terminalReady() && firstPane()->id != before.pane_id, qPrintable(QStringLiteral("pane=%1 before=%2 tabs=%3 error=%4").arg(firstPane() == nullptr ? 0 : firstPane()->id).arg(before.pane_id).arg(client_->tabs()->rows()->rowCount()).arg(client_->status()->error())), runtime_wait_ms);
      QTRY_VERIFY2_WITH_TIMEOUT(!firstPane()->cwd.empty(), qPrintable(QStringLiteral("pane=%1 frame=%2 attached=%3 error=%4").arg(firstPane()->id).arg(firstPane()->screen.frameId()).arg(firstPane()->attached).arg(client_->status()->error())), runtime_wait_ms);
      const auto source_id = firstPane()->id;
      const auto source_directory = toQString(firstPane()->cwd);
      const auto count = client_->tabs()->rows()->rowCount();
      const QTemporaryDir fallback;

      client_->roster()->configureLaunch(fallback.path(), {QStringLiteral("/bin/sh")}, true);

      struct CommandCase {
        Qt::Key key;
        const char* label;
        const char* marker;
        const char* argument;
      };

      constexpr auto cases = telar::ds::Array<CommandCase, 3>{
          {
              {.key = Qt::Key_S, .label = "command-static", .marker = "STATIC", .argument = "quoted \"中\" $HOME $(printf IGNORED)"},
              {.key = Qt::Key_C, .label = "command-callback", .marker = "CALLBACK", .argument = "callback 1"},
              {.key = Qt::Key_C, .label = "command-callback", .marker = "CALLBACK", .argument = "callback 2"},
          },
      };

      for (const auto& command : cases) {
        auto* terminal = terminalIn(window_->contentItem());

        QVERIFY(terminal != nullptr);
        terminal->forceActiveFocus();
        // macOS hands an Option dead key to the input method unless the focus item refuses it.
        QVERIFY(terminal->inputMethodQuery(Qt::ImEnabled).toBool());
        QKeyEvent override{QEvent::ShortcutOverride, command.key, Qt::AltModifier, QString{}};

        QCoreApplication::sendEvent(window_, &override);
        QVERIFY(override.isAccepted());
        QVERIFY(!terminal->inputMethodQuery(Qt::ImEnabled).toBool());
        const QPointer guarded{terminal};

        telar::qt::test::keyPress(window_, command.key, Qt::AltModifier);
        QVERIFY(guarded.isNull() || guarded->inputMethodQuery(Qt::ImEnabled).toBool());
        telar::qt::test::keyRelease(window_, command.key, Qt::AltModifier);
        QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), count + 1, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != source_id, runtime_wait_ms);
        const auto expected = QStringLiteral("GUI_COMMAND_%1:%2:%3").arg(QString::fromUtf8(command.marker), source_directory, QString::fromUtf8(command.argument));

        QTRY_VERIFY2_WITH_TIMEOUT(screenText(firstPane()->screen).remove(QLatin1Char('\n')).contains(expected), qPrintable(screenText(firstPane()->screen)), runtime_wait_ms);
        const auto tab = client_->tabs()->rows()->data(client_->tabs()->rows()->index(count, 0), ListModel::record_role).toMap();

        QCOMPARE(tab.value(QStringLiteral("label")).toString(), QString::fromUtf8(command.label));
        client_->terminals()->input(firstPane()->id, "quit\r");
        QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), count, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == source_id, runtime_wait_ms);
      }

      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void routedPluginOverrides() {
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration({}, {}, {});
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      std::uint64_t next_request = 2;
      const auto request = [&](telar::ClientAction action, std::string_view text) {
        const auto id = next_request++;

        peer.request(action, id, text);

        return id;
      };

      auto id = request(telar::ClientAction::plugin_disable, "example");

      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, id, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("ConfigurationNotLoaded"));
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      QVERIFY(QDir{directory.path()}.mkdir(QStringLiteral("example")));
      writeTestFile(directory.filePath(QStringLiteral("example/plugin.json")), R"({"api_version":1,"id":"sample","version":"1","entry":"main.lua","source":{"url":"fixture","revision":"1"},"actions":["run"],"capabilities":[]})");
      writeTestFile(directory.filePath(QStringLiteral("example/main.lua")), "return {actions={run=function() return nil end}}");
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = "return {api_version=2,plugins={{path='example'}},client={keybindings={telar.bind({'x'},{kind='plugin',plugin='sample',action='run'}),telar.bind({'y'},'toggle-sidebar')}}}";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {}, directory.filePath(QStringLiteral("trust.json")));
      QCOMPARE(client_->status()->error(), QString{});
      QString metadata;
      const auto wait_enabled = [&](bool expected) {
        telar::ds::Option<std::uint64_t> pending;

        return QTest::qWaitFor([&] {
          if (!pending) {
            pending = request(telar::ClientAction::plugin_get, "example");

            return false;
          }

          if (peer.result().request_id != *pending) {
            return false;
          }

          pending.reset();
          if (peer.result().status != telar::ClientCommandStatus::applied) {
            return false;
          }

          metadata = peer.result().text;
          const auto text = metadata.toUtf8();
          const auto root = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});
          bool matched = false;

          test::requiredJsonField(root, "entries").eachElement([&](const telar::runtime::JsonValue& entry) {
            matched = test::requiredJsonField(entry, "enabled").boolean() == expected && test::requiredJsonField(entry, "requested_enabled").boolean() == expected;
          });

          return matched;
        },
            runtime_wait_ms);
      };

      QVERIFY2(wait_enabled(true), qPrintable(metadata));
      id = request(telar::ClientAction::plugin_disable, "sample");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, id, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QVERIFY2(wait_enabled(false), qPrintable(metadata));
      id = request(telar::ClientAction::plugin_enable, "sample");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, id, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("PluginNotConfigured"));
      id = request(telar::ClientAction::plugin_enable, "example");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, id, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QVERIFY2(wait_enabled(true), qPrintable(metadata));
      QFile retained{path};

      QVERIFY(retained.open(QIODevice::ReadOnly));
      QCOMPARE(retained.readAll(), QByteArray{configuration});
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void routedPluginWorker() {
      const auto program = QStandardPaths::findExecutable(QString::fromUtf8(system::runtime_endpoint::program().view()));

      QVERIFY(!program.isEmpty());
      QCOMPARE(QFileInfo{program}.canonicalFilePath(), QFileInfo{qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME")}.canonicalFilePath());
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      QVERIFY(QDir{directory.path()}.mkdir(QStringLiteral("example")));
      const auto package = directory.filePath(QStringLiteral("example"));

      writeTestFile(package + QStringLiteral("/plugin.json"), R"({"api_version":1,"id":"sample","version":"1","entry":"main.lua","source":{"url":"fixture","revision":"1"},"actions":["toggle","denied"],"capabilities":["runtime.control"]})");
      writeTestFile(package + QStringLiteral("/main.lua"), "local t=require('telar');return {actions={toggle=function()return t.action.toggle_sidebar()end,denied=function()return {t.action.toggle_sidebar(),t.action.new_tab()}end}}");
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = "return {api_version=2,plugins={{path='example'}},client={keybindings={telar.bind_global({'alt+s'},telar.action.plugin{plugin='sample',action='toggle'}),telar.bind_global({'alt+c'},function() return telar.action.plugin{plugin='sample',action='toggle'} end)}}}";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {}, directory.filePath(QStringLiteral("trust.json")));
      QCOMPARE(client_->status()->error(), QString{});
      QTRY_VERIFY_WITH_TIMEOUT(client_->display()->sidebarVisible(), runtime_wait_ms);
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      enum class Request : std::uint16_t {
        toggle = 20'000,
        denied,
      };

      const auto toggle_request = static_cast<std::uint64_t>(Request::toggle);

      peer.request(telar::ClientCommand{.request_id = toggle_request, .action = telar::ClientAction::plugin_run, .target_id = telar::runtime::plugins::stableId("toggle"), .text = "sample"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, toggle_request, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_VERIFY2_WITH_TIMEOUT(!client_->display()->sidebarVisible(), qPrintable(client_->status()->error()), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});

      const auto tabs = client_->tabs()->rows()->rowCount();
      const auto denied_request = static_cast<std::uint64_t>(Request::denied);

      peer.request(telar::ClientCommand{.request_id = denied_request, .action = telar::ClientAction::plugin_run, .target_id = telar::runtime::plugins::stableId("denied"), .text = "example"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, denied_request, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_COMPARE_WITH_TIMEOUT(client_->status()->error(), QStringLiteral("CapabilityNotGranted"), runtime_wait_ms);
      QVERIFY(!client_->display()->sidebarVisible());
      QCOMPARE(client_->tabs()->rows()->rowCount(), tabs);

      telar::qt::test::keyClick(window_, Qt::Key_S, Qt::AltModifier);
      QTRY_VERIFY2_WITH_TIMEOUT(client_->display()->sidebarVisible(), qPrintable(client_->status()->error()), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->status()->error(), QString{}, runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_C, Qt::AltModifier);
      QTRY_VERIFY2_WITH_TIMEOUT(!client_->display()->sidebarVisible(), qPrintable(client_->status()->error()), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_S, Qt::AltModifier);
      QTRY_VERIFY2_WITH_TIMEOUT(client_->display()->sidebarVisible(), qPrintable(client_->status()->error()), runtime_wait_ms);
      verifyReloadWhilePluginPoolBusy(peer, denied_request + 1, path, directory.filePath(QStringLiteral("trust.json")));
      QVERIFY(!QTest::currentTestFailed());
      auto barrier_request = denied_request + 1;

      QTRY_VERIFY_WITH_TIMEOUT(([&] {
        if (peer.result().request_id != barrier_request) {
          return false;
        }
        if (peer.result().status == telar::ClientCommandStatus::admitted && barrier_request > denied_request + 1) {
          return true;
        }
        peer.request(telar::ClientCommand{.request_id = ++barrier_request, .action = telar::ClientAction::plugin_run, .target_id = telar::runtime::plugins::stableId("denied"), .text = "sample"});
        return false;
      })(),
          runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->status()->error(), QStringLiteral("CapabilityNotGranted"), runtime_wait_ms);
      QVERIFY(client_->display()->sidebarVisible());
      QCOMPARE(client_->tabs()->rows()->rowCount(), tabs);
      QFile retained{path};

      QVERIFY(retained.open(QIODevice::ReadOnly));
      QCOMPARE(retained.readAll(), QByteArray{configuration});
    }

    // A toggle admitted while the plugin worker's pool is busy, then a reload, leaves the reload
    // clean and the sidebar as it was.
    void verifyReloadWhilePluginPoolBusy(CommandPeer& peer, std::uint64_t stale_request, const QString& path, const QString& trust) {
      auto& pool = *QThreadPool::globalInstance();
      const int previous_threads = pool.maxThreadCount();

      pool.setMaxThreadCount(1);
      QSemaphore started;
      QSemaphore resume;
      const auto restore_pool = qScopeGuard([&] {
        resume.release();
        pool.waitForDone();
        pool.setMaxThreadCount(previous_threads);
      });

      pool.start([&] {
        started.release();
        resume.acquire();
      });

      started.acquire();
      peer.request(telar::ClientCommand{.request_id = stale_request, .action = telar::ClientAction::plugin_run, .target_id = telar::runtime::plugins::stableId("toggle"), .text = "sample"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, stale_request, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      client_->loadConfiguration(path, {}, {}, trust);
      QCOMPARE(client_->status()->error(), QString{});
      QVERIFY(client_->display()->sidebarVisible());
    }

    [[qt::slot]] void configuredBarsAndPanels() {
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      QVERIFY(!application::terminal::links::LinkTarget::fromUri("https://").hasValue());
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      local ui = t.ui
      return {api_version=2,client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('usage'))},
        bars={bottom={
          left=t.bar.static(ui.group({on_click=t.action.open_panel('usage'),tooltip=ui.text('Details'),ui.label('Daily λ'),ui.badge({text='C++'}),ui.mark('telar')})),
          center=t.bar.tabs(),
          right=t.bar.command({command={'/usr/bin/printf','%s','á λ'},every_ms=60000}),
        },top={right=t.bar.dynamic({every_ms=60000,render=function(ctx) return ui.clock('%H:%M') end})}},
        panels={usage=t.panel({title='Usage',render=function(ctx) return {
          ui.heading('Usage λ'),ui.meter_row({label='Session',value=0.5}),
          ui.meter_row({label='Daily quota λ',detail='Resets tomorrow',value=0.75,marker=0.9}),
          ui.text(string.rep('Daily task details remain available. ',8)),
          ui.callout({text='Status λ',detail='Ready',icon='telar_mark',button=ui.button({text='Dismiss',action=t.action.close_panel(),url='https://'})}),
          ui.actions({ui.button({text='Close',action=t.action.close_panel()})}),
        } end})},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto slot = [&](const char* name) {
        return client_->components()->bars().value(QString::fromLatin1(name)).toMap();
      };

      QTRY_COMPARE_WITH_TIMEOUT(slot("center").value(QStringLiteral("kind")).toString(), QStringLiteral("tabs"), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(slot("right").value(QStringLiteral("nodes")).toList().size(), 1, runtime_wait_ms);
      QCOMPARE(slot("right").value(QStringLiteral("nodes")).toList().first().toMap().value(QStringLiteral("text")).toString().toUtf8(), QByteArray::fromHex("c3a120cebb"));
      QCOMPARE(slot("right").value(QStringLiteral("error")).toString(), QString{});
      auto* motion = window_->findChild<ModalRevealLayout*>(QStringLiteral("componentPanelMotion"));

      QVERIFY(motion != nullptr);
      QList<qreal> entrance_samples;
      const QObject entrance_observer;

      QObject::connect(motion, &ModalRevealLayout::frameChanged, &entrance_observer, [&] {
        entrance_samples.append(motion->reveal());
      });

      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("nodes")).toList().size(), 8, runtime_wait_ms);
      const auto* popup = window_->findChild<QObject*>(QStringLiteral("configuredPanel"));

      QVERIFY(popup != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(popup->property("visible").toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("error")).toString(), QString{});
      QTRY_VERIFY_WITH_TIMEOUT(entrance_samples.size() > 1 && motion->reveal() == 1, runtime_wait_ms);
      QCOMPARE(entrance_samples.front(), qreal{0});
      QCOMPARE(entrance_samples.back(), qreal{1});
      QVERIFY(std::ranges::is_sorted(entrance_samples));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      verifyComponentMeters();
      verifyConfiguredPanelText();
      QVERIFY(!QTest::currentTestFailed());
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      const auto left = slot("left");

      client_->components()->activate(left.value(QStringLiteral("source")).toInt(), 0, left.value(QStringLiteral("generation")).toString(), left.value(QStringLiteral("revision")).toString(), QPointF{});
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      client_->components()->activate(left.value(QStringLiteral("source")).toInt(), 0, left.value(QStringLiteral("generation")).toString(), left.value(QStringLiteral("revision")).toString(), QPointF{});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      // The panel opens empty; its nodes arrive when the Lua thread renders it.
      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("button"), QStringLiteral("Dismiss")) != nullptr, runtime_wait_ms);
      const auto* dismiss_action = componentItem(QStringLiteral("button"), QStringLiteral("Dismiss"));

      QVERIFY(dismiss_action != nullptr);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto action_center = dismiss_action->mapToScene(dismiss_action->boundingRect().center()).toPoint();

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, action_center);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::history);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::cancel);
      QTRY_COMPARE_WITH_TIMEOUT(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::none, runtime_wait_ms);
    }

    // The usage panel of configuredBarsAndPanels wraps its paragraph and centers the callout's
    // action in its card.
    void verifyConfiguredPanelText() const {
      const auto* paragraph = componentItem(QStringLiteral("text"));

      QVERIFY(paragraph != nullptr);
      const auto* paragraph_text = paragraph->findChild<QQuickItem*>(QStringLiteral("componentStyledText"));

      QVERIFY(paragraph_text != nullptr);
      QVERIFY(paragraph_text->property("lineCount").toInt() > 3);
      QVERIFY(!paragraph_text->property("truncated").toBool());
      const auto* callout = componentItem(QStringLiteral("callout"));
      const auto* dismiss = componentItem(QStringLiteral("button"), QStringLiteral("Dismiss"));

      QVERIFY(callout != nullptr && dismiss != nullptr);
      const auto card_bounds = callout->mapRectToScene(callout->boundingRect());
      const auto action_bounds = dismiss->mapRectToScene(dismiss->boundingRect());

      QVERIFY(callout->height() >= callout->implicitHeight());
      QVERIFY(card_bounds.contains(action_bounds));
      QCOMPARE(action_bounds.center().y(), card_bounds.center().y());
      const auto frame = window_->grabWindow();

      QVERIFY(!frame.isNull());
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_COMPONENT_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(frame.save(screenshot, "PNG"));
      }
    }

    [[qt::slot]] void configuredTooltipsYieldToOpenSurfaces() {
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePick();
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      return {api_version=2,client={
        bars={bottom={
          left=t.bar.static(ui.group({on_click=t.action.open_panel('usage'),tooltip=ui.text('Bar details'),ui.label('Bar panel')})),
          center=t.bar.tabs(),
          right=t.bar.static(ui.group({on_click=t.action.pick('mode'),tooltip=ui.text('Pick details'),ui.label('Bar pick')})),
        }},
        panels={usage=t.panel({title='Usage',render=function()
          return {ui.group({on_click=t.action.toggle_sidebar(),tooltip=ui.text('Panel details'),ui.label('Panel action')}),ui.text('Plain text')}
        end})},
        picks={mode=t.pick({items={'first'},on_select={'/usr/bin/true','{}'}})},
      }}
    )");
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(QStringLiteral("Bar panel")) != nullptr, runtime_wait_ms);
      // The bar lays its groups out a frame after they appear. Pointing earlier hovers one spot and
      // clicks another, so Qt delivers the press right after a synthesized move and the open
      // tooltip loses it.
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* panel_button = componentGroup(QStringLiteral("Bar panel"));
      const auto* pick_button = componentGroup(QStringLiteral("Bar pick"));

      QVERIFY(pick_button != nullptr);
      const auto* panel_tooltip = componentTooltip(*panel_button);
      const auto* pick_tooltip = componentTooltip(*pick_button);

      QVERIFY(panel_tooltip != nullptr && pick_tooltip != nullptr);
      const auto center = [](const QQuickItem& item) {
        return item.mapRectToScene(item.boundingRect()).center().toPoint();
      };

      telar::qt::test::mouseMove(window_, center(*panel_button));
      QTRY_VERIFY_WITH_TIMEOUT(panel_tooltip->property("visible").toBool(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(window_->cursor().shape(), Qt::PointingHandCursor, runtime_wait_ms);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, center(*panel_button));
      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(QStringLiteral("Panel action")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(!panel_tooltip->property("visible").toBool());

      client_->components()->refreshPanel();
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(!panel_tooltip->property("visible").toBool());

      const auto* panel_action = componentGroup(QStringLiteral("Panel action"));
      const auto* own_tooltip = componentTooltip(*panel_action);

      QVERIFY(own_tooltip != nullptr);
      telar::qt::test::mouseMove(window_, center(*panel_action));
      QTRY_VERIFY_WITH_TIMEOUT(own_tooltip->property("visible").toBool(), runtime_wait_ms);

      const auto* plain_text = componentItem(QStringLiteral("text"), QStringLiteral("Plain text"));

      QVERIFY(plain_text != nullptr);
      telar::qt::test::mouseMove(window_, center(*plain_text));
      QTRY_COMPARE_WITH_TIMEOUT(window_->cursor().shape(), Qt::ArrowCursor, runtime_wait_ms);

      telar::qt::test::mouseMove(window_, center(*panel_button));
      QTRY_VERIFY_WITH_TIMEOUT(!own_tooltip->property("visible").toBool(), runtime_wait_ms);
      QVERIFY(!panel_tooltip->property("visible").toBool());

      client_->components()->closePanel();
      QTRY_VERIFY_WITH_TIMEOUT(panel_tooltip->property("visible").toBool(), runtime_wait_ms);

      telar::qt::test::mouseMove(window_, center(*pick_button));
      QTRY_VERIFY_WITH_TIMEOUT(pick_tooltip->property("visible").toBool(), runtime_wait_ms);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, center(*pick_button));
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!pick_tooltip->property("visible").toBool(), runtime_wait_ms);

      QTRY_VERIFY_WITH_TIMEOUT(configuredPickRowArea() != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      telar::qt::test::mouseMove(window_, center(*configuredPickRowArea()));
      QTRY_COMPARE_WITH_TIMEOUT(window_->cursor().shape(), Qt::PointingHandCursor, runtime_wait_ms);
    }

    // The mouse area of the open pick's first visible row.
    [[nodiscard]] QQuickItem* configuredPickRowArea() const {
      auto* rows = window_->findChild<QQuickItem*>(QStringLiteral("configuredPickRows"));
      if (rows == nullptr) {
        return nullptr;
      }

      for (auto* item : test::visualItems(*rows, QString{})) {
        if (item->inherits("QQuickMouseArea") && item->isVisible() && item->width() > 0) {
          return item;
        }
      }

      return nullptr;
    }

    [[qt::slot]] void configuredPanelKeyboardActions() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, sidebar] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t=require('telar')
      local ui=t.ui
      return {api_version=2,client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('usage'))},
        panels={usage=t.panel({title='Keyboard actions',render=function() return ui.actions({
          ui.button({text='Toggle sidebar',action=t.action.toggle_sidebar()}),
          ui.button({text='Close with keyboard',action=t.action.close_panel()}),
          ui.button({text='Choose mode',action=t.action.pick('mode')}),
        }) end})},
        picks={mode=t.pick({items={'first'},on_select={'/usr/bin/true','{}'}})},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("error")).toString().isEmpty() || componentItem(QStringLiteral("button"), QStringLiteral("Toggle sidebar")) != nullptr, runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("error")).toString(), QString{});
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("nodes")).toList().size(), 4, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* close = componentPanelCloseButton();

      QVERIFY(close != nullptr);
      close->forceActiveFocus(Qt::TabFocusReason);
      QTRY_VERIFY_WITH_TIMEOUT(close->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Toggle sidebar")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Space, Qt::ShiftModifier);
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
      auto* action = window_->activeFocusItem();

      QVERIFY(action != nullptr && action->property("interactive").isValid());
      QVERIFY(action->setProperty("interactive", false));
      telar::qt::test::keyClick(window_, Qt::Key_Space);
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
      QVERIFY(action->setProperty("interactive", true));
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_PANEL_KEYBOARD_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }

      telar::qt::test::keyPress(window_, Qt::Key_Space);
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      QKeyEvent repeated{QEvent::KeyPress, Qt::Key_Space, Qt::NoModifier, QStringLiteral(" "), true};

      QCoreApplication::sendEvent(window_, &repeated);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      telar::qt::test::keyRelease(window_, Qt::Key_Space);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
      telar::qt::test::keyClick(window_, Qt::Key_Tab, Qt::ShiftModifier);
      QTRY_VERIFY_WITH_TIMEOUT(close->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Toggle sidebar")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Backtab);
      QTRY_VERIFY_WITH_TIMEOUT(close->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Toggle sidebar")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Close with keyboard")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      verifyConfiguredPickReturnsKeyboardFocus();
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredAccessibleGroups() {
      const bool accessibility = QAccessible::isActive();
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, accessibility, sidebar] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }

        QAccessible::setActive(accessibility);
      });

      QAccessible::setActive(true);
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui;local renders=0
      return {api_version=2,client={keybindings={t.bind_global({'alt+u'},t.action.open_panel('source'))},
        panels={source=t.panel({title='Accessible controls',render=function()
          renders=renders+1;return {
            ui.button({text='Named button',action=t.action.toggle_sidebar()}),
            ui.group({on_click=t.action.toggle_sidebar(),tooltip=ui.text('Separate tooltip'),
              ui.label('Named group '..renders),ui.badge({text='Ready'})}),
          }
        end})},
      }}
    )");
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      verifyAccessibleComponentName(features::components::Kind::button, QStringLiteral("Named button"), "Named button");
      QVERIFY(!QTest::currentTestFailed());
      verifyAccessibleComponentName(features::components::Kind::group, QStringLiteral("Named group 1"), "Named group 1 Ready");
      QVERIFY(!QTest::currentTestFailed());
      const QPointer<QQuickItem> before{componentActionItem(features::components::Kind::group, QStringLiteral("Named group 1"))};
      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      client_->components()->refreshPanel();
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
      verifyAccessibleComponentName(features::components::Kind::group, QStringLiteral("Named group 2"), "Named group 2 Ready");
      QVERIFY(!QTest::currentTestFailed());
      QCOMPARE(componentActionItem(features::components::Kind::group, QStringLiteral("Named group 2")), before.data());
      auto* interface = QAccessible::queryAccessibleInterface(before.data());
      if (interface == nullptr || interface->actionInterface() == nullptr) {
        QFAIL("The retained group has no accessible action interface");
      }

      auto* actions = interface->actionInterface();

      QVERIFY(actions->actionNames().contains(QAccessibleActionInterface::pressAction()));
      actions->doAction(QAccessibleActionInterface::pressAction());
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredPluginCaptionRefresh() {
      for (const auto kind : {features::components::Kind::button, features::components::Kind::group}) {
        verifyPluginCaptionRefresh(kind, false);
        QVERIFY(!QTest::currentTestFailed());
      }
    }

    [[qt::slot]] void configuredPluginCaptureRefresh() {
      for (const auto kind : {features::components::Kind::button, features::components::Kind::group}) {
        verifyPluginCaptionRefresh(kind, true);
        QVERIFY(!QTest::currentTestFailed());
      }
    }

    [[qt::slot]] void configuredPluginRejectsMutatedTarget() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto collapsed = client_->display()->workspaceListCollapsed();
      const auto cleanup = qScopeGuard([this, sidebar, collapsed] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }

        if (client_->display()->workspaceListCollapsed() != collapsed) {
          client_->commands()->execute(window_actions::Action::toggle_workspace_list);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      writeComponentPlugin(directory);
      QVERIFY(!QTest::currentTestFailed());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      local target={kind='plugin',plugin='sample',action='sidebar'}
      return {api_version=2,plugins={{path='example'}},client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('source')),t.bind_global({'alt+m'},function()target.action='workspaces';return {} end)},
        panels={source=t.panel({title='Plugin source',render=function()return ui.button({text='Mutable plugin',action=target})end})},
      }}
    )");
      for (const bool pointer : {false, true}) {
        client_->components()->closePanel();
        client_->loadConfiguration(path, {}, {}, directory.filePath(QStringLiteral("trust.json")));
        QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
        verifyPluginTargetMutation(pointer);
        QVERIFY(!QTest::currentTestFailed());
        client_->commands()->execute(window_actions::Action::toggle_workspace_list);
        QTRY_COMPARE_WITH_TIMEOUT(client_->display()->workspaceListCollapsed(), collapsed, runtime_wait_ms);
      }
    }

    [[qt::slot]] void configuredPluginUsesValidatedTarget() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto collapsed = client_->display()->workspaceListCollapsed();
      const auto cleanup = qScopeGuard([this, sidebar, collapsed] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }

        if (client_->display()->workspaceListCollapsed() != collapsed) {
          client_->commands()->execute(window_actions::Action::toggle_workspace_list);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      writeComponentPlugin(directory);
      QVERIFY(!QTest::currentTestFailed());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      local target={kind='plugin',plugin='sample',action='sidebar'}
      return {api_version=2,plugins={{path='example'}},client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('source')),t.bind_global({'alt+m'},function()target.action='workspaces';return {} end)},
        panels={source=t.panel({title='Plugin source',render=function()return ui.button({text='Validated plugin',action=target})end})},
      }}
    )");
      client_->loadConfiguration(path, {}, {}, directory.filePath(QStringLiteral("trust.json")));
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(features::components::Kind::button, QStringLiteral("Validated plugin")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto retained = test::ComponentActions::retain(*client_);
      if (!retained) {
        QFAIL("The component has no validated plugin action");
      }

      const auto& saved = retained.get();
      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      telar::qt::test::keyClick(window_, Qt::Key_M, Qt::AltModifier);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("revision")).toString(), revision);
      const auto current = test::ComponentActions::retain(*client_);
      if (!current) {
        QFAIL("The mutated component has no named action");
      }

      const auto& mutated = current.get();

      QVERIFY(saved.action == mutated.action);
      QVERIFY(std::holds_alternative<PluginActionDescription>(saved.destination));
      QVERIFY(std::holds_alternative<PluginActionDescription>(mutated.destination));
      // The Lua thread resolves an action once, when its render finishes; mutating the table later changes nothing.
      QVERIFY(std::get<PluginActionDescription>(saved.destination).action == std::get<PluginActionDescription>(mutated.destination).action);
      QVERIFY(test::ComponentActions::run(*client_, saved));
      QTRY_VERIFY_WITH_TIMEOUT(test::ComponentActions::pluginIdle(*client_), runtime_wait_ms);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      QCOMPARE(client_->status()->error(), QString{});
      client_->components()->closePanel();
      QVERIFY(!test::ComponentActions::run(*client_, saved));
      QVERIFY(client_->status()->error().contains(QStringLiteral("expired")));
      client_->status()->dismiss();
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredDefinitionCaptionRefresh() {
      for (const auto kind : {features::components::Kind::button, features::components::Kind::group}) {
        for (const bool picker : {false, true}) {
          verifyDefinitionCaptionRefresh(kind, picker, false);
          QVERIFY(!QTest::currentTestFailed());
        }
      }
    }

    [[qt::slot]] void configuredDefinitionCaptureRefresh() {
      for (const auto kind : {features::components::Kind::button, features::components::Kind::group}) {
        for (const bool picker : {false, true}) {
          verifyDefinitionCaptionRefresh(kind, picker, true);
          QVERIFY(!QTest::currentTestFailed());
        }
      }
    }

    [[qt::slot]] void configuredDefinitionRejectsMutatedTarget() {
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      local target={kind='open-panel',panel='first'}
      return {api_version=2,client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('source')),t.bind_global({'alt+m'},function()target.panel='second';return {} end)},
        panels={source=t.panel({title='Definition source',render=function()return ui.button({text='Mutable target',action=target})end}),
          first=t.panel({title='First destination',render=function()return ui.text('First')end}),
          second=t.panel({title='Second destination',render=function()return ui.text('Second')end})},
      }}
    )");
      for (const bool pointer : {false, true}) {
        client_->components()->closePanel();
        client_->loadConfiguration(path, {}, {});
        QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
        verifyDefinitionTargetMutation(pointer);
        QVERIFY(!QTest::currentTestFailed());
      }
    }

    [[qt::slot]] void configuredDefinitionUsesValidatedTarget() {
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      local target={kind='open-panel',panel='first'}
      return {api_version=2,client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('source')),t.bind_global({'alt+m'},function()target.panel='second';return {} end)},
        panels={source=t.panel({title='Definition source',render=function()return ui.button({text='Single resolution',action=target})end}),
          first=t.panel({title='First destination',render=function()return ui.text('Validated target')end}),
          second=t.panel({title='Second destination',render=function()return ui.text('Unexpected target')end})},
      }}
    )");
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(features::components::Kind::button, QStringLiteral("Single resolution")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto validated = test::ComponentActions::retain(*client_);
      if (!validated) {
        QFAIL("The component has no validated definition action");
      }

      const auto& validated_definition = validated.get();
      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      telar::qt::test::keyClick(window_, Qt::Key_M, Qt::AltModifier);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("revision")).toString(), revision);
      QCOMPARE(client_->status()->error(), QString{});
      const auto current = test::ComponentActions::retain(*client_);
      if (!current) {
        QFAIL("The mutated component has no current definition action");
      }

      const auto& current_definition = current.get();

      QVERIFY(validated_definition.action == current_definition.action);
      QVERIFY(std::holds_alternative<DefinitionActionDescription>(validated_definition.destination));
      QVERIFY(std::holds_alternative<DefinitionActionDescription>(current_definition.destination));
      QVERIFY(std::get<DefinitionActionDescription>(validated_definition.destination).index == std::get<DefinitionActionDescription>(current_definition.destination).index);
      QVERIFY(test::ComponentActions::run(*client_, validated_definition));
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("First destination"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("text"), QStringLiteral("Validated target")) != nullptr, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
      QVERIFY(!test::ComponentActions::run(*client_, validated_definition));
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("First destination"));
      QVERIFY(client_->status()->error().contains(QStringLiteral("expired")));
      client_->status()->dismiss();
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredActionCaptionRefresh() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, sidebar] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      for (const auto kind : {features::components::Kind::button, features::components::Kind::group}) {
        client_->components()->closePanel();
        const auto element = kind == features::components::Kind::button ? QStringLiteral("ui.button({text=caption,action=t.action.toggle_sidebar()})") : QStringLiteral("ui.group({on_click=t.action.toggle_sidebar(),ui.label(caption)})");
        const auto config = QStringLiteral(R"(
        local t=require('telar');local ui=t.ui;local renders=0
        return {api_version=2,client={keybindings={t.bind_global({'alt+u'},t.action.open_panel('target'))},panels={target=t.panel({title='Refreshed focus',render=function()
          renders=renders+1;local caption='Stable target '..renders;return %1
        end})}}}
      )")
                                .arg(element)
                                .toUtf8();

        writeTestFile(path, config.constData());
        client_->loadConfiguration(path, {}, {});
        QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
        telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
        QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target 1")) != nullptr, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        const QPointer<QQuickItem> before{componentActionItem(kind, QStringLiteral("Stable target 1"))};

        before->forceActiveFocus(Qt::TabFocusReason);
        QTRY_VERIFY_WITH_TIMEOUT(before->hasActiveFocus(), runtime_wait_ms);
        const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

        client_->components()->refreshPanel();
        QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target 2")) != nullptr, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        const QPointer<QQuickItem> after{componentActionItem(kind, QStringLiteral("Stable target 2"))};

        QCOMPARE(after.data(), before.data());
        QTRY_VERIFY_WITH_TIMEOUT(after->hasActiveFocus(), runtime_wait_ms);
        telar::qt::test::keyClick(window_, Qt::Key_Space);
        QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
        client_->commands()->execute(window_actions::Action::toggle_sidebar);
        QCOMPARE(client_->display()->sidebarVisible(), sidebar);
        verifyComponentCaptionMouseRefresh(kind, sidebar);
        QVERIFY(!QTest::currentTestFailed());
      }
    }

    [[qt::slot]] void configuredBarCaptionRefresh() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, sidebar] {
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui;local renders=0
      return {api_version=2,client={bars={bottom={
        left=t.bar.dynamic({every_ms=1000,render=function()
          renders=renders+1;return ui.group({on_click=t.action.toggle_sidebar(),ui.label('Live bar '..renders)})
        end}),center=t.bar.tabs(),
      }}}}
    )");
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto slot = [this] {
        return client_->components()->bars().value(QStringLiteral("left")).toMap();
      };

      QTRY_COMPARE_WITH_TIMEOUT(slot().value(QStringLiteral("nodes")).toList().size(), 2, runtime_wait_ms);
      const auto caption = slot().value(QStringLiteral("nodes")).toList().last().toMap().value(QStringLiteral("text")).toString();

      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(caption) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QPointer<QQuickItem> before{componentGroup(caption)};

      before->forceActiveFocus(Qt::TabFocusReason);
      QTRY_VERIFY_WITH_TIMEOUT(before->hasActiveFocus(), runtime_wait_ms);
      const auto revision = slot().value(QStringLiteral("revision")).toString();

      QTRY_VERIFY_WITH_TIMEOUT(slot().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
      const auto updated = slot().value(QStringLiteral("nodes")).toList().last().toMap().value(QStringLiteral("text")).toString();

      QVERIFY(updated != caption);
      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(updated) != nullptr, runtime_wait_ms);
      QCOMPARE(componentGroup(updated), before.data());
      QTRY_VERIFY_WITH_TIMEOUT(before->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Space);
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
    }

    [[qt::slot]] void configuredActionCaptureRefresh() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto collapsed = client_->display()->workspaceListCollapsed();
      const auto cleanup = qScopeGuard([this, sidebar, collapsed] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }

        if (client_->display()->workspaceListCollapsed() != collapsed) {
          client_->commands()->execute(window_actions::Action::toggle_workspace_list);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      for (const auto kind : {features::components::Kind::button, features::components::Kind::group}) {
        client_->components()->closePanel();
        const auto element = kind == features::components::Kind::button ? QStringLiteral("ui.button({text='Stable target',action=action})") : QStringLiteral("ui.group({on_click=action,ui.label('Stable target')})");
        const auto configuration = QStringLiteral(R"(
        local t=require('telar');local ui=t.ui;local renders=0
        return {api_version=2,client={
          keybindings={t.bind_global({'alt+u'},t.action.open_panel('target'))},
          panels={target=t.panel({title='Held action target',render=function()
            renders=renders+1
            local action=(renders==1 or renders==4) and t.action.toggle_sidebar() or t.action.toggle_workspace_list()
            return %1
          end})},
        }}
      )")
                                       .arg(element)
                                       .toUtf8();

        writeTestFile(path, configuration.constData());
        client_->loadConfiguration(path, {}, {});
        QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
        telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
        QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target")) != nullptr, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        verifyConfiguredActionCapture(kind, path, sidebar, collapsed);
        QVERIFY(!QTest::currentTestFailed());
      }
    }

    [[qt::slot]] void configuredGroupKeyboardActions() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, sidebar] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      return {api_version=2,client={bars={bottom={left=t.bar.static({
        ui.group({on_click=t.action.toggle_sidebar(),ui.label('First keyboard group')}),
        ui.group({on_click=t.action.open_panel('target'),ui.label('Second keyboard group')}),
      }),center=t.bar.tabs()}},panels={target=t.panel({title='Group keyboard target',render=function()return ui.text('Keyboard group activated')end})}}}
    )");
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->bars().value(QStringLiteral("left")).toMap().value(QStringLiteral("nodes")).toList().size(), 4, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(configuredKeyboardGroupsReady(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QPointer<QQuickItem> first{componentGroup(QStringLiteral("First keyboard group"))};
      const QPointer<QQuickItem> second{componentGroup(QStringLiteral("Second keyboard group"))};

      QVERIFY(!first.isNull() && !second.isNull());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, first->mapToScene(first->boundingRect().center()).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(first->hasActiveFocus(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), sidebar, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(!first.isNull() && !second.isNull());
      first->forceActiveFocus(Qt::TabFocusReason);
      QTRY_VERIFY_WITH_TIMEOUT(first->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(second->hasActiveFocus(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(second->findChild<QQuickItem*>(QStringLiteral("componentKeyboardFocus")) != nullptr, runtime_wait_ms);
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_GROUP_KEYBOARD_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }

      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Group keyboard target"));
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      first->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Space, Qt::ShiftModifier);
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
      telar::qt::test::keyPress(window_, Qt::Key_Space);
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(first->hasActiveFocus(), runtime_wait_ms);
      QKeyEvent repeat{QEvent::KeyPress, Qt::Key_Space, Qt::NoModifier, QStringLiteral(" "), true};

      QCoreApplication::sendEvent(window_, &repeat);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      telar::qt::test::keyRelease(window_, Qt::Key_Space);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* terminal = terminalIn(window_->contentItem());

      QVERIFY(terminal != nullptr);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, terminal->mapToScene(terminal->boundingRect().center()).toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(terminal->hasActiveFocus(), runtime_wait_ms);
      first->forceActiveFocus(Qt::TabFocusReason);
      verifyGroupTabFocusTransitions();
      verifyGroupPaneHeaderFocus();
      auto* escaping = componentGroup(QStringLiteral("First keyboard group"));

      QVERIFY(escaping != nullptr);
      escaping->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
      auto* retiring = componentGroup(QStringLiteral("First keyboard group"));

      QVERIFY(retiring != nullptr);
      retiring->forceActiveFocus(Qt::TabFocusReason);
      client_->loadConfiguration({}, {}, {});
      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(QStringLiteral("First keyboard group")) == nullptr, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredOverflowKeyboardActions() {
      QPointer<QObject> popup;
      const auto cleanup = qScopeGuard([this, &popup] {
        if (popup != nullptr && popup->property("visible").toBool()) {
          telar::qt::test::keyClick(window_, Qt::Key_Escape);
        }

        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, R"(
      local t=require('telar');local ui=t.ui
      return {api_version=2,client={bars={bottom={left=t.bar.static({
        ui.group({on_click=t.action.open_panel('target'),priority=1,ui.label(string.rep('Hidden keyboard action ',80))}),
        ui.label({text=string.rep('Overflow pressure ',80),priority=90}),
      }),center=t.bar.tabs(),right=t.bar.static(ui.label('Right'))}},
        panels={target=t.panel({title='Overflow keyboard target',render=function()return ui.text('Hidden keyboard action activated')end})},
      }}
    )");
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto controls = [this] {
        auto items = test::visualItems(*window_->contentItem(), QStringLiteral("componentOverflow"));

        items.removeIf([](const QQuickItem* item) {
          return !item->isVisible();
        });

        return items;
      };

      QTRY_COMPARE_WITH_TIMEOUT(controls().size(), 1, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* chip = controls().front();
      QQmlExpression expression{QQmlEngine::contextForObject(chip), chip, QStringLiteral("overflowPopup")};

      popup = expression.evaluate().value<QObject*>();
      QVERIFY2(!expression.hasError(), qPrintable(expression.error().toString()));
      QVERIFY(popup != nullptr);
      telar::qt::test::mouseMove(window_, chip->mapRectToScene(chip->boundingRect()).center().toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(window_->cursor().shape(), Qt::PointingHandCursor, runtime_wait_ms);
      chip->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Space);
      QTRY_VERIFY_WITH_TIMEOUT(popup->property("visible").toBool(), runtime_wait_ms);
      const auto caption = QStringLiteral("Hidden keyboard action ").repeated(80);

      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(caption) != nullptr, runtime_wait_ms);
      auto* close = popupCloseButton(*popup);

      QVERIFY(close != nullptr);
      close->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentGroup(caption)->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Overflow keyboard target"));
      QTRY_VERIFY_WITH_TIMEOUT(!popup->property("visible").toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      chip->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Space);
      QTRY_VERIFY_WITH_TIMEOUT(popup->property("visible").toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!popup->property("visible").toBool(), runtime_wait_ms);
      chip->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void configuredBuiltinPriority() {
      const auto original_size = window_->size();
      const auto cleanup = qScopeGuard([this, original_size] {
        client_->components()->closePanel();
        window_->resize(original_size);
        client_->loadConfiguration({}, {}, {});
        test::waitForSynchronizedFrame(*window_, runtime_wait_ms);
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      return {api_version=2,client={bars={bottom={
        left=t.bar.metrics(),center=t.bar.tabs(),right=t.bar.static(t.ui.label({text=string.rep('Priority λ ',8),priority=100})),
      },top={right=t.bar.machines()}}}}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto nodes = [this](const char* name) {
        return client_->components()->bars().value(QString::fromLatin1(name)).toMap().value(QStringLiteral("nodes")).toList();
      };

      QTRY_COMPARE_WITH_TIMEOUT(nodes("left").size(), 4, runtime_wait_ms);
      QCOMPARE(nodes("top").size(), 1);
      for (const auto& node : nodes("left")) {
        QCOMPARE(node.toMap().value(QStringLiteral("priority")).toInt(), 40);
      }

      QCOMPARE(nodes("top").first().toMap().value(QStringLiteral("priority")).toInt(), 40);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto caption = QStringLiteral("Priority λ ").repeated(8);
      const auto* label = componentItem(QStringLiteral("label"), caption);

      QVERIFY(label != nullptr);
      const auto summary_rings = [this] {
        auto items = test::visualItems(*window_->contentItem(), QStringLiteral("systemSummaryRing"));

        items.removeIf([](const QQuickItem* item) {
          return !item->isVisible();
        });

        return items;
      };

      QTRY_VERIFY_WITH_TIMEOUT(!summary_rings().isEmpty(), runtime_wait_ms);
      const auto* summary = summary_rings().front()->parentItem();
      const auto ratio = summary->property("ratio").toReal();
      const auto full_width = summary->implicitWidth();
      constexpr qreal bar_spacing = 40;
      // The bottom bar starts right of the full-height sidebar, and the tabs keep their floor in it;
      // the summary fits or hides as one item.
      const auto bar_left = client_->display()->geometry().value(QStringLiteral("status")).toRectF().x();
      const auto* status = window_->findChild<QQuickItem*>(QStringLiteral("statusBar"));

      QVERIFY(status != nullptr);
      const auto tabs_floor = status->property("tabsFloor").toReal();
      const auto narrow_width = qCeil(bar_left + label->implicitWidth() + tabs_floor + (2 * bar_spacing * ratio) + (full_width / 2));

      QVERIFY(narrow_width >= window_->minimumWidth());
      window_->resize(narrow_width, original_size.height());
      QTRY_VERIFY_WITH_TIMEOUT(summary_rings().isEmpty(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("label"), caption) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* retained = componentItem(QStringLiteral("label"), caption);
      const QRectF viewport{QPointF{}, QSizeF{window_->size()}};

      QVERIFY(viewport.contains(retained->mapRectToScene(retained->boundingRect())));
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_BUILTIN_FIT_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }
    }

    [[qt::slot]] void configuredGroupPriority() {
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      QVERIFY(!application::terminal::links::LinkTarget::fromUri("https://").hasValue());
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      local ui = t.ui
      return {api_version=2,client={
        bars={bottom={
          left=t.bar.static(ui.group({on_click=t.action.open_panel('kept'),url='https://',
            ui.label({text='Keep λ',priority=100}),
            ui.label({text=string.rep('Low priority ',80),priority=1}),
          })),center=t.bar.tabs(),right=t.bar.static(ui.label('Right')),
        }},
        panels={kept=t.panel({title='Kept action',render=function(ctx) return ui.text('Priority action available') end})},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->bars().value(QStringLiteral("left")).toMap().value(QStringLiteral("nodes")).toList().size(), 3, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* kept = componentItem(QStringLiteral("label"), QStringLiteral("Keep λ"));

      QVERIFY2(kept != nullptr, "A group must retain its high-priority child when a lower-priority child does not fit");
      QVERIFY(componentItem(QStringLiteral("label"), QStringLiteral("Low priority ").repeated(80)) == nullptr);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto bounds = kept->mapRectToScene(kept->boundingRect());
      const QRectF viewport{QPointF{}, QSizeF{window_->size()}};

      QVERIFY(viewport.contains(bounds));
      const auto* group = componentItem(QStringLiteral("group"));

      QVERIFY(group != nullptr);
      const auto group_bounds = group->mapRectToScene(group->boundingRect());

      QVERIFY2(group_bounds.contains(bounds), qPrintable(QStringLiteral("Group %1 x %2 must contain child %3 x %4").arg(group->width()).arg(group->height()).arg(kept->width()).arg(kept->height())));
      // A clickable bar group is an outlined pill padded by 9 px at the default chrome text.
      constexpr qreal pill_padding = 9;
      const auto padding = pill_padding * group->property("barScale").toReal();

      QCOMPARE(group->width(), kept->width() + (2 * padding));
      QCOMPARE(bounds.left() - group_bounds.left(), padding);
      QCOMPARE(group_bounds.right() - bounds.right(), padding);
      const auto* right = componentItem(QStringLiteral("label"), QStringLiteral("Right"));

      QVERIFY2(right != nullptr, "A short right slot must remain visible after the long low-priority child hides");
      QVERIFY(viewport.contains(right->mapRectToScene(right->boundingRect())));
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_GROUP_FIT_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }

      const auto surface = client_->components()->bars().value(QStringLiteral("left")).toMap();
      const auto source = surface.value(QStringLiteral("source")).toInt();
      const auto generation = surface.value(QStringLiteral("generation")).toString();
      const auto revision = surface.value(QStringLiteral("revision")).toString();

      client_->components()->activate(source, 0, generation + QStringLiteral("stale"), revision, bounds.center());
      QVERIFY(!client_->components()->panel().value(QStringLiteral("open")).toBool());
      client_->components()->activate(source, 0, generation, revision + QStringLiteral("stale"), bounds.center());
      QVERIFY(!client_->components()->panel().value(QStringLiteral("open")).toBool());
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, bounds.center().toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Kept action"));
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
    }

    [[qt::slot]] void configuredGroupChromeAndGaps() {
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr telar::ds::Array configurations{
          R"(local t=require('telar'); return {api_version=2,client={bars={bottom={left=t.bar.static(t.ui.group({t.ui.label('First λ'),t.ui.label('Second')})),right=t.bar.tabs()}}}})",
          R"(local t=require('telar'); return {api_version=2,client={bars={bottom={left=t.bar.static(t.ui.group({mark='telar',t.ui.label('First λ'),t.ui.label('Second')})),right=t.bar.tabs()}}}})",
          R"(local t=require('telar'); return {api_version=2,client={bars={bottom={left=t.bar.static(t.ui.group({})),right=t.bar.tabs()}}}})",
          R"(local t=require('telar'); return {api_version=2,client={bars={bottom={left=t.bar.static(t.ui.group({mark='telar'})),right=t.bar.tabs()}}}})",
      };

      for (std::size_t index = 0; index < configurations.size(); ++index) {
        writeTestFile(path, configurations[index]);
        client_->loadConfiguration(path, {}, {});
        QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        const auto* group = componentItem(QStringLiteral("group"));

        QVERIFY(group != nullptr);
        const bool marked = index % 2 != 0;
        const bool empty = index >= configurations.size() / 2;
        // A group without a click stays plain text: no outline and no side padding.
        constexpr qreal gap_pixels = 6;
        constexpr qreal mark_pixels = 14;
        const auto gap = gap_pixels * group->property("ratio").toReal();
        const auto mark_width = marked ? mark_pixels * group->property("barScale").toReal() : 0;
        const auto fit_nodes = group->property("fitNodes").toList();

        QVERIFY(!fit_nodes.isEmpty());
        const auto descriptor = fit_nodes.front().toMap();

        QCOMPARE(descriptor.value(QStringLiteral("width")).toReal(), mark_width);
        QCOMPARE(descriptor.value(QStringLiteral("childGap")).toReal(), gap);
        QCOMPARE(descriptor.value(QStringLiteral("leadingGap")).toReal(), marked ? gap : 0);
        if (empty) {
          QCOMPARE(group->width(), descriptor.value(QStringLiteral("width")).toReal());
          continue;
        }

        const auto* first = componentItem(QStringLiteral("label"), QStringLiteral("First λ"));
        const auto* second = componentItem(QStringLiteral("label"), QStringLiteral("Second"));

        QVERIFY(first != nullptr && second != nullptr);
        const auto group_bounds = group->mapRectToScene(group->boundingRect());
        const auto first_bounds = first->mapRectToScene(first->boundingRect());
        const auto second_bounds = second->mapRectToScene(second->boundingRect());

        QCOMPARE(first_bounds.left() - group_bounds.left(), marked ? mark_width + gap : 0);
        QCOMPARE(second_bounds.left() - first_bounds.right(), gap);
        QCOMPARE(group_bounds.right() - second_bounds.right(), qreal{0});
        const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_GROUP_SPACING_SCREENSHOT");
        if (marked && !screenshot.isEmpty()) {
          QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
        }
      }
    }

    [[qt::slot]] void configuredOverflowCombinesSources() {
      QPointer<QObject> popup;
      const auto cleanup = qScopeGuard([this, &popup] {
        if (popup && popup->property("visible").toBool()) {
          telar::qt::test::keyClick(window_, Qt::Key_Escape);
        }

        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      local ui = t.ui
      local function contents(name,caption)
        return t.bar.static({
          ui.group({mark='telar',priority=1,on_click=t.action.open_panel(name),ui.label(string.rep(name..' hidden λ ',80))}),
          ui.label({text=string.rep(name..' pressure ',80),priority=90}),
          ui.label({text=caption,priority=100}),
        })
      end
      local function panel(name)
        return t.panel({title=name..' action',render=function(ctx) return ui.text(name..' source') end})
      end
      return {api_version=2,client={
        bars={bottom={left=contents('left','Left kept'),center=t.bar.tabs(),right=contents('right','Right kept')}},
        panels={left=panel('left'),right=panel('right')},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto overflow_controls = [this] {
        auto items = test::visualItems(*window_->contentItem(), QStringLiteral("componentOverflow"));

        items.removeIf([](const QQuickItem* item) {
          return !item->isVisible();
        });

        return items;
      };

      QTRY_COMPARE_WITH_TIMEOUT(overflow_controls().size(), 1, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* control = overflow_controls().front();
      QQmlExpression popup_expression{QQmlEngine::contextForObject(control), control, QStringLiteral("overflowPopup")};

      popup = popup_expression.evaluate().value<QObject*>();
      QVERIFY2(!popup_expression.hasError(), qPrintable(popup_expression.error().toString()));
      QVERIFY(popup != nullptr);
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_SHARED_OVERFLOW_SCREENSHOT");

      for (const auto& source : {QStringLiteral("left"), QStringLiteral("right")}) {
        const auto bounds = control->mapRectToScene(control->boundingRect());

        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, bounds.center().toPoint());
        QTRY_VERIFY_WITH_TIMEOUT(popup->property("visible").toBool(), runtime_wait_ms);
        const auto caption = (source + QStringLiteral(" hidden λ ")).repeated(80);

        QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("label"), caption) != nullptr, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        if (source == QStringLiteral("left") && !screenshot.isEmpty()) {
          QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
        }

        const auto* hidden = componentItem(QStringLiteral("label"), caption);
        const auto action_bounds = hidden->mapRectToScene(hidden->boundingRect());
        constexpr qreal action_inset = 12;
        const QPointF action_point{action_bounds.left() + action_inset, action_bounds.center().y()};
        const QRectF viewport{QPointF{}, QSizeF{window_->size()}};

        QVERIFY(viewport.contains(action_point));
        telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, action_point.toPoint());
        QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("title")).toString(), source + QStringLiteral(" action"), runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("text"), source + QStringLiteral(" source")) != nullptr, runtime_wait_ms);
        QTRY_VERIFY_WITH_TIMEOUT(!popup->property("visible").toBool(), runtime_wait_ms);
        telar::qt::test::keyClick(window_, Qt::Key_Escape);
        QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      }
    }

    [[qt::slot]] void configuredTopRightSitsInTheTopBarAndTabsInTheBottomBar() {
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      return {api_version=2,client={
        bars={bottom={left=t.bar.tabs(),right=t.bar.static(t.ui.label('Bottom right'))},top={right=t.bar.static(t.ui.label('Top right'))}},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("label"), QStringLiteral("Top right")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto geometry = client_->display()->geometry();
      const auto navigation = geometry.value(QStringLiteral("navigation")).toRectF();
      const auto status = geometry.value(QStringLiteral("status")).toRectF();
      const auto* top = componentItem(QStringLiteral("label"), QStringLiteral("Top right"));
      const auto* bottom = componentItem(QStringLiteral("label"), QStringLiteral("Bottom right"));
      const auto* strip = window_->findChild<QQuickItem*>(QStringLiteral("tabStripLayout"));

      QVERIFY(bottom != nullptr && strip != nullptr);
      const auto top_bounds = top->mapRectToScene(top->boundingRect());
      const auto strip_bounds = strip->mapRectToScene(strip->boundingRect());

      QVERIFY(navigation.contains(top_bounds.center()));
      QVERIFY(top_bounds.center().x() > navigation.center().x());
      QVERIFY(status.contains(bottom->mapRectToScene(bottom->boundingRect()).center()));
      QVERIFY(status.contains(strip_bounds.center()));
      QVERIFY(strip_bounds.left() < status.center().x());
    }

    [[qt::slot]] void configuredOverflowActionReplacesItsMenu() {
      QPointer<QObject> popup;
      const auto cleanup = qScopeGuard([this, &popup] {
        if (popup && popup->property("visible").toBool()) {
          telar::qt::test::keyClick(window_, Qt::Key_Escape);
        }

        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      local ui = t.ui
      return {api_version=2,client={
        bars={bottom={left=t.bar.static({ui.group({mark='telar',priority=1,on_click=t.action.open_panel('hidden'),ui.label(string.rep('Hidden action λ ',80))}),ui.label({text=string.rep('Force overflow ',80),priority=90})}),center=t.bar.tabs(),right=t.bar.static(ui.label({text='Ready',priority=100}))}},
        panels={hidden=t.panel({title='Hidden action panel',render=function(ctx) return ui.text('Hidden action retained its source') end})},
      }}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto overflow_controls = [this] {
        auto items = test::visualItems(*window_->contentItem(), QStringLiteral("componentOverflow"));

        items.removeIf([](const QQuickItem* item) {
          return !item->isVisible();
        });

        return items;
      };

      QTRY_COMPARE_WITH_TIMEOUT(overflow_controls().size(), 1, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* control = overflow_controls().front();
      QQmlExpression popup_expression{QQmlEngine::contextForObject(control), control, QStringLiteral("overflowPopup")};

      popup = popup_expression.evaluate().value<QObject*>();
      QVERIFY2(!popup_expression.hasError(), qPrintable(popup_expression.error().toString()));
      QVERIFY(popup != nullptr);
      const auto bounds = control->mapRectToScene(control->boundingRect());

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, bounds.center().toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(popup->property("visible").toBool(), runtime_wait_ms);
      const auto caption = QStringLiteral("Hidden action λ ").repeated(80);

      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("label"), caption) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* hidden = componentItem(QStringLiteral("label"), caption);
      const auto action_bounds = hidden->mapRectToScene(hidden->boundingRect());
      constexpr qreal action_inset = 12;
      const QPointF action_point{action_bounds.left() + action_inset, action_bounds.center().y()};
      const QRectF viewport{QPointF{}, QSizeF{window_->size()}};

      QVERIFY(viewport.contains(action_point));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, action_point.toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Hidden action panel"));
      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("text"), QStringLiteral("Hidden action retained its source")) != nullptr, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!popup->property("visible").toBool(), runtime_wait_ms);
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_OVERFLOW_ACTION_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }

      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, bounds.center().toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(popup->property("visible").toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!popup->property("visible").toBool(), runtime_wait_ms);
    }

    [[qt::slot]] void configuredBarRetainsFailedHiddenOutput() {
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto marker_hex = directory.filePath(QStringLiteral("first-success")).toUtf8().toHex();
      QByteArray configuration = R"(
      local t = require('telar')
      local ui = t.ui
      local marker = ('CACHE_MARKER_HEX'):gsub('..',function(h) return string.char(tonumber(h,16)) end)
      return {api_version=2,client={bars={bottom={
        left=t.bar.static(ui.label({text='Ready',priority=100})),center=t.bar.tabs(),
        right=t.bar.command({
          command={'/bin/sh','-c','if [ -e "$1" ]; then exit 1; fi; : > "$1"; printf cached','bar-cache',marker},
          every_ms=100,render=function(ctx) return ui.label({text=string.rep('Cached value λ ',80),priority=1}) end,
        }),
      }}}}
    )";

      configuration.replace("CACHE_MARKER_HEX", marker_hex);
      writeTestFile(path, configuration.constData());
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto right = [this] {
        return client_->components()->bars().value(QStringLiteral("right")).toMap();
      };

      QTRY_COMPARE_WITH_TIMEOUT(right().value(QStringLiteral("nodes")).toList().size(), 1, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(right().value(QStringLiteral("error")).toString(), QStringLiteral("Command failed"), runtime_wait_ms);
      QVERIFY(componentItem(QStringLiteral("label"), QStringLiteral("Cached value λ ").repeated(80)) == nullptr);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QQuickItem* indicator = nullptr;

      for (const auto* item : test::visualItems(*window_->contentItem(), QString{})) {
        const auto* parent = item->parentItem();
        if (item->isVisible() && parent != nullptr && item->property("text").toString() == QStringLiteral("!") && parent->property("surface").toMap().value(QStringLiteral("source")) == right().value(QStringLiteral("source"))) {
          indicator = item;
          break;
        }
      }

      QVERIFY(indicator != nullptr);
      const auto* slot = indicator->parentItem();

      QVERIFY2(slot->width() >= indicator->width(), "Fitting retained failed output into the shared menu must preserve its diagnostic target");
      const auto bounds = indicator->mapRectToScene(indicator->boundingRect());

      QVERIFY(slot->mapRectToScene(slot->boundingRect()).contains(bounds));
      telar::qt::test::mouseMove(window_, bounds.center().toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(visibleWindowText(QStringLiteral("Command failed")), runtime_wait_ms);
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_FAILED_CACHED_BAR_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }

      telar::qt::test::mouseMove(window_, QPoint{window_->width() / 2, window_->height() / 2});
      QTRY_VERIFY_WITH_TIMEOUT(!visibleWindowText(QStringLiteral("Command failed")), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
    }

    [[qt::slot]] void configuredBarReportsFirstCommandFailure() {
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      constexpr auto configuration = R"(
      local t = require('telar')
      local ui = t.ui
      return {api_version=2,client={bars={bottom={
        left=t.bar.static(ui.label('Ready')),center=t.bar.tabs(),
        right=t.bar.command({command={'/usr/bin/false'},every_ms=60000}),
      }}}}
    )";

      writeTestFile(path, configuration);
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      const auto right = [this] {
        return client_->components()->bars().value(QStringLiteral("right")).toMap();
      };

      QTRY_COMPARE_WITH_TIMEOUT(right().value(QStringLiteral("error")).toString(), QStringLiteral("Command failed"), runtime_wait_ms);
      QVERIFY(right().value(QStringLiteral("nodes")).toList().isEmpty());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QQuickItem* indicator = nullptr;

      for (const auto* item : test::visualItems(*window_->contentItem(), QString{})) {
        const auto* parent = item->parentItem();
        if (!item->isVisible() || parent == nullptr || item->property("text").toString() != QStringLiteral("!")) {
          continue;
        }

        const auto surface = parent->property("surface").toMap();
        if (surface.value(QStringLiteral("source")) == right().value(QStringLiteral("source")) && surface.value(QStringLiteral("error")) == right().value(QStringLiteral("error"))) {
          indicator = item;
          break;
        }
      }

      QVERIFY(indicator != nullptr);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* slot = indicator->parentItem();

      QVERIFY2(slot->width() >= indicator->width(), "A first failing command must retain a visible diagnostic target before producing output");
      const auto bounds = indicator->mapRectToScene(indicator->boundingRect());

      QVERIFY(slot->mapRectToScene(slot->boundingRect()).contains(bounds));
      telar::qt::test::mouseMove(window_, bounds.center().toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(visibleWindowText(right().value(QStringLiteral("error")).toString()), runtime_wait_ms);
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_COMPONENT_ERROR_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(window_->grabWindow().save(screenshot, "PNG"));
      }

      telar::qt::test::mouseMove(window_, QPoint{window_->width() / 2, window_->height() / 2});
      QTRY_VERIFY_WITH_TIMEOUT(!visibleWindowText(right().value(QStringLiteral("error")).toString()), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
    }

    [[qt::slot]] void configuredPicks() {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, sidebar] {
        client_->components()->closePick();
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto marker = directory.filePath(QStringLiteral("choice"));
      const QByteArray marker_hex = marker.toUtf8().toHex();
      QByteArray configuration = R"(
      local t = require('telar')
      local ui = t.ui
      local marker = ('MARKER_HEX'):gsub('..', function(h) return string.char(tonumber(h,16)) end)
      local save = {'/bin/sh','-c','printf %s "$1" > "$2"','pick-test','{}',marker}
      return {api_version=2,client={
        keybindings={t.bind_global({'alt+u'},t.action.open_panel('usage')),t.bind_global({'alt+o'},t.action.pick('mode'))},
        panels={usage=t.panel({render=function(ctx) return ui.text('Retained panel') end})},
        picks={mode=t.pick({title='Daily choices',items={'first',{label='Unicode λ',value='á λ;$(literal)',detail='details',selected=true,swatch={'#000000','#abcdef','#ffffff'}}},on_select=save})},
      }}
    )";

      configuration.replace("MARKER_HEX", marker_hex);
      writeTestFile(path, configuration.constData());
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_O, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("rows")).toList().size(), 2, runtime_wait_ms);
      auto* query = window_->findChild<QQuickItem*>(QStringLiteral("configuredPickQuery"));

      QVERIFY(query != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(query->hasActiveFocus(), runtime_wait_ms);
      for (const auto visible : {!sidebar, sidebar}) {
        client_->commands()->execute(window_actions::Action::toggle_sidebar);
        QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), visible, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
        QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
        QVERIFY(client_->components()->pick().value(QStringLiteral("open")).toBool());
        QVERIFY(query->hasActiveFocus());
      }

      for (const auto key : {Qt::Key_D, Qt::Key_E, Qt::Key_T, Qt::Key_A, Qt::Key_I, Qt::Key_L, Qt::Key_S}) {
        telar::qt::test::keyClick(window_, key);
      }

      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("rows")).toList().size(), 1, runtime_wait_ms);
      QCOMPARE(client_->components()->pick().value(QStringLiteral("rows")).toList().first().toMap().value(QStringLiteral("label")).toString(), QStringLiteral("Unicode λ"));
      QVERIFY(QMetaObject::invokeMethod(query, "select", Q_ARG(int, 0), Q_ARG(int, 3)));
      QInputMethodEvent preedit{QStringLiteral("中"), {{QInputMethodEvent::Cursor, 1, 1, {}}}};

      QCoreApplication::sendEvent(query, &preedit);
      QTRY_VERIFY_WITH_TIMEOUT(query->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QVERIFY(client_->components()->pick().value(QStringLiteral("open")).toBool());
      QTRY_VERIFY_WITH_TIMEOUT(!query->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      QCOMPARE(query->property("text").toString(), QStringLiteral("details"));
      QCOMPARE(query->property("selectedText").toString(), QStringLiteral("det"));
      QCOMPARE(client_->components()->pick().value(QStringLiteral("rows")).toList().size(), 1);
      QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto frame = window_->grabWindow();

      QVERIFY(!frame.isNull());
      const auto screenshot = qEnvironmentVariable("TELAR_GUI_TEST_PICK_SCREENSHOT");
      if (!screenshot.isEmpty()) {
        QVERIFY(frame.save(screenshot, "PNG"));
      }

      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(readTestFile(marker) == QByteArray::fromHex("c3a120cebb3b24286c69746572616c29"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->pick().value(QStringLiteral("selecting")).toBool(), runtime_wait_ms);
      QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
      QTRY_VERIFY_WITH_TIMEOUT(configuredPanelFocused(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_O, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
      telar::qt::test::keyClick(window_, Qt::Key_O, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      client_->loadConfiguration(path, {}, {});
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      client_->components()->closePanel();
    }

    // Whether the focus is in the open configured panel.
    [[nodiscard]] bool configuredPanelFocused() const {
      const auto* popup = window_->findChild<QObject*>(QStringLiteral("configuredPanel"));
      const auto* content = popup != nullptr ? popup->property("contentItem").value<QQuickItem*>() : nullptr;
      const auto* scope = content != nullptr ? content->parentItem() : nullptr;
      const auto* focus = window_->activeFocusItem();

      return scope != nullptr && focus != nullptr && (scope == focus || scope->isAncestorOf(focus));
    }

    [[qt::slot]] void routedPluginCatalog() {
      const auto cleanup = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration({}, {}, {});
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::plugin_list, pluginCatalogRequestId(PluginCatalogRequest::unconfigured));
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::unconfigured), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("ConfigurationNotLoaded"));
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      QVERIFY(QDir{directory.path()}.mkdir(QStringLiteral("example")));
      const auto package = directory.filePath(QStringLiteral("example"));

      writeTestFile(package + QStringLiteral("/plugin.json"), R"({"api_version":1,"id":"sample","version":"1","entry":"main.lua","source":{"url":"fixture","revision":"1"},"actions":["first","second"],"capabilities":["notifications","workspace.read"]})");
      writeTestFile(package + QStringLiteral("/main.lua"), "return {first=function() return nil end}");
      QProcess inspect;

      inspect.start(qEnvironmentVariable("TELAR_GUI_TEST_RUNTIME"), {QStringLiteral("plugin"), QStringLiteral("inspect"), package});
      QVERIFY(inspect.waitForFinished(runtime_wait_ms));
      QCOMPARE(inspect.exitStatus(), QProcess::NormalExit);
      QCOMPARE(inspect.exitCode(), 0);
      QString expected_digest;

      for (const auto& line : QString::fromUtf8(inspect.readAllStandardOutput()).split(QLatin1Char('\n'))) {
        if (line.startsWith(QLatin1StringView("digest: "))) {
          expected_digest = line.sliced(QStringLiteral("digest: ").size());
        }
      }

      constexpr qsizetype digest_hex_bytes = 64;

      QCOMPARE(expected_digest.size(), digest_hex_bytes);
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, plugin_catalog_configuration);
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      peer.request(telar::ClientAction::plugin_list, pluginCatalogRequestId(PluginCatalogRequest::disabled_list));
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::disabled_list), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QCOMPARE(peer.result().value, std::int64_t{1});
      auto text = peer.result().text.toUtf8();
      auto parsed = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});
      const std::uint64_t generation = toQString(requiredJsonField(parsed, "generation").encoded()).toULongLong();

      QVERIFY(generation != 0);
      QVERIFY(peer.result().text.contains(QLatin1StringView("\"id\":null")));
      QVERIFY(peer.result().text.contains(QLatin1StringView("\"requested_enabled\":false")));
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::enabled_list), .action = telar::ClientAction::plugin_list, .target_id = generation, .value = 1});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::enabled_list), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QCOMPARE(peer.result().value, std::int64_t{-1});
      QVERIFY(peer.result().text.contains(QLatin1StringView("\"id\":\"sample\"")));
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::metadata), .action = telar::ClientAction::plugin_get, .target_id = generation, .text = "sample"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::metadata), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QCOMPARE(peer.result().value, std::int64_t{1});
      text = peer.result().text.toUtf8();
      parsed = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});
      verifyPluginCatalogEntry(parsed, expected_digest);
      QVERIFY(!QTest::currentTestFailed());
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::first_action), .action = telar::ClientAction::plugin_get, .target_id = generation, .value = 1, .text = "example"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::first_action), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QCOMPARE(peer.result().value, std::int64_t{2});
      QVERIFY(peer.result().text.contains(QLatin1StringView("\"entries\":[\"first\"]")));
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::last_action), .action = telar::ClientAction::plugin_get, .target_id = generation, .value = 2, .text = "sample"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::last_action), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QCOMPARE(peer.result().value, std::int64_t{-1});
      QVERIFY(peer.result().text.contains(QLatin1StringView("\"entries\":[\"second\"]")));
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::stale_generation), .action = telar::ClientAction::plugin_list, .target_id = generation + 1, .value = -1});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::stale_generation), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("StaleConfiguration"));
      peer.request(telar::ClientAction::plugin_get, pluginCatalogRequestId(PluginCatalogRequest::invalid_page), "sample", 3);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::invalid_page), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("InvalidPage"));
      peer.request(telar::ClientAction::plugin_get, pluginCatalogRequestId(PluginCatalogRequest::missing), "missing", -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::missing), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("PluginNotConfigured"));
      verifyPluginCatalogReload(peer, path, generation, expected_digest);
      QCOMPARE(peer.error(), QString{});
      QCOMPARE(client_->status()->error(), QString{});
    }

    // The metadata of the catalog's one plugin names its package, digest and capabilities.
    static void verifyPluginCatalogEntry(const telar::runtime::JsonValue& metadata, const QString& expected_digest) {
      const auto entries = requiredJsonField(metadata, "entries");
      std::size_t entry_count = 0;

      entries.eachElement([&](const auto& entry) {
        ++entry_count;
        QVERIFY(requiredJsonField(entry, "digest").equals(expected_digest.toStdString()));
        QVERIFY(requiredJsonField(entry, "path").equals("example"));
        QVERIFY(requiredJsonField(entry, "capabilities").encoded() == R"(["workspace.read","notifications"])");
      });

      QCOMPARE(entry_count, std::size_t{1});
    }

    void verifyPluginCatalogReload(CommandPeer& peer, const QString& path, std::uint64_t generation, const QString& expected_digest) {
      writeTestFile(path, "return {api_version=2,plugins={{path='missing-enabled'}}}");
      peer.request(telar::ClientAction::config_reload, pluginCatalogRequestId(PluginCatalogRequest::failed_reload));
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::failed_reload), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->status()->error().isEmpty(), runtime_wait_ms);
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::retained_catalog), .action = telar::ClientAction::plugin_get, .target_id = generation, .text = "sample"});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::retained_catalog), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QVERIFY(peer.result().text.contains(expected_digest));
      writeTestFile(path, plugin_catalog_configuration);
      const QSignalSpy adopted{client_.get(), &ApplicationController::configurationChanged};

      QVERIFY(adopted.isValid());
      peer.request(telar::ClientAction::config_reload, pluginCatalogRequestId(PluginCatalogRequest::recover_reload));
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::recover_reload), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_VERIFY_WITH_TIMEOUT(adopted.count() > 0 && client_->status()->error().isEmpty(), runtime_wait_ms);
      peer.request(telar::ClientCommand{.request_id = pluginCatalogRequestId(PluginCatalogRequest::old_generation), .action = telar::ClientAction::plugin_list, .target_id = generation});
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, pluginCatalogRequestId(PluginCatalogRequest::old_generation), runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("StaleConfiguration"));
    }

    [[qt::slot]] void routedClientConfigurationQuery() {
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, "return {api_version=2,client={window_title='work {tab}',sound={enabled=false}},profiles={chosen={client={notifications={delivery='system'}}}}}");
      const auto original_collapsed = client_->display()->workspaceListCollapsed();
      const auto restore = qScopeGuard([this, original_collapsed] {
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->workspaceListCollapsed() != original_collapsed) {
          client_->commands()->execute(window_actions::Action::toggle_workspace_list);
        }
      });

      client_->loadConfiguration(path, QStringLiteral("chosen"), {});
      QCOMPARE(client_->status()->error(), QString{});
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::config_show, 2, {}, -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      auto text = peer.result().text.toUtf8();
      auto parsed = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});
      const std::string generation{requiredJsonField(parsed, "generation").encoded()};

      QVERIFY(requiredJsonField(parsed, "profile").equals("chosen"));
      QVERIFY(requiredJsonField(parsed, "window_title").equals("work {tab}"));
      QVERIFY(!requiredJsonField(requiredJsonField(parsed, "sound"), "enabled").boolean());
      QVERIFY(requiredJsonField(parsed, "notification_delivery").equals("system"));
      peer.request(telar::ClientAction::sidebar_get, 3);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      const auto expected_width = std::to_string(peer.result().value);

      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      client_->commands()->execute(window_actions::Action::toggle_workspace_list);
      peer.request(telar::ClientAction::config_show, 4, "client", -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      text = peer.result().text.toUtf8();
      parsed = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});
      QCOMPARE(requiredJsonField(parsed, "generation").encoded(), std::string_view{generation});
      QCOMPARE(requiredJsonField(parsed, "sidebar_width").encoded(), std::string_view{expected_width});
      QCOMPARE(requiredJsonField(parsed, "sidebar_visible").boolean(), client_->display()->sidebarVisible());
      QCOMPARE(requiredJsonField(parsed, "workspace_list_collapsed").boolean(), client_->display()->workspaceListCollapsed());
      QCOMPARE(peer.error(), QString{});
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void routedBindingConfigurationQuery() {
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, "return {api_version=2,client={keybindings={telar.bind({'c'},telar.action.command_tab{command={'echo','snapshot'},label='kept'}),telar.bind({'s'},function() error('a query must not execute this callback') end)}}}");
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      const auto tab_count = client_->tabs()->rows()->rowCount();
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::config_show, 2, "binding");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QVERIFY(peer.result().text.contains(QStringLiteral("\"command_tab\"")));
      QVERIFY(peer.result().text.contains(QStringLiteral("\"argv\":[\"echo\",\"snapshot\"]")));
      peer.request(telar::ClientAction::config_show, 3, "binding", 1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      QVERIFY(peer.result().text.contains(QStringLiteral("\"lua_callback\"")));
      peer.request(telar::ClientAction::config_show, 4, "binding", 2);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("BindingNotFound"));
      constexpr std::uint64_t negative_index_request = 5;

      peer.request(telar::ClientAction::config_show, negative_index_request, "binding", -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, negative_index_request, runtime_wait_ms);
      QCOMPARE(peer.result().text, QStringLiteral("InvalidIndex"));
      QCOMPARE(client_->tabs()->rows()->rowCount(), tab_count);
      QCOMPARE(client_->status()->error(), QString{});
      QCOMPARE(peer.error(), QString{});
    }

    [[qt::slot]] void routedThemeConfigurationQuery() {
      const QTemporaryDir directory;
      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, "return {api_version=2,theme={base='vesper',colors={text='#010203'}}}");
      const auto restore = qScopeGuard([this] {
        client_->loadConfiguration({}, {}, {});
      });

      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::config_show, 2, "theme");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      const auto text = peer.result().text.toUtf8();
      const auto query = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});

      QVERIFY(requiredJsonField(requiredJsonField(query, "base"), "base").equals("vesper"));
      const auto palette = requiredJsonField(requiredJsonField(query, "base"), "palette");

      QCOMPARE(requiredJsonField(requiredJsonField(palette, "text"), "value").encoded(), std::string_view{R"("\u0001\u0002\u0003")"});
      QCOMPARE(peer.error(), QString{});
    }

    [[qt::slot]] void routedGuiAndInputConfigurationQueries() {
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      QFile file{path};

      QVERIFY(file.open(QIODevice::WriteOnly));
      const QByteArray source{"return {api_version=2,gui={font={size=18.25},window={background_opacity=0.75,padding={x=2.5}},opacity={pane=0.25,topbar=1}},client={prefix='shift+tab',input={sequence_timeout_ms=500},keybindings={telar.bind_global({'g'},telar.action.toggle_sidebar())}}}"};

      QCOMPARE(file.write(source), source.size());
      file.close();
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::config_show, 2, "gui");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      const auto gui_text = peer.result().text.toUtf8();
      const auto gui = telar::runtime::JsonValue::parse({gui_text.constData(), static_cast<std::size_t>(gui_text.size())});

      QCOMPARE(requiredJsonField(requiredJsonField(gui, "font"), "size").encoded(), std::string_view{"18.25"});
      QCOMPARE(requiredJsonField(requiredJsonField(gui, "window"), "background_opacity").encoded(), std::string_view{"0.75"});
      QCOMPARE(requiredJsonField(requiredJsonField(gui, "opacity"), "pane").encoded(), std::string_view{"0.25"});
      QCOMPARE(requiredJsonField(requiredJsonField(gui, "opacity"), "topbar").encoded(), std::string_view{"1"});
      QCOMPARE(requiredJsonField(requiredJsonField(gui, "opacity"), "workspace").encoded(), std::string_view{"0.75"});
      peer.request(telar::ClientAction::config_show, 3, "input");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      const auto input_text = peer.result().text.toUtf8();
      const auto input = telar::runtime::JsonValue::parse({input_text.constData(), static_cast<std::size_t>(input_text.size())});

      QCOMPARE(requiredJsonField(input, "binding_count").encoded(), std::string_view{"1"});
      QCOMPARE(requiredJsonField(input, "sequence_timeout_ns").encoded(), std::string_view{"500000000"});
      QCOMPARE(requiredJsonField(requiredJsonField(input, "prefix"), "code").encoded(), std::string_view{R"({"back_tab":{}})"});
      peer.request(telar::ClientAction::config_show, 4, "gui", -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("InvalidIndex"));
      QCOMPARE(peer.error(), QString{});
      client_->loadConfiguration({}, {}, {});
    }

    [[qt::slot]] void routedRuntimeConfigurationQuery() {
      client_->loadConfiguration({}, {}, {});
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::config_show, 2, "missing");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("UnknownConfigurationSection"));
      peer.request(telar::ClientAction::config_show, 3, "runtime", -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().text, QStringLiteral("ConfigurationNotLoaded"));
      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      QFile file{path};

      QVERIFY(file.open(QIODevice::WriteOnly));
      const QByteArray source{"return {api_version=2,runtime={history={path='gui-query.db'},graphics={pane_mib=8,global_mib=16},session={persist=false}}}"};

      QCOMPARE(file.write(source), source.size());
      file.close();
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
      peer.request(telar::ClientAction::config_show, 4, "runtime");
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::applied);
      const auto text = peer.result().text.toUtf8();
      const auto parsed = telar::runtime::JsonValue::parse({text.constData(), static_cast<std::size_t>(text.size())});

      QVERIFY(requiredJsonField(parsed, "history_path").equals("gui-query.db"));
      QCOMPARE(requiredJsonField(parsed, "graphics_pane_bytes").encoded(), std::string_view{"8388608"});
      QVERIFY(!requiredJsonField(parsed, "session_persist").boolean());
      QVERIFY(!QFileInfo::exists(directory.filePath(QStringLiteral("gui-query.db"))));
      QCOMPARE(runtime_.state(), QProcess::Running);
      constexpr std::uint64_t invalid_index_request = 5;

      peer.request(telar::ClientAction::config_show, invalid_index_request, "runtime", -1);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, invalid_index_request, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("InvalidIndex"));
      QCOMPARE(peer.error(), QString{});
      client_->loadConfiguration({}, {}, {});
    }

    [[qt::slot]] void routedConfigurationReload() {
      const auto uncapped_interval = telar::gui::qt::WindowAnimationClock::forWindow(*window_).frameInterval();
      CommandPeer peer{memory_};

      peer.open(socket_);
      QTRY_VERIFY2_WITH_TIMEOUT(peer.ready(), qPrintable(peer.error()), runtime_wait_ms);
      peer.request(telar::ClientAction::config_reload, 2);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{2}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::failed);
      QCOMPARE(peer.result().text, QStringLiteral("ConfigurationNotLoaded"));

      const QTemporaryDir configuration_directory;

      QVERIFY(configuration_directory.isValid());
      const auto configuration_path = configuration_directory.filePath(QStringLiteral("config.lua"));
      QFile configuration_file{configuration_path};

      QVERIFY(configuration_file.open(QIODevice::WriteOnly));
      const QByteArray source{"return {api_version = 2, client = {window_title = 'configured {pane_title} @ {hostname}'}, gui = {max_fps = 30, font = {size = 18, thicken = true, thicken_strength = 128}}}"};

      QCOMPARE(configuration_file.write(source), source.size());
      configuration_file.close();
      // Read before the load, so the cached theme and font must give way to the new ones.
      QCOMPARE(client_->font().value(QStringLiteral("size")).toFloat(), client_->configuration().font.size);
      QVERIFY(!client_->colors().isEmpty());
      client_->loadConfiguration(configuration_path, {}, {});
      constexpr std::uint64_t capped_interval = 1'000'000'000 / 30;

      QCOMPARE(telar::gui::qt::WindowAnimationClock::forWindow(*window_).frameInterval(), capped_interval);
      constexpr float configured_font_size = 18;
      constexpr std::uint8_t configured_strength = 128;

      QCOMPARE(client_->configuration().font.size, configured_font_size);
      QVERIFY(client_->configuration().font.thicken);
      QCOMPARE(client_->configuration().font.thicken_strength, configured_strength);
      QVERIFY(client_->font().value(QStringLiteral("thicken")).toBool());
      QCOMPARE(client_->font().value(QStringLiteral("size")).toFloat(), configured_font_size);
      QCOMPARE(client_->colors(), telar::gui::qt::themeColors(client_->configuration()));
      QTRY_COMPARE(window_->title(), client_->status()->title());
      QVERIFY(window_->title().startsWith(QStringLiteral("configured ")));
      QVERIFY(!window_->title().contains(QStringLiteral("{hostname}")));
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      client_->commands()->execute(window_actions::Action::focus_pane, QString::number(pane->id));
      client_->terminals()->input(pane->id, "printf '\\033]0;cpp-title-fixture\\007'\n");
      QTRY_COMPARE_WITH_TIMEOUT(toQString(pane->title), QStringLiteral("cpp-title-fixture"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(window_->title().startsWith(QStringLiteral("configured cpp-title-fixture @ ")), runtime_wait_ms);

      const QSignalSpy reloaded{client_.get(), &ApplicationController::configurationChanged};

      QVERIFY(reloaded.isValid());
      peer.request(telar::ClientAction::config_reload, 3);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{3}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QCOMPARE(peer.result().text, QString{});
      QTRY_VERIFY_WITH_TIMEOUT(reloaded.count() > 0, runtime_wait_ms);
      QCOMPARE(telar::gui::qt::WindowAnimationClock::forWindow(*window_).frameInterval(), capped_interval);
      QCOMPARE(client_->configuration().font.size, configured_font_size);
      QVERIFY(window_->title().startsWith(QStringLiteral("configured ")));
      QCOMPARE(peer.error(), QString{});
      QCOMPARE(client_->configuration().font.thicken_strength, configured_strength);
      QCOMPARE(client_->status()->error(), QString{});

      QVERIFY(configuration_file.open(QIODevice::WriteOnly | QIODevice::Truncate));
      const QByteArray invalid_source{"return {api_version = 2, gui = {font = {size = 0}}}"};

      QCOMPARE(configuration_file.write(invalid_source), invalid_source.size());
      configuration_file.close();
      peer.request(telar::ClientAction::config_reload, 4);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, std::uint64_t{4}, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->status()->error().isEmpty(), runtime_wait_ms);
      QCOMPARE(telar::gui::qt::WindowAnimationClock::forWindow(*window_).frameInterval(), capped_interval);
      QCOMPARE(client_->configuration().font.size, configured_font_size);

      QVERIFY(configuration_file.open(QIODevice::WriteOnly | QIODevice::Truncate));
      QCOMPARE(configuration_file.write(source), source.size());
      configuration_file.close();
      constexpr std::uint64_t recovery_request = 5;

      peer.request(telar::ClientAction::config_reload, recovery_request);
      QTRY_COMPARE_WITH_TIMEOUT(peer.result().request_id, recovery_request, runtime_wait_ms);
      QCOMPARE(peer.result().status, telar::ClientCommandStatus::admitted);
      QTRY_COMPARE_WITH_TIMEOUT(client_->status()->error(), QString{}, runtime_wait_ms);
      QCOMPARE(client_->configuration().font.size, configured_font_size);
      client_->loadConfiguration({}, {}, {});
      QTRY_COMPARE(window_->title(), QStringLiteral("Telar"));
      QCOMPARE(telar::gui::qt::WindowAnimationClock::forWindow(*window_).frameInterval(), uncapped_interval);
    }

    [[qt::slot]] void hiddenTerminalFramesWaitForVisibleContent() {
      verifyTerminalFrameAdmission(TerminalSuppression::hidden);
    }

    [[qt::slot]] void outputResumesADeferredWindowFrame() {
      const QTemporaryDir gate_directory;

      QVERIFY(gate_directory.isValid());
      const auto release_path = gate_directory.filePath(QStringLiteral("release"));
      const auto finish = qScopeGuard([this, release_path] {
        QFile gate{release_path};
        if (gate.open(QIODevice::WriteOnly)) {
          gate.close();
        }

        telar::gui::test::FramePacing::release(*client_);
      });

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto* pane = firstPane();

      QVERIFY(pane != nullptr);
      const auto command = QStringLiteral("printf '\\033[2J\\033[HFRAME_PACING_WAIT\\n'; while [ ! -f ") + shellLiteral(release_path) + QStringLiteral(" ]; do sleep 0.01; done; printf 'FRAME_PACING_DONE\\n'\r");

      client_->terminals()->input(pane->id, command.toUtf8());
      QTRY_VERIFY_WITH_TIMEOUT(screenText(pane->screen).startsWith(QLatin1StringView("FRAME_PACING_WAIT")), runtime_wait_ms);
      QVERIFY(telar::gui::test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      constexpr std::uint64_t nanoseconds_per_millisecond = 1'000'000;
      constexpr int grace_expiry_ms = static_cast<int>(telar::gui::features::window::FramePacer::input_grace_ns / nanoseconds_per_millisecond) + 1;

      QTest::qWait(grace_expiry_ms);
      constexpr auto hold_ns = telar::gui::features::window::FramePacer::nanoseconds_per_second * 2;

      telar::gui::test::FramePacing::anchor(*client_, telar::gui::system::AwakeClock::nowNanoseconds() + hold_ns);
      window_->update();
      QVERIFY(telar::gui::test::waitForGuiCondition([&] {
        return telar::gui::test::FramePacing::pending(*client_);
      },
          runtime_wait_ms));
      telar::gui::test::FramePacing::anchor(*client_, telar::gui::system::AwakeClock::nowNanoseconds() - telar::gui::features::window::FramePacer::maximum_interval_ns);
      const auto previous = pane->screen.frameId();

      writeTestFile(release_path, "");
      constexpr int wakeup_wait_ms = 500;

      QVERIFY2(telar::gui::test::waitForGuiCondition([&] {
        return pane->screen.frameId() > previous && pane->acknowledged_frame == pane->screen.frameId() && screenText(pane->screen).contains(QLatin1StringView("FRAME_PACING_DONE"));
      },
                   wakeup_wait_ms),
          qPrintable(QStringLiteral("frame=%1 acknowledged=%2 pending=%3").arg(pane->screen.frameId()).arg(pane->acknowledged_frame).arg(telar::gui::test::FramePacing::pending(*client_))));
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void replacingTheWindowReturnsItsDeferredUpdate() {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      QVERIFY(telar::gui::test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QQuickWindow replacement;

      replacement.setScreen(window_->screen());
      replacement.resize(window_->size());
      const auto restore = qScopeGuard([this] {
        client_->setWindow(*window_);
        telar::gui::test::FramePacing::release(*client_);
      });

      constexpr auto hold_ns = telar::gui::features::window::FramePacer::nanoseconds_per_second * 2;

      telar::gui::test::FramePacing::anchor(*client_, telar::gui::system::AwakeClock::nowNanoseconds() + hold_ns);
      window_->update();
      QVERIFY(telar::gui::test::waitForGuiCondition([&] {
        return telar::gui::test::FramePacing::pending(*client_);
      },
          runtime_wait_ms));
      const QSignalSpy prepared{window_, &QQuickWindow::afterSynchronizing};

      client_->setWindow(replacement);
      QVERIFY(!telar::gui::test::FramePacing::pending(*client_));
      constexpr int return_wait_ms = 500;

      QVERIFY(telar::gui::test::waitForGuiCondition([&] {
        return !prepared.isEmpty();
      },
          return_wait_ms));
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void terminalFramesWaitForSceneSynchronization() {
      verifyTerminalFrameAdmission(TerminalSuppression::no_contents);
    }

    [[qt::slot]] void queuedFramesCannotSurviveAWindowBindingChange() {
      for (const bool restore_before_delivery : telar::ds::Array{false, true}) {
        QQuickWindow replacement;

        replacement.setScreen(window_->screen());
        replacement.resize(window_->size());
        const auto restore = qScopeGuard([this] {
          client_->setWindow(*window_);
          window_->show();
        });

        const auto* pane = firstPane();

        QVERIFY(pane != nullptr);
        // The runtime holds a pane's next frame until the client acknowledges the last one, and a
        // hidden window acknowledges nothing. A frame that lands while the window hides would
        // hold back the frame this test waits for, so the window shows again and hides once more.
        const auto hidden = [this] {
          return !window_->isExposed();
        };

        const auto exposed = [this] {
          return window_->isExposed();
        };

        const auto hidden_with_frames_acknowledged = [&] {
          if (pane->acknowledged_frame != pane->screen.frameId()) {
            return false;
          }

          window_->hide();

          if (!QTest::qWaitFor(hidden, runtime_wait_ms)) {
            return false;
          }

          test::FramePacing::presentSwapped(*client_);

          if (pane->acknowledged_frame == pane->screen.frameId()) {
            return true;
          }

          window_->show();
          static_cast<void>(QTest::qWaitFor(exposed, runtime_wait_ms));

          return false;
        };

        QTRY_VERIFY_WITH_TIMEOUT(hidden_with_frames_acknowledged(), runtime_wait_ms);
        const auto previous_frame = pane->screen.frameId();
        const auto acknowledged = pane->acknowledged_frame;

        client_->terminals()->input(pane->id, QByteArrayLiteral("printf 'WINDOW_FRAME_OWNER\\n'\r"));
        QTRY_VERIFY2_WITH_TIMEOUT(pane->screen.frameId() > previous_frame, qPrintable(QStringLiteral("offset %1 total %2 rows %3 acked %4 frame %5").arg(pane->screen.scroll().offset).arg(pane->screen.scroll().total_rows).arg(pane->screen.rows()).arg(pane->acknowledged_frame).arg(pane->screen.frameId())), runtime_wait_ms);
        const auto pending_frame = pane->screen.frameId();

        QVERIFY(pending_frame > acknowledged);
        window_->beforeSynchronizing();
        window_->frameSwapped();
        client_->setWindow(replacement);
        replacement.beforeSynchronizing();
        replacement.frameSwapped();
        if (restore_before_delivery) {
          client_->setWindow(*window_);
        }

        test::FramePacing::presentSwapped(*client_);
        QCOMPARE(pane->acknowledged_frame, acknowledged);
        client_->setWindow(*window_);
        window_->show();
        QTRY_VERIFY_WITH_TIMEOUT(pane->acknowledged_frame >= pending_frame, runtime_wait_ms);
        QCOMPARE(client_->status()->error(), QString{});
      }
    }

    [[qt::slot]] void reopeningRestoresLayout() {
      const auto previous_tabs = client_->tabs()->rows()->rowCount();
      const auto previous_pane = firstPane()->id;

      client_->commands()->execute(window_actions::Action::toggle_workspace_list);
      QVERIFY(client_->display()->workspaceListCollapsed());
      QTest::qWait(frame_settle_ms);
      engine_.reset();
      client_.reset();
      window_ = nullptr;
      QCOMPARE(runtime_.state(), QProcess::Running);
      openWindow();
      QVERIFY2(window_ != nullptr, qPrintable(errors_));
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), previous_tabs, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && firstPane()->id == previous_pane && firstPane()->screen.frameId() > 0, runtime_wait_ms);
      QTRY_VERIFY(client_->display()->workspaceListCollapsed());
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[qt::slot]] void cleanupTestCase() {
      QCOMPARE(errors_, QString{});
      engine_.reset();
      client_.reset();
      runtime_.terminate();
      if (!runtime_.waitForFinished()) {
        runtime_.kill();
        runtime_.waitForFinished();
      }
    }

    enum class TabDragInterruption : std::uint8_t {
      viewport,
      modal,
      focus,
    };

    void verifyTabDragCancellation(TabDragInterruption interruption) {
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady(), runtime_wait_ms);
      const auto original = QString::number(firstPane()->location.tab_id);
      const auto size = window_->size();
      QStringList created;
      const auto restore = qScopeGuard([&] {
        window_->show();
        test::activateWindow(*window_);
        client_->commands()->execute(window_actions::Action::cancel);
        window_->resize(size);
        cleanupGestureTabs(created, original);
      });

      QVERIFY(prepareGestureTabs(created));
      const auto before = tabKeys();
      const auto* source = tabPill(created.front());
      const auto* destination = tabPill(created.back());

      QVERIFY(source != nullptr && destination != nullptr);
      const auto beginning = source->mapToScene({source->width() / 2, source->height() / 2}).toPoint();
      const auto ending = destination->mapToScene({destination->width() / 2, destination->height() / 2}).toPoint();

      sendMouse(*window_, QEvent::MouseButtonPress, Qt::LeftButton, Qt::LeftButton, beginning);
      sendMouse(*window_, QEvent::MouseMove, Qt::NoButton, Qt::LeftButton, ending);
      QVERIFY(client_->tabs()->capturedTab().hasValue());
      switch (interruption) {
      case TabDragInterruption::viewport:
        window_->resize(size.width() + 1, size.height());
        break;
      case TabDragInterruption::modal:
        client_->commands()->execute(window_actions::Action::palette);
        break;
      case TabDragInterruption::focus:
        test::hideWindow(*window_);
        QTRY_VERIFY_WITH_TIMEOUT(!window_->isActive(), runtime_wait_ms);
        window_->show();
        test::activateWindow(*window_);
        QTRY_VERIFY_WITH_TIMEOUT(window_->isActive(), runtime_wait_ms);
        break;
      }

      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(!client_->tabs()->capturedTab().hasValue());
      sendMouse(*window_, QEvent::MouseButtonRelease, Qt::LeftButton, Qt::NoButton, ending);
      QCOMPARE(tabKeys(), before);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[nodiscard]] QStringList tabKeys() const {
      QStringList result;

      for (int index = 0; index < client_->tabs()->rows()->rowCount(); ++index) {
        result.append(client_->tabs()->rows()->data(client_->tabs()->rows()->index(index, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString());
      }

      return result;
    }

    [[nodiscard]] QQuickItem* tabPill(const QString& key) const {
      for (auto* item : test::visualItems(*window_->contentItem(), QStringLiteral("tabPill"))) {
        if (item->property("tabKey").toString() == key) {
          return item;
        }
      }

      return nullptr;
    }

    bool prepareGestureTabs(QStringList& created) {
      constexpr int added_tabs = 2;

      for (int index = 0; index < added_tabs; ++index) {
        const auto count = client_->tabs()->rows()->rowCount();

        client_->commands()->execute(window_actions::Action::new_tab);
        if (!test::waitForGuiCondition([&] {
              return client_->tabs()->rows()->rowCount() == count + 1 && terminalReady();
            },
                runtime_wait_ms)) {
          return false;
        }

        created.append(QString::number(firstPane()->location.tab_id));
      }

      if (!test::waitForSynchronizedFrame(*window_, runtime_wait_ms)) {
        return false;
      }

      const auto* layout = window_->findChild<QQuickItem*>(QStringLiteral("tabStripLayout"));
      if (layout == nullptr || !test::waitForGuiCondition([&] {
            return !layout->property("transitioning").toBool();
          },
                                   runtime_wait_ms)) {
        return false;
      }

      return test::waitForSynchronizedFrame(*window_, runtime_wait_ms);
    }

    void cleanupGestureTabs(const QStringList& created, const QString& original) {
      for (const auto& key : created) {
        if (tabKeys().contains(key)) {
          client_->commands()->execute(window_actions::Action::close_tab, key);
          static_cast<void>(test::waitForGuiCondition([&] {
            return !tabKeys().contains(key);
          },
              runtime_wait_ms));
        }
      }

      client_->commands()->execute(window_actions::Action::select_tab, original);
    }

    void openWindow() {
      client_ = std::make_unique<ApplicationController>(memory_);
      client_->roster()->configureLaunch(directory_.path(), {QStringLiteral("/bin/sh")}, true);
      client_->loadConfiguration({}, {}, {});
      engine_ = std::make_unique<QQmlApplicationEngine>();
      connect(engine_.get(), &QQmlEngine::warnings, this, [this](const QList<QQmlError>& errors) {
        for (const auto& error : errors) {
          errors_ += error.toString() + QLatin1Char('\n');
        }
      });

      engine_->rootContext()->setContextProperty(QStringLiteral("telar"), client_.get());
      test::activateApplication();
      if (const auto* screen = QGuiApplication::primaryScreen()) {
        const auto position = screen->availableGeometry().topLeft();

        engine_->setInitialProperties({{QStringLiteral("x"), position.x()}, {QStringLiteral("y"), position.y()}});
      }

      engine_->loadFromModule(QStringLiteral("Telar.Gui"), QStringLiteral("Main"));
      if (engine_->rootObjects().isEmpty()) {
        return;
      }

      window_ = qobject_cast<QQuickWindow*>(engine_->rootObjects().first());
      if (window_ != nullptr) {
        client_->setWindow(*window_);
        client_->machines()->open(socket_);
      }
    }

    enum class HistoryView : std::uint8_t {
      results,
      inspector,
    };

    void verifyHistoryDelegateRetirement(const QString& query, int expected_rows) {
      seedHistoryPages();
      const telar::ds::Array entries{telar::ImportHistoryEntry{.started_at_ms = QDateTime::currentMSecsSinceEpoch(), .command = "echo GUI_BROWSER_PAGE_DELEGATE_SINGLE_TARGET"}};

      importHistory(entries, "gui-delegate-retirement");
      auto* const previous_controller = engine_->incubationController();
      QQmlIncubationController deferred;
      const auto restore = qScopeGuard([&] {
        engine_->setIncubationController(previous_controller);
        client_->commands()->execute(window_actions::Action::cancel);
      });

      engine_->setIncubationController(&deferred);
      client_->commands()->execute(window_actions::Action::history);
      client_->history()->search(QStringLiteral("GUI_BROWSER_PAGE"));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      auto* const results = window_->findChild<QQuickItem*>(QStringLiteral("historyResults"));
      if (results == nullptr) {
        QFAIL("Required history result view is missing");
      }

      QCOMPARE(qmlEngine(results), engine_.get());
      QCOMPARE(engine_->incubationController(), &deferred);
      // A flick brings rows the view had not made: it makes them as they show, and none waits
      // in an incubation that a reply could outrun.
      QVERIFY(QMetaObject::invokeMethod(results, "flick", Qt::DirectConnection, qreal{0}, results->height()));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(deferred.incubatingObjectCount(), 0);
      const auto retained_snapshot = expected_rows == client_->history()->rows()->rowCount();
      const auto existing = test::visualItems(*results, QStringLiteral("historyResult"));

      QVERIFY(!existing.isEmpty());
      const QPointer<QQuickItem> retained{existing.front()};
      const QSignalSpy removed{client_->history()->rows(), &QAbstractItemModel::rowsRemoved};

      QTest::failOnWarning(QRegularExpression{QStringLiteral("DelegateModel::cancel:.*")});
      client_->history()->search(query);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() == expected_rows, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(results->property("count").toInt(), expected_rows);
      if (retained_snapshot) {
        QVERIFY(removed.isEmpty());
        QVERIFY(!retained.isNull());
        QTRY_VERIFY_WITH_TIMEOUT(([&] {
          deferred.incubateFor(50);

          return deferred.incubatingObjectCount() == 0;
        })(),
            runtime_wait_ms);

        const auto delivered = test::visualItems(*results, QStringLiteral("historyResult"));

        QVERIFY(!delivered.isEmpty());
        for (const auto* item : delivered) {
          const auto index = item->property("index").toInt();

          QVERIFY(index >= 0 && index < expected_rows);
          const auto record = client_->history()->rows()->data(client_->history()->rows()->index(index, 0), ListModel::record_role).toMap();

          QVERIFY(record.value(QStringLiteral("command")).toString().contains(query));
          QCOMPARE(item->property("record").toMap(), record);
        }
      }

      QCOMPARE(deferred.incubatingObjectCount(), 0);
    }

    void verifyHistoryCompositionEscape(HistoryView view) {
      const auto inspecting = view == HistoryView::inspector;

      client_->commands()->execute(window_actions::Action::history);
      const auto restore = qScopeGuard([this] {
        client_->commands()->execute(window_actions::Action::cancel);
      });

      const auto query = QStringLiteral("GUI_HISTORY_FIXTURE");

      client_->history()->search(query);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->history()->loading() && client_->history()->rows()->rowCount() > 0, runtime_wait_ms);
      if (inspecting) {
        client_->history()->execute(HistoryController::Action::inspect);
      }

      auto* search = window_->findChild<QQuickItem*>(QStringLiteral("commandSearch"));

      QVERIFY(search != nullptr);
      QVERIFY(QMetaObject::invokeMethod(search, "select", Q_ARG(int, 0), Q_ARG(int, 3)));
      search->forceActiveFocus();
      QInputMethodEvent preedit{QStringLiteral("中"), {{QInputMethodEvent::Cursor, 1, 1, {}}}};

      QCoreApplication::sendEvent(search, &preedit);
      QTRY_VERIFY_WITH_TIMEOUT(search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
      QCOMPARE(client_->history()->state().value(QStringLiteral("inspecting")).toBool(), inspecting);
      QTRY_VERIFY_WITH_TIMEOUT(!search->property("layout").toMap().value(QStringLiteral("composing")).toBool(), runtime_wait_ms);
      QCOMPARE(search->property("text").toString(), query);
      QCOMPARE(search->property("selectedText").toString(), query.first(3));
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      if (inspecting) {
        QCOMPARE(client_->dialogs()->kind(), telar::gui::qt::ApplicationController::Dialog::history);
        QVERIFY(!client_->history()->state().value(QStringLiteral("inspecting")).toBool());
        telar::qt::test::keyClick(window_, Qt::Key_Escape);
      }

      QTRY_VERIFY_WITH_TIMEOUT((client_->dialogs()->kind() == telar::gui::qt::ApplicationController::Dialog::none), runtime_wait_ms);
    }

    // Saves the window when TELAR_GUI_TEST_ARTIFACT_DIRECTORY names a directory.
    void captureArtifact(const QString& name) {
      const auto directory = qEnvironmentVariable("TELAR_GUI_TEST_ARTIFACT_DIRECTORY");
      if (directory.isEmpty()) {
        return;
      }

      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(QDir{directory}.mkpath(QStringLiteral(".")));
      QVERIFY(window_->grabWindow().save(QDir{directory}.filePath(name + QStringLiteral(".png"))));
    }

    // QTest types whole strings only into widgets; a window takes one key at a time.
    void typeText(const QString& text) {
      for (const auto character : text) {
        telar::qt::test::keyClick(window_, character.toLatin1());
      }
    }

    void captureHistoryArtifact(const QString& name) {
      const auto directory_path = qEnvironmentVariable("TELAR_GUI_TEST_ARTIFACT_DIRECTORY");
      if (directory_path.isEmpty()) {
        return;
      }

      const QDir directory{directory_path};

      QVERIFY(directory.mkpath(QStringLiteral(".")));
      const auto* panel = window_->findChild<QQuickItem*>(QStringLiteral("historyPanel"));
      if (panel == nullptr) {
        QFAIL("Required history panel fixture is missing");
      }

      const auto* content = panel->parentItem();
      if (content == nullptr || content->parentItem() == nullptr) {
        QFAIL("Required history popup surface is missing");
      }

      QVERIFY(QTest::qWaitForWindowExposed(window_, runtime_wait_ms));
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto captured = content->parentItem()->grabToImage();

      QVERIFY(!captured.isNull());
      QTRY_VERIFY_WITH_TIMEOUT(!captured->image().isNull(), runtime_wait_ms);
      QVERIFY(captured->saveToFile(directory.filePath(name + QStringLiteral(".png"))));
    }

    bool waitForHistoryPresentation() {
      if (!test::waitForSynchronizedFrame(*window_, runtime_wait_ms)) {
        return false;
      }

      test::FramePacing::presentSwapped(*client_);

      const auto current = QTest::qWaitFor([this] {
        window_->update();
        test::FramePacing::presentSwapped(*client_);

        return test::HistoryPresentation::current(*client_);
      },
          runtime_wait_ms);
      if (!current) {
        test::HistoryPresentation::describe(*client_);
      }

      return current;
    }

    bool sendHistoryWheel(QPointF position, QPoint pixels, QPoint angles, Qt::ScrollPhase phase) {
      const auto source = pixels.isNull() ? Qt::MouseEventNotSynthesized : Qt::MouseEventSynthesizedBySystem;
      QWheelEvent event{position, window_->mapToGlobal(position.toPoint()), pixels, angles, Qt::NoButton, Qt::NoModifier, phase, false, source};

      event.setTimestamp(++history_wheel_timestamp_);
      QCoreApplication::sendEvent(window_, &event);

      return event.isAccepted();
    }

    void seedHistoryScroll() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(100), .command = "echo GUI_SCROLL_HISTORY_A_0"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(101), .command = "echo GUI_SCROLL_HISTORY_A_1"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(102), .command = "echo GUI_SCROLL_HISTORY_A_2"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(103), .command = "echo GUI_SCROLL_HISTORY_A_3"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(104), .command = "echo GUI_SCROLL_HISTORY_B_0"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(105), .command = "echo GUI_SCROLL_HISTORY_B_1"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(106), .command = "echo GUI_SCROLL_HISTORY_B_2"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(107), .command = "echo GUI_SCROLL_HISTORY_B_3"},
      };

      importHistory(entries, "gui-wheel-history");
    }

    void seedHistory() {
      const telar::ds::Array<telar::ImportHistoryEntry, 1> entries{{{.started_at_ms = recentMs(100), .command = "echo GUI_HISTORY_FIXTURE"}}};

      importHistory(entries, "gui-quick-test");
    }

    void seedHistoryPages() {
      constexpr auto entry_count = application::history::HistoryLimits::page_entries + 1;
      telar::ds::Array<std::string, entry_count> commands;
      telar::ds::Array<telar::ImportHistoryEntry, entry_count> entries{};

      for (std::size_t index = 0; index < entries.size(); ++index) {
        commands.atMut(index) = "echo GUI_BROWSER_PAGE_" + std::to_string(index);
        entries.atMut(index) = {.started_at_ms = recentMs(static_cast<std::int64_t>(index) + 1), .command = commands[index]};
      }

      importHistory(entries, "gui-browser-page");
    }

    void importRetainedHistory() {
      const telar::ds::Array entries{
          telar::ImportHistoryEntry{.started_at_ms = recentMs(200), .command = "echo GUI_HISTORY_RETAINED_ONE"},
          telar::ImportHistoryEntry{.started_at_ms = recentMs(201), .command = "echo GUI_HISTORY_RETAINED_TWO"},
      };

      importHistory(entries, "gui-history-retained");
    }

    void importHistory(std::span<const telar::ImportHistoryEntry> entries, std::string_view source) {
      std::uint64_t completed_request = 0;
      QString decode_error;
      RuntimeConnection peer{memory_};
      const QSignalSpy connected{&peer, &RuntimeConnection::connected};

      connect(&peer, &RuntimeConnection::payloadReceived, &peer, [&](QByteArrayView payload) {
        try {
          const auto bytes = telar::byteView({payload.data(), static_cast<std::size_t>(payload.size())});

          completed_request = telar::Codec::decode<telar::RequestCompleted>(bytes).request_id;
        } catch (const std::exception& error) {
          decode_error = QString::fromUtf8(error.what());
        }
      });

      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(!connected.isEmpty() || !peer.error().isEmpty(), runtime_wait_ms);
      QCOMPARE(peer.error(), QString{});
      QVERIFY(!connected.isEmpty());
      constexpr std::size_t maximum_import_entries = 64;
      std::size_t offset = 0;
      std::uint64_t request_id = 0;

      while (offset < entries.size()) {
        const auto count = std::min(entries.size() - offset, maximum_import_entries);

        peer.send(telar::ImportHistory{.request_id = ++request_id, .source = source, .base_sequence = offset, .entries = entries.subspan(offset, count)});
        QTRY_VERIFY_WITH_TIMEOUT(completed_request == request_id || !decode_error.isEmpty() || !peer.error().isEmpty(), runtime_wait_ms);
        QCOMPARE(decode_error, QString{});
        QCOMPARE(peer.error(), QString{});
        QCOMPARE(completed_request, request_id);
        offset += count;
      }
    }

    // Deletes run `id` from another client, as `telar history delete` would.
    void deleteHistory(std::uint64_t id) {
      bool pruned = false;
      QString decode_error;
      RuntimeConnection peer{memory_};
      const QSignalSpy connected{&peer, &RuntimeConnection::connected};

      connect(&peer, &RuntimeConnection::payloadReceived, &peer, [&](QByteArrayView payload) {
        try {
          const auto bytes = telar::byteView({payload.data(), static_cast<std::size_t>(payload.size())});

          pruned = telar::Codec::decode<telar::HistoryPruned>(bytes).request_id == 1;
        } catch (const std::exception& error) {
          decode_error = QString::fromUtf8(error.what());
        }
      });

      peer.open(socket_);
      QTRY_VERIFY_WITH_TIMEOUT(!connected.isEmpty() || !peer.error().isEmpty(), runtime_wait_ms);
      QCOMPARE(peer.error(), QString{});
      peer.send(telar::DeleteHistory{.request_id = 1, .id = id});
      QTRY_VERIFY_WITH_TIMEOUT(pruned || !decode_error.isEmpty(), runtime_wait_ms);
      QCOMPARE(decode_error, QString{});
    }

    void verifyTerminalFrameAdmission(TerminalSuppression suppression) {
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      QTRY_COMPARE_WITH_TIMEOUT(pane->acknowledged_frame, pane->screen.frameId(), runtime_wait_ms);
      const auto restore = qScopeGuard([terminal] {
        terminal->setVisible(true);
        terminal->setFlag(QQuickItem::ItemHasContents, true);
        terminal->update();
      });

      terminal->setVisible(suppression != TerminalSuppression::hidden);
      terminal->setFlag(QQuickItem::ItemHasContents, suppression != TerminalSuppression::no_contents);
      test::FramePacing::presentSwapped(*client_);
      const auto acknowledged = pane->acknowledged_frame;
      const auto previous_frame = pane->screen.frameId();

      client_->terminals()->input(pane->id, QByteArrayLiteral("printf 'DEFERRED_TERMINAL_FRAME\\n'\r"));
      QTRY_VERIFY_WITH_TIMEOUT(pane->screen.frameId() > previous_frame, runtime_wait_ms);
      const auto pending_frame = pane->screen.frameId();

      QVERIFY(telar::gui::test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      test::FramePacing::presentSwapped(*client_);
      QCOMPARE(pane->acknowledged_frame, acknowledged);

      terminal->setVisible(true);
      terminal->setFlag(QQuickItem::ItemHasContents, true);
      terminal->update();
      QTRY_VERIFY_WITH_TIMEOUT(pane->acknowledged_frame >= pending_frame, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    template <typename Gesture>
    void verifyChildMouse(std::string_view expected, Gesture&& gesture, ChildMouseEncoding encoding = ChildMouseEncoding::sgr) {
      const auto original_tabs = client_->tabs()->rows()->rowCount();
      const auto* original = firstPane();

      QVERIFY(original != nullptr);
      const auto original_identity = original->id;

      client_->commands()->execute(window_actions::Action::new_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), original_tabs + 1, runtime_wait_ms);
      const auto restore = qScopeGuard([this, original_tabs, original_identity] {
        closeTemporaryTab({.count = original_tabs, .pane_id = original_identity});
      });

      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != original_identity, runtime_wait_ms);
      auto* terminal = terminalIn(window_->contentItem());
      const auto* pane = firstPane();
      if (terminal == nullptr || pane == nullptr) {
        QFAIL("Required terminal and pane fixtures are missing");
      }

      terminal->forceActiveFocus();
      beginChildMouseCapture(*terminal, expected.size(), encoding);
      std::forward<Gesture>(gesture)(*window_, *terminal);
      finishChildMouseCapture(pane->id, expected);
    }

    void beginChildMouseCapture(TerminalItem& terminal, std::size_t expected_bytes, ChildMouseEncoding encoding = ChildMouseEncoding::sgr) {
      const auto* pane = client_->pane(terminal.paneIdentity());

      QVERIFY(pane != nullptr);
      const auto capture_bytes = static_cast<qsizetype>(expected_bytes) + 1;
      const auto sgr = encoding == ChildMouseEncoding::sgr;
      const auto sgr_control = sgr ? QStringLiteral("\\033[?1006h") : QStringLiteral("\\033[?1006l");
      const auto capture = QStringLiteral("stty raw -echo; printf '\\033[2J\\033[H\\033[?1002h%1MOUSE_%s:' BEGIN; dd bs=1 count=%2 2>/dev/null | tee %3 | od -v -An -tx1 | tr -d ' \\n'; printf ':MOUSE_%s\\n\\033[?1002l\\033[?1006l' END; stty sane\r").arg(sgr_control).arg(capture_bytes).arg(shellLiteral(childMouseCapturePath(pane->id)));

      client_->terminals()->input(pane->id, capture.toUtf8());
      QTRY_VERIFY_WITH_TIMEOUT(pane->screen.mouse().sgr == sgr && pane->screen.mouse().tracking == telar::MouseTracking::button, runtime_wait_ms);
      QTRY_COMPARE_WITH_TIMEOUT(pane->acknowledged_frame, pane->screen.frameId(), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(!terminal.prepareLinkPresentation(), runtime_wait_ms);
    }

    void finishChildMouseCapture(std::uint64_t pane_id, std::string_view expected) {
      const auto* pane = client_->pane(pane_id);

      QVERIFY(pane != nullptr);
      constexpr char padding_byte = ' ';

      client_->terminals()->input(pane->id, QByteArray{static_cast<qsizetype>(expected.size()) + 1, padding_byte});
      const auto expected_bytes = QByteArray{expected.data(), static_cast<qsizetype>(expected.size())} + padding_byte;
      const auto path = childMouseCapturePath(pane_id);

      QTRY_COMPARE_WITH_TIMEOUT(QFileInfo{path}.size(), expected_bytes.size(), runtime_wait_ms);
      QFile captured{path};

      QVERIFY2(captured.open(QIODevice::ReadOnly), qPrintable(captured.errorString()));
      QCOMPARE(captured.readAll(), expected_bytes);
      QTRY_VERIFY_WITH_TIMEOUT(!pane->screen.mouse().sgr && pane->screen.mouse().tracking == telar::MouseTracking::none, runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
    }

    [[nodiscard]] QString childMouseCapturePath(std::uint64_t pane_id) const {
      return directory_.filePath(QStringLiteral("mouse-%1.bin").arg(pane_id));
    }

    void dismissNotification() {
      const auto controls = [&] {
        return telar::gui::test::visualItems(*window_->contentItem(), QStringLiteral("notificationClose"));
      };

      QTRY_VERIFY(!controls().empty());
      const auto* close = controls().front();

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, close->mapToScene({close->width() / 2, close->height() / 2}).toPoint());
      QTRY_VERIFY(controls().empty());
    }

    [[nodiscard]] bool terminalReady() const {
      const auto* pane = firstPane();
      const auto* terminal = window_ == nullptr ? nullptr : terminalIn(window_->contentItem());

      return pane != nullptr && pane->attached && pane->screen.frameId() != 0 && terminal != nullptr && terminal->paneIdentity() == pane->id;
    }

    void closeExtraTabs(int kept_count) {
      while (client_->tabs()->rows()->rowCount() > kept_count) {
        const auto count = client_->tabs()->rows()->rowCount();

        client_->commands()->execute(window_actions::Action::close_tab);
        const auto closed = QTest::qWaitFor([this, count] {
          return client_->tabs()->rows()->rowCount() < count;
        },
            runtime_wait_ms);

        QVERIFY2(closed, "Temporary tabs must close during test cleanup");
      }
    }

    // With TELAR_EDITOR_PRESET, the window takes that preset's theme from a configuration in
    // `directory`; the case loads the default configuration again when it ends.
    void loadEditorPreset(const QTemporaryDir& directory) {
      if (!qEnvironmentVariableIsSet("TELAR_EDITOR_PRESET")) {
        return;
      }

      const auto path = directory.filePath(QStringLiteral("config.lua"));

      writeTestFile(path, qPrintable(QStringLiteral("return {api_version=2,theme='%1'}").arg(qEnvironmentVariable("TELAR_EDITOR_PRESET"))));
      client_->loadConfiguration(path, {}, {});
      QCOMPARE(client_->status()->error(), QString{});
    }

    // An editor surface, `area`, compared with the picture TELAR_EDITOR_REFERENCES keeps of it
    // for TELAR_EDITOR_PRESET, or taken again with TELAR_EDITOR_REFERENCES_UPDATE.
    void matchEditorReference(const QImage& area, const QString& name) {
      const auto seen = area.convertToFormat(QImage::Format_RGB32);
      const auto references = qEnvironmentVariable("TELAR_EDITOR_REFERENCES");
      const auto preset = qEnvironmentVariable("TELAR_EDITOR_PRESET", QStringLiteral("zenburn"));
      const QDir directory{QDir{references}.filePath(preset)};
      const auto path = directory.filePath(name + QStringLiteral(".png"));

      if (qEnvironmentVariableIsSet("TELAR_EDITOR_REFERENCES_UPDATE")) {
        QVERIFY(directory.mkpath(QStringLiteral(".")));
        QVERIFY(seen.save(path));
        return;
      }

      const auto reference = QImage{path}.convertToFormat(QImage::Format_RGB32);

      QVERIFY2(!reference.isNull(), qPrintable(QStringLiteral("no reference picture at %1").arg(path)));
      QVERIFY2(reference.size() == seen.size(), qPrintable(QStringLiteral("%1 is not the size of its reference").arg(name)));
      // A pixel is apart when a channel differs by more than antialiasing does; a surface
      // is its reference while few are.
      constexpr int channel_tolerance = 24;
      constexpr double share_tolerance = 0.02;
      qsizetype apart = 0;

      for (int y = 0; y < seen.height(); ++y) {
        for (int x = 0; x < seen.width(); ++x) {
          const QColor one{seen.pixel(x, y)};
          const QColor other{reference.pixel(x, y)};

          apart += std::max({std::abs(one.red() - other.red()), std::abs(one.green() - other.green()), std::abs(one.blue() - other.blue())}) > channel_tolerance ? 1 : 0;
        }
      }

      const auto share = static_cast<double>(apart) / static_cast<double>(std::max<qsizetype>(qsizetype{seen.width()} * seen.height(), 1));

      QVERIFY2(share <= share_tolerance, qPrintable(QStringLiteral("%1 with %2 is apart from its reference in %3 % of its pixels").arg(name, preset).arg(share * 100, 0, 'f', 2)));
    }

    // `telar WORDS` in `directory`; what it prints goes to `output`.
    void runTelar(const QString& directory, const QStringList& words, QByteArray& output) {
      QProcess process;

      process.setWorkingDirectory(directory);
      process.start(runtime_.program(), words + QStringList{QStringLiteral("--socket"), socket_});
      QVERIFY(process.waitForFinished(runtime_wait_ms));
      QVERIFY2(process.exitStatus() == QProcess::NormalExit && process.exitCode() == 0, process.readAllStandardError().constData());
      output = process.readAllStandardOutput();
    }

    // The repository of the review's tests in `fixture`, with its worktree fix-scrollback made by
    // git and the fake agent's patch applied there.
    void buildReviewFixture(const QString& fixture) {
      QProcess built;

      built.start(QStringLiteral(TELAR_REVIEW_FIXTURE), {fixture, QStringLiteral("--git-only")});
      QVERIFY(built.waitForFinished(runtime_wait_ms));
      QVERIFY2(built.exitCode() == 0, built.readAllStandardError().constData());
    }

    // The window shows the workspace named `name`, as a click on its segment in the sidebar does.
    void showWorkspace(const QString& name) {
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      for (const auto* segment : test::visualItems(*window_->contentItem(), QStringLiteral("workspaceSegment"))) {
        if (segment->property("record").toMap().value(QStringLiteral("name")).toString() == name) {
          telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, segment->mapRectToScene(segment->boundingRect()).center().toPoint());
        }
      }

      QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->context().value(QStringLiteral("name")).toString(), name, runtime_wait_ms);
    }

    // A fake agent in the first pane of a workspace on a review's worktree, that workspace, and
    // how many workspaces the window listed before it.
    struct ReviewAgent {
      std::uint64_t pane_id = 0;
      QString workspace_id;
      int workspaces = 0;
    };

    // Opens a workspace on `worktree` whose first pane runs a fake agent, and goes back to the
    // workspace `back`: a turn it watched end would be seen.
    void startReviewAgent(const QString& worktree, const QString& back, ReviewAgent& agent, const QString& program = QCoreApplication::applicationFilePath()) {
      QByteArray created;

      agent.workspaces = client_->workspaces()->rows()->rowCount();
      runTelar(worktree, {QStringLiteral("workspace"), QStringLiteral("create"), QStringLiteral("--directory"), worktree, QStringLiteral("--json")}, created);
      agent.workspace_id = QString::number(QJsonDocument::fromJson(created).object().value(QStringLiteral("workspace_id")).toInteger());
      QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->rows()->rowCount(), agent.workspaces + 1, runtime_wait_ms);
      const auto name = QFileInfo{worktree}.fileName();

      showWorkspace(name);
      QTRY_VERIFY_WITH_TIMEOUT(firstPane() != nullptr && toQString(firstPane()->cwd).endsWith(QLatin1Char('/') + name) && terminalReady(), runtime_wait_ms);
      agent.pane_id = firstPane()->id;
      const auto command = QStringLiteral("printf '\\033[H\\033[2J'; stty -echo; %1 --report-blocked %2 %3 %4\r").arg(shellLiteral(program), shellLiteral(socket_)).arg(agent.pane_id).arg(firstPane()->generation);

      client_->terminals()->input(agent.pane_id, command.toUtf8());
      QTRY_VERIFY2_WITH_TIMEOUT(screenText(client_->pane(agent.pane_id)->screen, ScreenTextLayout::logical).contains(QStringLiteral("GUI_ATTENTION_READY")), qPrintable(screenText(client_->pane(agent.pane_id)->screen)), runtime_wait_ms);
      showWorkspace(back);
    }

    // The agent works, then ends a turn that edited a file: as the worktree has changes, its card
    // in the sidebar offers its review.
    void finishReviewTurn(std::uint64_t pane_id) {
      for (const auto state : {QStringLiteral("working"), QStringLiteral("ready")}) {
        QProcess report;

        report.start(runtime_.program(), {QStringLiteral("agent"), QStringLiteral("report-state"), QString::number(pane_id), state, QStringLiteral("--event"), QStringLiteral("» Edit src/ring.hpp"), QStringLiteral("--socket"), socket_});
        QVERIFY(report.waitForFinished(runtime_wait_ms));
        QVERIFY2(report.exitCode() == 0, report.readAllStandardError().constData());
      }

      const auto cards = [&] {
        QString text;

        for (const auto* card : test::visualItems(*window_->contentItem(), QStringLiteral("agentCard"))) {
          const auto record = card->property("record").toMap();

          text += QStringLiteral("%1 status=%2 dirty=%3 branch=%4 reviewable=%5 drawn=%6; ").arg(record.value(QStringLiteral("title")).toString(), record.value(QStringLiteral("statusWord")).toString(), record.value(QStringLiteral("dirty")).toString(), record.value(QStringLiteral("branch")).toString(), record.value(QStringLiteral("reviewable")).toString(), card->property("drawn").toString());
        }

        return text;
      };
      const auto offered = [&] {
        return std::ranges::any_of(test::visualItems(*window_->contentItem(), QStringLiteral("agentReview")), [](const QQuickItem* chip) {
          return chip->isVisible();
        });
      };

      QTRY_VERIFY2_WITH_TIMEOUT(offered(), qPrintable(client_->status()->error() + errors_ + cards()), runtime_wait_ms);
    }

    // The fake agent leaves, and every tab of its workspace closes, which closes the workspace.
    void endReviewAgent(const QString& worktree, const ReviewAgent& agent) {
      if (agent.pane_id == 0) {
        return;
      }

      QByteArray listed;
      QByteArray closed;

      client_->terminals()->input(agent.pane_id, QByteArrayLiteral("\x04"));
      runTelar(worktree, {QStringLiteral("tab"), QStringLiteral("list"), QStringLiteral("--workspace"), agent.workspace_id, QStringLiteral("--json")}, listed);
      for (const auto& tab : QJsonDocument::fromJson(listed).array()) {
        runTelar(worktree, {QStringLiteral("tab"), QStringLiteral("close"), QString::number(tab.toObject().value(QStringLiteral("tab_id")).toInteger()), QStringLiteral("--workspace"), agent.workspace_id}, closed);
      }

      QTRY_COMPARE_WITH_TIMEOUT(client_->workspaces()->rows()->rowCount(), agent.workspaces, runtime_wait_ms);
    }

    void closeTemporaryTab(TabRestorePoint destination) {
      const auto* source = client_->pane(destination.pane_id);

      QVERIFY2(source != nullptr, "Temporary tab cleanup must retain its source pane");
      const auto source_tab = source->location.tab_id;

      client_->commands()->execute(window_actions::Action::close_tab);
      const auto closed = QTest::qWaitFor([this, destination] {
        return client_->tabs()->rows()->rowCount() == destination.count;
      },
          runtime_wait_ms);

      QVERIFY2(closed, "The temporary tab must close before restoring its source");
      // Closing selects an adjacent tab; this fixture may have started elsewhere.
      client_->commands()->execute(window_actions::Action::select_tab, QString::number(source_tab));
      const auto restored = QTest::qWaitFor([this, destination] {
        return client_->tabs()->rows()->rowCount() == destination.count && terminalReady() && firstPane()->id == destination.pane_id;
      },
          runtime_wait_ms);

      QVERIFY2(restored, "The temporary tab must close and restore its source pane");
    }

    void sendTextKeys(QLatin1StringView text) {
      for (const QChar character : text) {
        const auto key = character.toUpper().unicode();
        QKeyEvent press{QEvent::KeyPress, key, Qt::NoModifier, QString{character}};
        QKeyEvent release{QEvent::KeyRelease, key, Qt::NoModifier, QString{character}};

        QCoreApplication::sendEvent(window_, &press);
        QCoreApplication::sendEvent(window_, &release);
      }
    }

    void verifyComponentMeters() const {
      const auto* detailed_meter = componentItem(QStringLiteral("meter_row"), QStringLiteral("Daily quota λ"));

      QVERIFY(detailed_meter != nullptr);
      const auto* meter_label = detailed_meter->findChild<QQuickItem*>(QStringLiteral("componentMeterLabel"));
      const auto* meter_detail = detailed_meter->findChild<QQuickItem*>(QStringLiteral("componentMeterDetail"));

      QVERIFY(meter_label != nullptr && meter_detail != nullptr);
      const auto label_bounds = meter_label->mapRectToScene(meter_label->boundingRect());
      const auto detail_bounds = meter_detail->mapRectToScene(meter_detail->boundingRect());

      QVERIFY(!label_bounds.intersects(detail_bounds));
      QVERIFY(detail_bounds.top() >= label_bounds.bottom());
      const auto* meter_track = detailed_meter->findChild<QQuickItem*>(QStringLiteral("componentMeterTrack"));
      const auto* meter_value = detailed_meter->findChild<QQuickItem*>(QStringLiteral("componentMeterValue"));

      QVERIFY(meter_track != nullptr && meter_value != nullptr);
      const auto track_bounds = meter_track->mapRectToScene(meter_track->boundingRect());
      const auto value_bounds = meter_value->mapRectToScene(meter_value->boundingRect());

      const auto meter_bounds = detailed_meter->mapRectToScene(detailed_meter->boundingRect());

      // The label and the value share the first line, the bar spans the row under them, and the
      // detail sits under the bar, all inside the row.
      QVERIFY(label_bounds.right() <= value_bounds.left());
      QCOMPARE(value_bounds.top(), label_bounds.top());
      QVERIFY(track_bounds.top() >= label_bounds.bottom());
      QVERIFY(detail_bounds.top() >= track_bounds.bottom());
      QCOMPARE(track_bounds.left(), meter_bounds.left());
      QCOMPARE(track_bounds.right(), meter_bounds.right());
      QCOMPARE(value_bounds.right(), meter_bounds.right());
      QVERIFY(detail_bounds.bottom() <= meter_bounds.bottom());
      QVERIFY(meter_value->width() >= meter_value->implicitWidth());
      QCOMPARE(meter_value->property("text").toString(), QStringLiteral("75%"));
      QCOMPARE(meter_label->property("text").toString(), QStringLiteral("Daily quota λ"));
      const auto* pace = detailed_meter->findChild<QQuickItem*>(QStringLiteral("componentMeterPace"));

      QVERIFY(pace != nullptr && pace->isVisible());
      QVERIFY(pace->mapRectToScene(pace->boundingRect()).left() >= detail_bounds.right());
      const auto* simple_meter = componentItem(QStringLiteral("meter_row"), QStringLiteral("Session"));

      QVERIFY(simple_meter != nullptr);
      QVERIFY(simple_meter->height() < detailed_meter->height());
      QVERIFY(!simple_meter->findChild<QQuickItem*>(QStringLiteral("componentMeterPace"))->isVisible());
    }

    [[nodiscard]] bool configuredKeyboardGroupsReady() const {
      const auto generation = client_->components()->bars().value(QStringLiteral("left")).toMap().value(QStringLiteral("generation")).toString();
      const auto* first = componentGroup(QStringLiteral("First keyboard group"));
      const auto* second = componentGroup(QStringLiteral("Second keyboard group"));
      const auto* first_label = componentItem(QStringLiteral("label"), QStringLiteral("First keyboard group"));
      const auto* second_label = componentItem(QStringLiteral("label"), QStringLiteral("Second keyboard group"));
      if (first == nullptr || second == nullptr || first_label == nullptr || second_label == nullptr) {
        return false;
      }

      const QRectF first_rect{first->mapToScene(QPointF{}), first->size()};
      const QRectF second_rect{second->mapToScene(QPointF{}), second->size()};

      return first->property("surface").toMap().value(QStringLiteral("generation")).toString() == generation && second->property("surface").toMap().value(QStringLiteral("generation")).toString() == generation && first_rect.width() >= first_label->implicitWidth() && second_rect.width() >= second_label->implicitWidth() && second_rect.left() >= first_rect.right();
    }

    void verifyGroupTabFocusTransitions() {
      const auto tabs = client_->tabs()->rows()->rowCount();
      const auto pane = firstPane()->id;
      const auto cleanup = qScopeGuard([this, tabs] {
        closeExtraTabs(tabs);
      });

      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* tab = tabPill(QString::number(firstPane()->location.tab_id));

      QVERIFY(tab != nullptr);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, tab->mapToScene(tab->boundingRect().center()).toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
      auto* group = componentGroup(QStringLiteral("First keyboard group"));

      QVERIFY(group != nullptr);
      group->forceActiveFocus(Qt::TabFocusReason);
      const auto control = platform::usesCommandKey() ? Qt::MetaModifier : Qt::ControlModifier;

      telar::qt::test::keyClick(window_, Qt::Key_B, control);
      QVERIFY(client_->status()->prefixPending());
      telar::qt::test::keyClick(window_, Qt::Key_C);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), tabs + 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id != pane, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::close_tab);
      QTRY_COMPARE_WITH_TIMEOUT(client_->tabs()->rows()->rowCount(), tabs, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalReady() && firstPane()->id == pane, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
    }

    void verifyGroupPaneHeaderFocus() {
      QCOMPARE(client_->panes()->rows()->rowCount(), 1);
      telar::ds::Option<std::uint64_t> created;
      const auto cleanup = qScopeGuard([this, &created] {
        if (created.hasValue() && client_->panes()->rows()->rowCount() > 1) {
          client_->commands()->execute(window_actions::Action::close_pane, QString::number(*created));
          static_cast<void>(test::waitForGuiCondition([this] {
            return client_->panes()->rows()->rowCount() == 1;
          },
              runtime_wait_ms));
        }
      });

      client_->commands()->execute(window_actions::Action::split_horizontal);
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 2, runtime_wait_ms);
      created = client_->panes()->rows()->data(client_->panes()->rows()->index(1, 0), ListModel::record_role).toMap().value(QStringLiteral("key")).toString().toULongLong();
      const auto focused = [this, &created] {
        const auto* item = qobject_cast<TerminalItem*>(window_->activeFocusItem());

        return item != nullptr && item->paneIdentity() == *created;
      };

      QTRY_VERIFY_WITH_TIMEOUT(focused(), runtime_wait_ms);
      const QPointer<TerminalItem> target{qobject_cast<TerminalItem*>(window_->activeFocusItem())};
      auto* group = componentGroup(QStringLiteral("First keyboard group"));

      QVERIFY(group != nullptr);
      group->forceActiveFocus(Qt::TabFocusReason);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      // The header sits beside the terminal's viewport, inside the pane.
      const auto labels = test::visualItems(*target->parentItem()->parentItem(), QStringLiteral("paneProgram"));

      QCOMPARE(labels.size(), 1);
      const auto* label = labels.front();

      QVERIFY(label->isVisible() && label->width() > 0);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, label->mapToScene(label->boundingRect().center()).toPoint());
      QTRY_VERIFY_WITH_TIMEOUT(target != nullptr && target->hasActiveFocus(), runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::close_pane, QString::number(*created));
      QTRY_COMPARE_WITH_TIMEOUT(client_->panes()->rows()->rowCount(), 1, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(terminalIn(window_->contentItem()) != nullptr && terminalIn(window_->contentItem())->hasActiveFocus(), runtime_wait_ms);
    }

    void verifyAccessibleComponentName(features::components::Kind kind, const QString& caption, std::string_view name) {
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, caption) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* interface = QAccessible::queryAccessibleInterface(componentActionItem(kind, caption));
      if (interface == nullptr) {
        QFAIL("The configured control has no accessible interface");
      }

      QCOMPARE(interface->role(), QAccessible::Button);
      QCOMPARE(interface->text(QAccessible::Name), QString::fromUtf8(name.data(), static_cast<qsizetype>(name.size())));
    }

    static void writeComponentPlugin(const QTemporaryDir& directory) {
      QVERIFY(QDir{directory.path()}.mkdir(QStringLiteral("example")));
      writeTestFile(directory.filePath(QStringLiteral("example/plugin.json")), R"({"api_version":1,"id":"sample","version":"1","entry":"main.lua","source":{"url":"fixture","revision":"1"},"actions":["sidebar","workspaces"],"capabilities":[]})");
      writeTestFile(directory.filePath(QStringLiteral("example/main.lua")), "local t=require('telar');return {actions={sidebar=function()return t.action.toggle_sidebar()end,workspaces=function()return t.action.toggle_workspace_list()end}}");
    }

    void verifyPluginCaptionRefresh(features::components::Kind kind, bool pointer) {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto cleanup = qScopeGuard([this, sidebar] {
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
        if (client_->display()->sidebarVisible() != sidebar) {
          client_->commands()->execute(window_actions::Action::toggle_sidebar);
        }
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      writeComponentPlugin(directory);
      QVERIFY(!QTest::currentTestFailed());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto element = kind == features::components::Kind::button ? QStringLiteral("ui.button({text=caption,action=action})") : QStringLiteral("ui.group({on_click=action,ui.label(caption)})");
      const auto config = QStringLiteral(R"(
      local t=require('telar');local ui=t.ui;local renders=0
      return {api_version=2,plugins={{path='example'}},client={keybindings={t.bind_global({'alt+u'},t.action.open_panel('source'))},
        panels={source=t.panel({title='Plugin source',render=function()
          renders=renders+1;local caption='Stable plugin '..renders;local action=t.action.plugin{plugin='sample',action='sidebar'};return %1
        end})},
      }}
    )")
                              .arg(element)
                              .toUtf8();

      writeTestFile(path, config.constData());
      client_->loadConfiguration(path, {}, {}, directory.filePath(QStringLiteral("trust.json")));
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable plugin 1")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QPointer<QQuickItem> before{componentActionItem(kind, QStringLiteral("Stable plugin 1"))};

      before->forceActiveFocus(Qt::TabFocusReason);
      QTRY_VERIFY_WITH_TIMEOUT(before->hasActiveFocus(), runtime_wait_ms);
      const auto center = before->mapToScene(before->boundingRect().center()).toPoint();
      bool pressed = pointer;
      const auto release = qScopeGuard([&] {
        if (pressed) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        }
      });

      if (pointer) {
        telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      }

      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      client_->components()->refreshPanel();
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable plugin 2")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(componentActionItem(kind, QStringLiteral("Stable plugin 2")), before.data());
      QVERIFY(before->hasActiveFocus());
      if (pointer) {
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        pressed = false;
      } else {
        telar::qt::test::keyClick(window_, Qt::Key_Space);
      }

      QTRY_VERIFY_WITH_TIMEOUT(test::ComponentActions::pluginIdle(*client_), runtime_wait_ms);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      QCOMPARE(client_->status()->error(), QString{});
    }

    void verifyPluginTargetMutation(bool pointer) {
      const auto sidebar = client_->display()->sidebarVisible();
      const auto collapsed = client_->display()->workspaceListCollapsed();

      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(features::components::Kind::button, QStringLiteral("Mutable plugin")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* button = componentActionItem(features::components::Kind::button, QStringLiteral("Mutable plugin"));

      button->forceActiveFocus(Qt::TabFocusReason);
      const auto center = button->mapToScene(button->boundingRect().center()).toPoint();
      bool pressed = pointer;
      const auto release = qScopeGuard([&] {
        if (pressed) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        }
      });

      if (pointer) {
        telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      }

      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      telar::qt::test::keyClick(window_, Qt::Key_M, Qt::AltModifier);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("revision")).toString(), revision);
      QCOMPARE(client_->status()->error(), QString{});
      if (pointer) {
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        pressed = false;
      } else {
        telar::qt::test::keyClick(window_, Qt::Key_Space);
      }

      // The button runs the action it was rendered with: the Lua thread resolved it then, so
      // mutating the table afterwards cannot redirect a click on what is already on screen.
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(test::ComponentActions::pluginIdle(*client_), runtime_wait_ms);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      QCOMPARE(client_->status()->error(), QString{});
      client_->components()->refreshPanel();
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(features::components::Kind::button, QStringLiteral("Mutable plugin")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* fresh = componentActionItem(features::components::Kind::button, QStringLiteral("Mutable plugin"));

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, fresh->mapToScene(fresh->boundingRect().center()).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->workspaceListCollapsed(), !collapsed, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(test::ComponentActions::pluginIdle(*client_), runtime_wait_ms);
      QCOMPARE(client_->display()->sidebarVisible(), !sidebar);
      QCOMPARE(client_->status()->error(), QString{});
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), sidebar, runtime_wait_ms);
    }

    void verifyDefinitionCaptionRefresh(features::components::Kind kind, bool picker, bool pointer) {
      const auto cleanup = qScopeGuard([this] {
        client_->components()->closePick();
        client_->components()->closePanel();
        client_->loadConfiguration({}, {}, {});
      });

      const QTemporaryDir directory;

      QVERIFY(directory.isValid());
      const auto path = directory.filePath(QStringLiteral("config.lua"));
      const auto action = picker ? QStringLiteral("t.action.pick('destination')") : QStringLiteral("t.action.open_panel('destination')");
      const auto element = kind == features::components::Kind::button ? QStringLiteral("ui.button({text=caption,action=action})") : QStringLiteral("ui.group({on_click=action,ui.label(caption)})");
      const auto config = QStringLiteral(R"(
      local t=require('telar');local ui=t.ui;local renders=0
      return {api_version=2,client={keybindings={t.bind_global({'alt+u'},t.action.open_panel('source'))},
        panels={source=t.panel({title='Definition source',render=function()
          renders=renders+1;local caption='Stable target '..renders;local action=%1;return %2
        end}),destination=t.panel({title='Destination',render=function()return ui.text('Opened')end})},
        picks={destination=t.pick({title='Destination',items={'One'},on_select={'/usr/bin/true','{}'}})},
      }}
    )")
                              .arg(action, element)
                              .toUtf8();

      writeTestFile(path, config.constData());
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target 1")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const QPointer<QQuickItem> before{componentActionItem(kind, QStringLiteral("Stable target 1"))};

      before->forceActiveFocus(Qt::TabFocusReason);
      QTRY_VERIFY_WITH_TIMEOUT(before->hasActiveFocus(), runtime_wait_ms);
      const auto center = before->mapToScene(before->boundingRect().center()).toPoint();
      bool pressed = pointer;
      const auto release = qScopeGuard([&] {
        if (pressed) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        }
      });

      if (pointer) {
        telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      }

      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      client_->components()->refreshPanel();
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target 2")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(componentActionItem(kind, QStringLiteral("Stable target 2")), before.data());
      QTRY_VERIFY_WITH_TIMEOUT(before->hasActiveFocus(), runtime_wait_ms);
      if (pointer) {
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        pressed = false;
      } else {
        telar::qt::test::keyClick(window_, Qt::Key_Space);
      }

      if (picker) {
        QTRY_VERIFY_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
        QCOMPARE(client_->components()->pick().value(QStringLiteral("title")).toString(), QStringLiteral("Destination"));
      } else {
        QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Destination"), runtime_wait_ms);
      }

      QCOMPARE(client_->status()->error(), QString{});
    }

    void verifyDefinitionTargetMutation(bool pointer) {
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(features::components::Kind::button, QStringLiteral("Mutable target")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      auto* button = componentActionItem(features::components::Kind::button, QStringLiteral("Mutable target"));

      button->forceActiveFocus(Qt::TabFocusReason);
      const auto center = button->mapToScene(button->boundingRect().center()).toPoint();
      bool pressed = pointer;
      const auto release = qScopeGuard([&] {
        if (pressed) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        }
      });

      if (pointer) {
        telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      }

      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      telar::qt::test::keyClick(window_, Qt::Key_M, Qt::AltModifier);
      QCOMPARE(client_->components()->panel().value(QStringLiteral("revision")).toString(), revision);
      QCOMPARE(client_->status()->error(), QString{});
      if (pointer) {
        telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        pressed = false;
      } else {
        telar::qt::test::keyClick(window_, Qt::Key_Space);
      }

      // The rendered button keeps the destination it was resolved with; only a new render
      // picks up the mutated table.
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("First destination"), runtime_wait_ms);
      QCOMPARE(client_->status()->error(), QString{});
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Definition source"), runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(features::components::Kind::button, QStringLiteral("Mutable target")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      const auto* fresh = componentActionItem(features::components::Kind::button, QStringLiteral("Mutable target"));

      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, fresh->mapToScene(fresh->boundingRect().center()).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("title")).toString(), QStringLiteral("Second destination"), runtime_wait_ms);
    }

    void verifyComponentCaptionMouseRefresh(features::components::Kind kind, bool sidebar) {
      const QPointer<QQuickItem> before{componentActionItem(kind, QStringLiteral("Stable target 2"))};

      QVERIFY(!before.isNull());
      const auto center = before->mapToScene(before->boundingRect().center()).toPoint();

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      bool pressed = true;
      const auto release = qScopeGuard([&] {
        if (pressed) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        }
      });

      const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

      client_->components()->refreshPanel();
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target 3")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QCOMPARE(componentActionItem(kind, QStringLiteral("Stable target 3")), before.data());
      QVERIFY(before->mapRectToScene(before->boundingRect()).contains(center));
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = false;
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
    }

    void verifyConfiguredActionCapture(features::components::Kind kind, const QString& path, bool sidebar, bool collapsed) {
      const auto* target = componentActionItem(kind, QStringLiteral("Stable target"));
      const auto center = target->mapToScene(target->boundingRect().center()).toPoint();
      bool pressed = false;
      const auto release = qScopeGuard([&] {
        if (pressed) {
          telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
        }
      });

      const auto refresh = [this] {
        const auto revision = client_->components()->panel().value(QStringLiteral("revision")).toString();

        client_->components()->refreshPanel();
        QTRY_VERIFY_WITH_TIMEOUT(client_->components()->panel().value(QStringLiteral("revision")).toString() != revision, runtime_wait_ms);
        QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      };

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = true;
      refresh();
      QVERIFY(!QTest::currentTestFailed());
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = false;
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, center);
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->workspaceListCollapsed(), !collapsed, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::toggle_workspace_list);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = true;
      refresh();
      QVERIFY(!QTest::currentTestFailed());
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = false;
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->workspaceListCollapsed(), !collapsed, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::toggle_workspace_list);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = true;
      refresh();
      QVERIFY(!QTest::currentTestFailed());
      refresh();
      QVERIFY(!QTest::currentTestFailed());
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = false;
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);

      telar::qt::test::mousePress(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = true;
      client_->loadConfiguration(path, {}, {});
      QVERIFY2(client_->status()->error().isEmpty(), qPrintable(client_->status()->error()));
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentActionItem(kind, QStringLiteral("Stable target")) != nullptr, runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      telar::qt::test::mouseRelease(window_, Qt::LeftButton, Qt::NoModifier, center);
      pressed = false;
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
      QCOMPARE(client_->display()->workspaceListCollapsed(), collapsed);
      target = componentActionItem(kind, QStringLiteral("Stable target"));
      telar::qt::test::mouseClick(window_, Qt::LeftButton, Qt::NoModifier, target->mapToScene(target->boundingRect().center()).toPoint());
      QTRY_COMPARE_WITH_TIMEOUT(client_->display()->sidebarVisible(), !sidebar, runtime_wait_ms);
      client_->commands()->execute(window_actions::Action::toggle_sidebar);
      QCOMPARE(client_->display()->sidebarVisible(), sidebar);
    }

    [[nodiscard]] QQuickItem* componentActionItem(features::components::Kind kind, const QString& caption) const {
      if (kind == features::components::Kind::group) {
        return componentGroup(caption);
      }

      auto* node = componentItem(QStringLiteral("button"), caption);
      if (node != nullptr) {
        for (auto* item : test::visualItems(*node, QString{})) {
          if (item->isVisible() && item->property("identity").isValid() && item->property("text").toString() == caption) {
            return item;
          }
        }
      }

      return nullptr;
    }

    [[nodiscard]] QQuickItem* componentGroup(const QString& caption) const {
      auto* label = componentItem(QStringLiteral("label"), caption);

      for (auto* item = label; item != nullptr; item = item->parentItem()) {
        if (item->property("node").toMap().value(QStringLiteral("kind")).toString() == QStringLiteral("group")) {
          return item;
        }
      }

      return nullptr;
    }

    [[nodiscard]] static QObject* componentTooltip(const QQuickItem& node) {
      return node.findChild<QObject*>(QStringLiteral("componentTooltip"), Qt::FindDirectChildrenOnly);
    }

    [[nodiscard]] static QQuickItem* popupCloseButton(const QObject& popup) {
      for (auto* item : popup.findChildren<QQuickItem*>()) {
        if (item->inherits("QQuickAbstractButton") && (item->property("text").toString() == QStringLiteral("×") || item->objectName() == QStringLiteral("overlayClose"))) {
          return item;
        }
      }

      return nullptr;
    }

    [[nodiscard]] QQuickItem* componentPanelCloseButton() const {
      const auto* popup = window_->findChild<QObject*>(QStringLiteral("configuredPanel"));

      return popup != nullptr ? popupCloseButton(*popup) : nullptr;
    }

    [[nodiscard]] bool componentButtonFocused(const QString& caption) const {
      const auto* node = componentItem(QStringLiteral("button"), caption);
      const auto* focus = window_->activeFocusItem();

      return node != nullptr && focus != nullptr && (node == focus || node->isAncestorOf(focus));
    }

    void verifyConfiguredPickReturnsKeyboardFocus() {
      auto* close = componentPanelCloseButton();

      QVERIFY(close != nullptr);
      telar::qt::test::keyClick(window_, Qt::Key_U, Qt::AltModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentItem(QStringLiteral("button"), QStringLiteral("Close with keyboard")) != nullptr, runtime_wait_ms);
      close->forceActiveFocus(Qt::TabFocusReason);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Toggle sidebar")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Close with keyboard")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Choose mode")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Return);
      QTRY_VERIFY_WITH_TIMEOUT(client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      const auto* query = window_->findChild<QQuickItem*>(QStringLiteral("configuredPickQuery"));

      QVERIFY(query != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(query->hasActiveFocus(), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Escape);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->pick().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
      const auto* pick = window_->findChild<QObject*>(QStringLiteral("configuredPick"));

      QVERIFY(pick != nullptr);
      QTRY_VERIFY_WITH_TIMEOUT(!pick->property("visible").toBool(), runtime_wait_ms);
      QVERIFY(test::waitForSynchronizedFrame(*window_, runtime_wait_ms));
      QVERIFY(client_->components()->panel().value(QStringLiteral("open")).toBool());
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Choose mode")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Tab, Qt::ShiftModifier);
      QTRY_VERIFY_WITH_TIMEOUT(componentButtonFocused(QStringLiteral("Close with keyboard")), runtime_wait_ms);
      telar::qt::test::keyClick(window_, Qt::Key_Enter, Qt::KeypadModifier);
      QTRY_VERIFY_WITH_TIMEOUT(!client_->components()->panel().value(QStringLiteral("open")).toBool(), runtime_wait_ms);
    }

    [[nodiscard]] QQuickItem* componentItem(const QString& kind, const QString& text = {}) const {
      for (auto* item : test::visualItems(*window_->contentItem(), QString{})) {
        const auto node = item->property("node").toMap();
        if (item->isVisible() && node.value(QStringLiteral("kind")).toString() == kind && (text.isEmpty() || node.value(QStringLiteral("text")).toString() == text)) {
          return item;
        }
      }

      return nullptr;
    }

    // The pane of the tab that shows that has the focus, by its number; 0 when none does.
    [[nodiscard]] std::uint64_t focusedPaneId() const {
      auto* rows = client_->panes()->rows();

      for (int row = 0; row < rows->rowCount(); ++row) {
        const auto record = rows->data(rows->index(row, 0), ListModel::record_role).toMap();
        if (record.value(QStringLiteral("focused")).toBool()) {
          return record.value(QStringLiteral("key")).toString().toULongLong();
        }
      }

      return 0;
    }

    [[nodiscard]] const application::Pane<telar::Memory>* firstPane() const {
      if (client_->panes()->rows()->rowCount() == 0) {
        return nullptr;
      }

      const auto record = client_->panes()->rows()->data(client_->panes()->rows()->index(0, 0), ListModel::record_role).toMap();

      return client_->pane(record.value(QStringLiteral("key")).toString().toULongLong());
    }

    ApplicationMemory application_memory_;
    ApplicationAllocator& memory_ = application_memory_.memory();
    QTemporaryDir directory_;
    QProcess runtime_;
    QString socket_;
    QString errors_;
    std::unique_ptr<ApplicationController> client_;
    std::unique_ptr<QQmlApplicationEngine> engine_;
    QQuickWindow* window_ = nullptr;
    std::uint64_t history_wheel_timestamp_ = 0;
  };

}

int main(int argc, char** argv) {
  if (argc > 1 && std::string_view{argv[1]} == "--report-blocked") {
    return telar::gui::test::runAgentReportFixture(argc, argv);
  }

  QGuiApplication const application{argc, argv};

  QQuickStyle::setStyle(QStringLiteral("Basic"));
  QuickTest test;

  return QTest::qExec(&test, argc, argv);
}

#ifndef TELAR_MOC_RUN
#include "quick_test.moc"
#endif