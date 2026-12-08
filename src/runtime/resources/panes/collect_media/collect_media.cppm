export module telar.runtime.resources.panes.collect_media;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes.media;

export namespace telar::runtime::resources::panes {

  // Applies what the media worker made of the panes' images and links, when it answers and first
  // thing on every wake.
  struct CollectMedia {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<MediaProcessed>, dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::gather>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<MediaWork>>>;

    template <typename Media>
    [[tbc::generic]] inline static void run(Media& media, MediaProcessed /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      media.collect();
    }

    template <typename Media>
    [[tbc::generic]] inline static void run(Media& media, std::chrono::steady_clock::time_point /*now*/) {
      media.collect();
    }
  };

}
