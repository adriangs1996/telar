module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.resources.panes;

import std;
import telar.platform.error;

namespace telar::runtime::resources::panes {

  std::string_view launchFailureCause(const std::exception& error) noexcept {
    if (dynamic_cast<const std::bad_alloc*>(&error) != nullptr) {
      return "OutOfMemory";
    }

    if (const auto* request = dynamic_cast<const RequestError*>(&error)) {
      return request->code() == FailureCode::resource_limit ? "PaneLimitReached" : "Unexpected";
    }

    if (const auto* system = dynamic_cast<const SystemError*>(&error)) {
      return sys::errorName(system->code());
    }

    return "Unexpected";
  }

  Screens::Screens(tbc::mut_a<PaneStore> panes) noexcept
      : panes_(panes) {}

}
