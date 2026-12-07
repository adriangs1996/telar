export module telar.runtime.resources.workspaces.keep_places;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::workspaces {

  // Keeps the places a person goes back to, and lists them.
  struct KeepPlaces {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::KeepPlaces, telar::QueryPlaces>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
