export module telar.runtime.resources.files.query_touches;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Lists the files the agents touched.
  struct QueryTouches {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::QueryTouches>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
