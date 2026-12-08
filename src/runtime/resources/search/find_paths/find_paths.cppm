export module telar.runtime.resources.search.find_paths;

import telar.runtime.dispatch;
import telar.wire.editor;
import telar.runtime.resources.search.paths;
import telar.runtime.state.memory.clients;
import telar.base.memory.allocators;

export namespace telar::runtime::resources::search {

  // Finds paths by name.
  struct FindPaths {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::FindPaths>>;
    // The loop answers from an index it holds, or hands the query to the index's thread.
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Paths<ConcurrentMemory>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(Paths<ConcurrentMemory>& paths, state::memory::ClientSession& client, const telar::FindPaths& request);
  };

}
