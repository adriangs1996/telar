export module telar.runtime.state.memory.shutdown;

import std;
import telar.runtime.dispatch;

export namespace telar::runtime::state::memory {

  // Whether the runtime was asked to stop, by a client or a signal; the loop ends once it was.
  struct Shutdown {
    static constexpr std::string_view owner = "shutdown";
    static constexpr dispatch::Place place = dispatch::Place::memory;

    bool requested = false;
  };

}
