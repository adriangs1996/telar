export module telar.runtime.resources.files.browse;

import telar.runtime.dispatch;
import telar.runtime.resources.files.directory;
import telar.runtime.resources.files.repository;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Lists, measures and inspects directories and files.
  struct Browse {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ListDirectory, telar::MeasureDirectory, telar::InspectFile, telar::LocateHome>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<Directory>, dispatch::Writes<Repository>>;

    template <Listing Lister, Versioned Repositories>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& directory, Repositories& /*repository*/, const telar::ListDirectory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return directory.list(request, reply);
    }

    template <Listing Lister, Versioned Repositories>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& directory, Repositories& /*repository*/, const telar::MeasureDirectory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return directory.measure(request, context.cancellation(), reply);
    }

    template <Listing Lister, Versioned Repositories>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& /*directory*/, Repositories& repository, const telar::InspectFile& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return repository.inspect(request, context.cancellation(), reply);
    }

    static void run(Directory& directory, Repository& repository, const telar::LocateHome& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
  };

}
