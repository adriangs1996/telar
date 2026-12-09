export module telar.gui.ui.app.panes.html;

import std;
import telar.gui.qt;
import telar.gui.qt.webengine;
import telar.gui.ui.kit.store;

export namespace telar::gui::qt {

  // The HTML documents agents show, to the pages QML loads over the rows their tags reserve and in
  // html panes: each document's page and state, what its page writes, and the measures the runtime
  // asks of the window. Documents are named in QML by their ids' 12 characters.
  class [[qt::object, qt_qml_named("HtmlController"), qt_qml_uncreatable("Use the window's html")]] HtmlController final : public QObject {
  public:
    static const QMetaObject staticMetaObject;
    [[nodiscard]] const QMetaObject* metaObject() const override;
    void* qt_metacast(const char* name) override;
    int qt_metacall(QMetaObject::Call call, int id, void** args) override;
    static void qt_static_metacall(QObject* object, QMetaObject::Call call, int id, void** args);
    enum class QmlIsUncreatable : quint8 {
      yes = 1,
    };
    void qt_qmlMarker_uncreatable();

    // How long a page may take to load and lay out before its measure is answered as failed.
    static constexpr int measure_milliseconds = 4000;
    // The most rows a measure asks for, so one page never takes a whole scrollback.
    static constexpr int most_rows = 200;

    explicit HtmlController(Store& store, QObject* parent = nullptr);
    ~HtmlController() override = default;
    HtmlController(const HtmlController&) = delete;
    HtmlController& operator=(const HtmlController&) = delete;
    HtmlController(HtmlController&&) = delete;
    HtmlController& operator=(HtmlController&&) = delete;

    // Grows with every change of a document, so bindings read them again.
    [[nodiscard]] int revision() const;
    // The profile every page loads in: kept off the disk, its requests guarded. A QObject, so the
    // QML types need not know the web engine's.
    [[nodiscard]] QObject* profile() noexcept;
    // The document the runtime asked the window to measure, and the pane to measure it in:
    // `{ pane, id }`, or empty when it asked for none.
    [[nodiscard]] QVariantMap measuring() const;

    // A view shows document `id`: the window reads it unless it knows it already.
    [[qt::invokable]] void want(const QString& id);
    // Document `id` as `{ ready, missing, title, html, origin }`; `ready` once the window read it,
    // `missing` when the runtime does not keep it.
    [[qt::invokable]] [[nodiscard]] QVariantMap document(const QString& id) const;
    // The state of document `id` as one JSON object, for its page.
    [[qt::invokable]] [[nodiscard]] QString state(const QString& id) const;
    // The page of document `id` wrote `value`, JSON, to `key`; an empty `value` removes the key.
    // False for a key or value the runtime would refuse.
    [[qt::invokable]] bool write(const QString& id, const QString& key, const QString& value);
    // The page measured takes `rows` rows; 0 when it could not be measured.
    [[qt::invokable]] void measured(int rows);
    // The document html pane `pane` shows, or empty for a pane of another kind.
    [[qt::invokable]] [[nodiscard]] QString shown(const QString& pane) const;

    // The session kept a change of a document, or was asked to measure one.
    void synchronize();

    [[qt::signal]] void changed();

  private:
    // Lets a page load only itself and the bridge's script: every other request is blocked, so a
    // page reaches nothing outside the window whatever its policy says.
    class Guard final : public QWebEngineUrlRequestInterceptor {
    public:
      void interceptRequest(QWebEngineUrlRequestInfo& info) override;
    };

    Store& store_;
    Guard guard_;
    QQuickWebEngineProfile profile_;
    QTimer measure_timer_;

  public:
    static constexpr auto qt_properties = telar::qt::properties(
        telar::qt::property("revision", &HtmlController::revision).withNotify(&HtmlController::changed),
        telar::qt::property("profile", &HtmlController::profile).constant(),
        telar::qt::property("measuring", &HtmlController::measuring).withNotify(&HtmlController::changed)
    );
  };

}
