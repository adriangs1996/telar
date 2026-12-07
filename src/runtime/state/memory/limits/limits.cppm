module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.state.memory.limits;

import std;
import telar.base.diagnostics;
import telar.wire.vocabulary;

// Interface: model/runtime_limits.cppm
export {
  namespace telar::runtime::state::memory {

    struct Limits {
      LimitLedger runtime;
      LimitLedger clients;
      std::uint64_t refused_reports = 0;
    };

  }
}
