export module telar.runtime.resources.history.store_documents;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.html;

export namespace telar::runtime::resources::history {

  // Keeps an HTML document of a pane, writes keys of its state, or forgets it: the history's
  // writer, which answers HtmlStored that watch_documents then tells every view.
  struct StoreDocuments {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::PutHtml>, dispatch::Control<telar::WriteHtmlState>, dispatch::Control<telar::RemoveHtml>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::PutHtml& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.putHtml(request, reply);
    }

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::WriteHtmlState& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.writeHtmlState(request, reply);
    }

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::RemoveHtml& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.removeHtml(request, reply);
    }
  };

}
