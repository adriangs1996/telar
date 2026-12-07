export module telar.runtime.resources.panes.stream_frames;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Streams a pane's frames to a client at the pace it takes them.
  struct StreamFrames {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::FrameAck, telar::RequestSnapshot, telar::ConfigureFrameInterval>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
