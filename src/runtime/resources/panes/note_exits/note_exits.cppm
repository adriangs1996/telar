export module telar.runtime.resources.panes.note_exits;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.sys.process;
import telar.runtime.resources.panes;

export namespace telar::runtime::resources::panes {

  // SIGCHLD says a child exited: the panes are reaped on the next refresh.
  struct NoteExits {
    using Triggers = dispatch::Triggers<dispatch::OnSignal<SIGCHLD>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>>;

    template <typename Resource>
    [[tbc::generic]] inline static void run(Resource& resource) {
      resource.noteExits();
    }
  };

}
