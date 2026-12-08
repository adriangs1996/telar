export module telar.runtime.resources.panes.stream_frames;

import telar.runtime.dispatch;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // The frames a client's attached panes send: what it applied, a fresh start, and how often.
  struct StreamFrames {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::FrameAck, telar::RequestSnapshot, telar::ConfigureFrameInterval>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Counts<diagnostics::RuntimeCounters>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(diagnostics::RuntimeCounters& counters, state::memory::ClientSession& client, const telar::FrameAck& request);

    static void run(diagnostics::RuntimeCounters& counters, state::memory::ClientSession& client, const telar::RequestSnapshot& request);

    static void run(diagnostics::RuntimeCounters& counters, state::memory::ClientSession& client, const telar::ConfigureFrameInterval& request);
  };

}
