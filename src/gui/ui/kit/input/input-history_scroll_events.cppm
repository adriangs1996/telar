export module telar.gui.ui.kit.input:history_scroll_events;

import std;
import telar.gui.qt;
import telar.gui.qt.platform;

export namespace telar::gui::qt {

  // The filter apart from its receiver's type: whether a class template's unused virtual members are
  // instantiated is up to each compiler, so the virtual ones live in this plain class.
  class NativeScrollFilter : public QAbstractNativeEventFilter {
  public:
    ~NativeScrollFilter() override;

    NativeScrollFilter(const NativeScrollFilter&) = delete;
    NativeScrollFilter& operator=(const NativeScrollFilter&) = delete;
    NativeScrollFilter(NativeScrollFilter&&) = delete;
    NativeScrollFilter& operator=(NativeScrollFilter&&) = delete;

    [[tbc::hot_path]] inline void setActive(bool active) {
      if (active == installed_) {
        return;
      }

      auto* const application = QCoreApplication::instance();
      if (application == nullptr) {
        return;
      }

      installed_ = active;
      if (active) {
        application->installNativeEventFilter(this);
      } else {
        application->removeNativeEventFilter(this);
      }
    }

    [[tbc::hot_path]] inline bool nativeEventFilter(const QByteArray& event_type, void* message, [[maybe_unused]] qintptr* result) override {
      return handler_(receiver_, {event_type.constData(), static_cast<std::size_t>(event_type.size())}, message);
    }

  protected:
    using Handler = bool (&)(void* receiver, std::string_view event_type, const void* message);

    [[tbc::hot_path]] inline NativeScrollFilter(void* receiver, Handler handler) noexcept
        : receiver_(receiver),
          handler_(handler) {}

  private:
    void* receiver_;
    Handler handler_;
    bool installed_ = false;
  };

  // Hands the application's native scroll events to `Receiver::handleNativeScroll` while active.
  template <typename Receiver>
  class HistoryScrollEvents final : public NativeScrollFilter {
  public:
    [[tbc::generic]] explicit HistoryScrollEvents(Receiver& receiver)
        : NativeScrollFilter{&receiver, handle} {}

  private:
    [[tbc::generic]] static bool handle(void* receiver, std::string_view event_type, const void* message) {
      [[tbc::unsafe("receiver is the Receiver this filter was made with, which holds the filter and so outlives it, and nativeEventFilter passes it back unchanged")]] {
        return static_cast<Receiver*>(receiver)->handleNativeScroll(event_type, message);
      }
    }
  };

  template <typename Receiver>
  class InactiveHistoryScrollEvents {
  public:
    [[tbc::generic]] explicit InactiveHistoryScrollEvents([[maybe_unused]] Receiver& receiver) noexcept {}

    [[tbc::generic]] void setActive([[maybe_unused]] bool active) noexcept {}
  };

  template <typename Receiver>
  using ActiveHistoryScrollEvents = std::conditional_t<platform::native_scroll_events, HistoryScrollEvents<Receiver>, InactiveHistoryScrollEvents<Receiver>>;

}
