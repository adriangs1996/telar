export module telar.runtime.resources.panes.stream_graphics;

import telar.runtime.dispatch;
import telar.wire.graphics;

export namespace telar::runtime::resources::panes {

  // Streams a pane's images to a client within the credit it gives.
  struct StreamGraphics {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ConfigureGraphics, telar::GraphicsCredit, telar::RequestGraphicsSnapshot>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
