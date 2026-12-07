export module telar.runtime.resources.search.find_text;

import telar.runtime.dispatch;
import telar.wire.editor;
import telar.runtime.resources.search.text_search;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;

export namespace telar::runtime::resources::search {

  // Finds text in files.
  struct FindText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::FindText>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<TextSearch>>;

    static void run(TextSearch& search, const telar::FindText& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
  };

}
