module telar.gui.ui.app.panes.html;

import telar.gui.qt;
import telar.gui.qt.webengine;
import telar.gui.application;
import telar.gui.ui.kit.models;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.wire.html;
import telar.wire.vocabulary;

namespace telar::gui::qt {
  using Qt::StringLiterals::operator""_s;

  namespace {

    namespace html = application::html;

    QString named(std::uint64_t id) {
      const auto text = html_tag::formatId(id);

      return QString::fromLatin1(text.data(), static_cast<qsizetype>(text.size()));
    }

    ds::Option<std::uint64_t> idOf(const QString& id) {
      const auto text = id.toLatin1();

      return html_tag::parseId({text.constData(), static_cast<std::size_t>(text.size())});
    }

    QString text(const ds::String<Memory>& value) {
      return QString::fromUtf8(value.data(), static_cast<qsizetype>(value.size()));
    }

    // A JSON value of any kind, scalars included, which QJsonDocument reads only inside an array.
    ds::Option<QJsonValue> jsonValue(QByteArrayView value) {
      QJsonParseError error{};
      const auto document = QJsonDocument::fromJson("[" + value.toByteArray() + "]", &error);
      if (error.error != QJsonParseError::NoError || !document.isArray() || document.array().size() != 1) {
        return ds::none;
      }

      return document.array().first();
    }

  }

  void HtmlController::Guard::interceptRequest(QWebEngineUrlRequestInfo& info) {
    const auto scheme = info.requestUrl().scheme();

    info.block(scheme != u"data"_s && scheme != u"qrc"_s && scheme != u"about"_s);
  }

  HtmlController::HtmlController(Store& store, QObject* parent)
      : QObject(parent),
        store_(store) {
    profile_.setUrlRequestInterceptor(&guard_);
    profile_.setHttpCacheType(QQuickWebEngineProfile::MemoryHttpCache);
    profile_.setPersistentCookiesPolicy(QQuickWebEngineProfile::NoPersistentCookies);
    measure_timer_.setSingleShot(true);
    measure_timer_.setInterval(measure_milliseconds);
    connect(&measure_timer_, &QTimer::timeout, this, [this] {
      measured(0);
    });
  }

  int HtmlController::revision() const {
    return static_cast<int>(html::revision(store_.session()));
  }

  QObject* HtmlController::profile() noexcept {
    return &profile_;
  }

  QVariantMap HtmlController::measuring() const {
    const auto& asked = html::measuring(store_.session());
    if (!asked) {
      return {};
    }

    return {{u"pane"_s, QString::number(asked->pane_id)}, {u"id"_s, named(asked->document)}};
  }

  void HtmlController::want(const QString& id) {
    if (const auto document = idOf(id)) {
      html::want(store_.sessionMut(), *document);
    }
  }

  QVariantMap HtmlController::document(const QString& id) const {
    const auto document = idOf(id);
    const auto* found = document ? html::document(store_.session(), *document) : nullptr;
    if (found == nullptr) {
      return {{u"ready"_s, false}};
    }

    const auto* pane = store_.session().findPane(found->pane_id);
    // What runs in the pane, `claude`, names the agent better than its title, which an agent rewrites.
    QString origin;

    if (pane != nullptr) {
      origin = pane->foreground.empty() ? toQString(pane->title) : toQString(pane->foreground);
    }

    return {
        {u"ready"_s, true},
        {u"title"_s, text(found->title)},
        {u"html"_s, text(found->html)},
        {u"origin"_s, origin},
    };
  }

  QString HtmlController::state(const QString& id) const {
    const auto document = idOf(id);
    const auto* found = document ? html::document(store_.session(), *document) : nullptr;
    QJsonObject state;

    if (found != nullptr) {
      for (const auto& entry : found->state.view()) {
        if (const auto value = jsonValue({entry.value.data(), static_cast<qsizetype>(entry.value.size())})) {
          state.insert(text(entry.key), *value);
        }
      }
    }

    return QString::fromUtf8(QJsonDocument{state}.toJson(QJsonDocument::Compact));
  }

  bool HtmlController::write(const QString& id, const QString& key, const QString& value) { // NOLINT(bugprone-easily-swappable-parameters): the page's telar.state.set(key, value), behind the document it belongs to
    const auto document = idOf(id);
    const auto key_bytes = key.toUtf8();
    const auto value_bytes = value.toUtf8();
    // What the runtime refuses is refused here, before it would close the connection.
    if (!document || key_bytes.isEmpty() || std::cmp_greater(key_bytes.size(), HtmlWireLimits::key_bytes) || std::cmp_greater(value_bytes.size(), HtmlWireLimits::value_bytes) || key_bytes.contains('\0')) {
      return false;
    }

    if (!value_bytes.isEmpty() && !jsonValue(value_bytes)) {
      return false;
    }

    const ds::Array<HtmlEntry, 1> entries{
        HtmlEntry{
            .key = {key_bytes.constData(), static_cast<std::size_t>(key_bytes.size())},
            .value = {value_bytes.constData(), static_cast<std::size_t>(value_bytes.size())},
            .origin = HtmlOrigin::user,
        },
    };

    html::write(store_.sessionMut(), *document, entries.view());
    return true;
  }

  void HtmlController::measured(int rows) {
    measure_timer_.stop();
    html::measured(store_.sessionMut(), static_cast<std::uint16_t>(std::clamp(rows, 0, most_rows)));
    changed();
  }

  QString HtmlController::shown(const QString& pane) const {
    bool parsed = false;
    const auto pane_id = pane.toULongLong(&parsed);
    const auto document = parsed ? html::shown(store_.session(), pane_id) : 0;

    return document == 0 ? QString{} : named(document);
  }

  void HtmlController::synchronize() {
    if (!html::measuring(store_.session())) {
      measure_timer_.stop();
    } else if (!measure_timer_.isActive()) {
      measure_timer_.start();
    }

    changed();
  }

}
