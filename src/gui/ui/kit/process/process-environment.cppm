export module telar.gui.ui.kit.process:environment;

import std;
import telar.gui.qt;
import telar.base.ds;

export namespace telar::gui::qt {

  class ProcessEnvironment {
  public:
    [[tbc::hot_path]] [[nodiscard]] inline ds::Option<std::string_view> operator()(std::string_view name) const {
      const QByteArray key{name.data(), static_cast<qsizetype>(name.size())};
      if (const auto found = values_.entries.constFind(key); found != values_.entries.cend()) {
        return view(found.value());
      }

      const auto value = qgetenv(key.constData());
      if (value.isNull()) {
        return {};
      }

      return view(values_.entries.insert(key, value).value());
    }

  private:
    [[tbc::hot_path]] [[nodiscard]] inline static std::string_view view(const QByteArray& value) noexcept {
      return {value.constData(), static_cast<std::size_t>(value.size())};
    }

    struct [[tbc::shared]] Values {
      QHash<QByteArray, QByteArray> entries;
    };

    mutable Values values_;
  };

}
