export module telar.runtime.resources.clients.expire_handshakes;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients.admission;

export namespace telar::runtime::resources::clients {

  // Drops the handshakes that took too long and ends the listener's rest, first on every wake.
  struct ExpireHandshakes {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::gather>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::clients::Admission>>>;

    template <typename Admission>
    [[tbc::generic]] inline static void run(Admission& admission, std::chrono::steady_clock::time_point now) {
      admission.expire(now);
    }
  };

}
