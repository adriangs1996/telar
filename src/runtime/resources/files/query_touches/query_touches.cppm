export module telar.runtime.resources.files.query_touches;

import telar.runtime.dispatch;
import telar.runtime.resources.files.touches;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Lists the files the agents touched.
  struct QueryTouches {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::QueryTouches>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<Touches>>;

    static void run(Touches& touches, const telar::QueryTouches& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
  };

}
