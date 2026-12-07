module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.state.memory.limits;

import std;
import telar.runtime.state.memory.clients;
import telar.base.diagnostics;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: model/runtime_limits.cppm
export {
  namespace telar::runtime {

    struct RuntimeLimits {
      LimitLedger runtime;
      LimitLedger clients;
      std::uint64_t refused_reports = 0;
    };

  }
}
