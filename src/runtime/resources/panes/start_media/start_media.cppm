export module telar.runtime.resources.panes.start_media;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.panes.media;

export namespace telar::runtime::resources::panes {

  // Gives the media worker what the panes printed since, last thing on every wake.
  struct StartMedia {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::start>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<MediaWork>>>;

    template <typename Media>
    [[tbc::generic]] inline static void run(Media& media, std::chrono::steady_clock::time_point /*now*/) {
      media.start();
    }
  };

}
