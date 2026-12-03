module telar.gui.ui.design.controls;

import std;
import telar.gui.qt;

namespace telar::gui::qt {

  FormCompositionEvents::FormCompositionEvents(NativeFormField& receiver)
      : receiver_(receiver) {}

  void FormCompositionEvents::setActive(bool active) {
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

  bool FormCompositionEvents::nativeEventFilter(const QByteArray& event_type, void* message, [[maybe_unused]] qintptr* result) {
    [[tbc::unsafe("Qt hands a native event filter the event it dispatches: on cocoa, for mac_generic_NSEvent, a live NSEvent")]] {
      return cancelNativeComposition(receiver_, {event_type.constData(), static_cast<std::size_t>(event_type.size())}, message);
    }
  }

}
