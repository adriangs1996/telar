export module telar.runtime.resources.history.read_documents;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.html;

export namespace telar::runtime::resources::history {

  // Reads an HTML document of a pane, its page and its state, or lists the documents.
  struct ReadDocuments {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReadHtml>, dispatch::Control<telar::ListHtml>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    // Writes, though it answers a read: the reader lane's buffers change with each reply.
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::ReadHtml& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.readHtml(request, reply);
    }

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::ListHtml& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.listHtml(request, reply);
    }
  };

}
