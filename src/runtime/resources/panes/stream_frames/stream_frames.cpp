module;
#include "telar_base/diagnostics/config.hpp"

module telar.runtime.resources.panes.stream_frames;

import std;
import telar.wire.vocabulary;

namespace telar::runtime::resources::panes {

  void StreamFrames::run([[maybe_unused]] diagnostics::RuntimeCounters& counters, state::memory::ClientSession& client, const telar::FrameAck& request) {
    if (auto* attachment = client.attachmentMut(request.pane_id)) {
      if (attachment->kind == PaneKind::nvim) {
        // An editor's client applied the frame it was last sent; an older one names nothing new.
        if (request.frame_id == attachment->editor_sent) {
          attachment->editor_seen = request.frame_id;
        }

        return;
      }

      attachment->frames.acknowledge(request.frame_id);
      TELAR_DIAGNOSTIC(counters.frames.merge(attachment->frames.takeCounters()));
    }
  }

  void StreamFrames::run(diagnostics::RuntimeCounters& /*counters*/, state::memory::ClientSession& client, const telar::RequestSnapshot& request) {
    if (auto* attachment = client.attachmentMut(request.pane_id)) {
      // An editor's client that starts over has no frame: the next one stands alone.
      attachment->editor_seen = 0;
      attachment->editor_sent = 0;
      attachment->frames.resynchronize();
    }
  }

  void StreamFrames::run(diagnostics::RuntimeCounters& /*counters*/, state::memory::ClientSession& client, const telar::ConfigureFrameInterval& request) {
    client.frame_interval = std::chrono::nanoseconds{request.interval_ns};
  }

}
