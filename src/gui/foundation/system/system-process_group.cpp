module telar.gui.foundation.system;

import std;
import telar.sys.process;

namespace telar::gui::inline foundation::inline system {

  void signalProcessGroup(std::int64_t process, bool force) noexcept {
    if (process <= 1 || process > std::numeric_limits<pid_t>::max()) {
      return;
    }

    [[tbc::unsafe("kill takes integers and touches no memory; process is above 1, so the group is never this one's, 0, or every process, -1")]] {
      (void)::kill(-static_cast<pid_t>(process), force ? SIGKILL : SIGTERM);
    }
  }

}
