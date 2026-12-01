module telar.gui.ui.kit.input;

import telar.gui.qt;

namespace telar::gui::qt {

  NativeScrollFilter::~NativeScrollFilter() {
    if (auto* const application = QCoreApplication::instance(); installed_ && application != nullptr) {
      application->removeNativeEventFilter(this);
    }
  }

}
