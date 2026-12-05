module telar.gui.ui.kit.fonts;

import std;
import telar.gui.qt;
import telar.gui.foundation.text;

namespace telar::gui::qt {

  WindowFontCatalog::WindowFontCatalog(QQuickWindow& window)
      : QObject(&window),
        collection_(std::make_shared<const FontCollection>(FontCollection{.primary = ResidentFonts::resolveSource({}, {})})) {
    connect(&task_, &QFutureWatcher<Discovery>::finished, this, &WindowFontCatalog::complete);
  }

  WindowFontCatalog::~WindowFontCatalog() {
    task_.disconnect(this);
    if (running_) {
      task_.waitForFinished();
    }
  }

  WindowFontCatalog& WindowFontCatalog::forWindow(QQuickWindow& window) {
    auto* catalog = window.findChild<WindowFontCatalog*>(QString{}, Qt::FindDirectChildrenOnly);
    if (catalog == nullptr) {
      // The window owns it as its child.
      catalog = std::make_unique<WindowFontCatalog>(window).release();
    }

    if (catalog == nullptr) {
      std::terminate();
    }

    return *catalog;
  }

  const std::shared_ptr<const FontCollection>& WindowFontCatalog::collection() const noexcept {
    return collection_;
  }

  std::shared_ptr<const FontCollection> WindowFontCatalog::collectionFor(const std::shared_ptr<const FontAsset>& primary) {
    if (!primary) {
      throw std::invalid_argument{"MissingPrimaryFontAsset"};
    }

    if (primary == collection_->primary || (primary->match().path[0] != '\0' && fonts::sameFontMatch(primary->match(), collection_->primary->match()))) {
      return collection_;
    }

    for (auto entry = primary_collections_.begin(); entry != primary_collections_.end();) {
      if (entry.value().expired()) {
        entry = primary_collections_.erase(entry);
      } else {
        ++entry;
      }
    }

    auto collection = primary_collections_.value(primary.get()).lock();
    if (!collection) {
      auto updated = std::make_shared<FontCollection>(*collection_);

      updated->primary = primary;
      collection = std::move(updated);
      primary_collections_.insert(primary.get(), collection);
    }

    return collection;
  }

  bool WindowFontCatalog::busy() const noexcept {
    return running_;
  }

  void WindowFontCatalog::configure(const FontConfiguration& font) {
    const auto primary = ResidentFonts::resolveSource(QString::fromUtf8(font.family.view()), QString::fromUtf8(font.style.view()));
    if (primary == collection_->primary) {
      return;
    }

    collection_ = std::make_shared<const FontCollection>(FontCollection{.primary = primary});
    primary_collections_.clear();
    requests_ = {};
    use_ = {};
    ++generation_;
    fontsChanged();
  }

  void WindowFontCatalog::request(std::string_view text, fonts::FontRole preferred, const std::shared_ptr<const FontCollection>& collection) {
    const auto fonts = ResidentFonts::shared(collection ? collection : collection_);
    if (fonts::FontCoverage::covers(fonts->face(preferred), text)) {
      return;
    }

    GraphemeCursor cursor{text};

    while (const auto cluster = cursor.next()) {
      const auto role = fonts->source(*cluster, preferred);
      if (!role) {
        requests_.request(*cluster);
      } else if (const auto slot = fonts::fallbackIndex(*role)) {
        use_.touch(*slot);
      }
    }

    start();
  }

  WindowFontCatalog::Discovery WindowFontCatalog::discover(fonts::FontQuery query, std::uint64_t generation) {
    Discovery result{.query = query, .font = ds::none, .generation = generation};

    try {
      auto data = loadFallbackFontData(query);
      if (data) {
        const fonts::Face face{byteSpan(data->bytes), data->match};
        if (face.monochrome() && fonts::FontCoverage::covers(face, query.text())) {
          result.font = std::move(data);
        }
      }
    } catch (const std::exception&) {
      return result;
    }

    return result;
  }

  void WindowFontCatalog::start() {
    if (running_) {
      return;
    }

    const auto query = requests_.take();
    if (!query) {
      return;
    }

    try {
      const auto future = QtConcurrent::run([request = *query, generation = generation_] {
        return discover(request, generation);
      });

      running_ = true;
      task_.setFuture(future);
    } catch (const std::exception&) {
      static_cast<void>(requests_.finish(*query, fonts::FontDiscovery::missing));
    }
  }

  fonts::FontDiscovery WindowFontCatalog::adopt(const Discovery& result) {
    if (!result.font) {
      return fonts::FontDiscovery::missing;
    }

    for (std::size_t index = 0; index < collection_->count; ++index) {
      if (fonts::sameFontMatch(result.font->match, collection_->fallback[index]->match())) {
        return fonts::FontDiscovery::missing;
      }
    }

    const auto slot = use_.claim(collection_->count);
    if (!slot) {
      return fonts::FontDiscovery::deferred;
    }

    // A replaced slot's role names another face: views rebuild their font set from the new collection.
    auto updated = std::make_shared<FontCollection>(*collection_);

    updated->fallback.atMut(*slot) = std::make_shared<const FontAsset>(*result.font);
    updated->count = std::max(updated->count, *slot + 1);
    collection_ = std::move(updated);
    primary_collections_.clear();

    return fonts::FontDiscovery::adopted;
  }

  void WindowFontCatalog::complete() {
    const QPointer<WindowFontCatalog> lifetime{this};

    running_ = false;
    const auto result = task_.result();
    if (result.generation == generation_) {
      auto discovery = fonts::FontDiscovery::missing;

      try {
        discovery = adopt(result);
      } catch (const std::exception&) {
        discovery = fonts::FontDiscovery::missing;
      }

      if (requests_.finish(result.query, discovery)) {
        fontsChanged();
      }
    }

    if (lifetime) {
      start();
    }
  }

}
