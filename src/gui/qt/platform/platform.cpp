module telar.gui.qt.platform;

import std;
import telar.base.ds;
import telar.gui.foundation.core;
import telar.gui.platform;
#ifndef __APPLE__
import telar.gui.qt;
#endif

namespace telar::gui::platform {

#ifdef __APPLE__
  ClipboardImageMonitor::ClipboardImageMonitor(ApplicationAllocator& memory) noexcept
      : memory_(memory) {}

  void ClipboardImageMonitor::cancel() noexcept {}

  ClipboardImageSource ClipboardImageMonitor::snapshot() {
    [[tbc::unsafe("this snapshot runs on the GUI thread, its own precondition")]] {
      return ClipboardImageSource::snapshot(memory_);
    }
  }
#else
  bool FileDrag::give(const QWindow&, std::span<const DraggedOut>, const PromiseAsked&) noexcept {
    return false;
  }

  void FileDrag::end(std::uint64_t, std::string_view) noexcept {}

  ds::Option<NativeScrollInput> nativeScrollInput(std::string_view, const void*, const QWindow&) noexcept {
    return {};
  }
#endif

}
