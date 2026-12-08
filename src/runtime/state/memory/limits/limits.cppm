module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.state.memory.limits;

import std;
import telar.base.diagnostics;
import std;
import telar.runtime.dispatch;
import telar.wire.vocabulary;

// Interface: model/runtime_limits.cppm
export {
  namespace telar::runtime::state::memory {

    // The limits the runtime and its clients reached, which only the limits resource records.
    struct Limits {
      static constexpr std::string_view owner = "limits";
      static constexpr dispatch::Place place = dispatch::Place::memory;

      LimitLedger runtime;
      LimitLedger clients;
      std::uint64_t refused_reports = 0;
    };

  }
}
