export module telar.runtime.resources.files.change_files;

import telar.runtime.dispatch;
import telar.runtime.resources.files.directory;
import telar.runtime.resources.files.repository;
import telar.runtime.resources.files.changer;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Lists, changes, undoes and commits changes of a repository. A change comes from hold_changes,
  // once the editors it tells are ready for it.
  struct ChangeFiles {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::QueryChanges, telar::UndoFileChanges, telar::CommitChanges>, dispatch::OnPassed<telar::ChangeFiles>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<Directory>, dispatch::Writes<Repository>, dispatch::Writes<Changer>>;

    template <Listing Lister, Versioned Repositories, Changing Changes>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& /*directory*/, Repositories& repository, Changes& /*changer*/, const telar::QueryChanges& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return repository.changes(request, context.cancellation(), reply);
    }

    template <Listing Lister, Versioned Repositories, Changing Changes>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& directory, Repositories& /*repository*/, Changes& changer, const telar::ChangeFiles& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      // What is below a directory changes without the directory changing: no size stands.
      directory.forget();
      return changer.change(request, context.cancellation(), reply);
    }

    template <Listing Lister, Versioned Repositories, Changing Changes>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& directory, Repositories& /*repository*/, Changes& changer, const telar::UndoFileChanges& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      directory.forget();
      return changer.undo(request, reply);
    }

    template <Listing Lister, Versioned Repositories, Changing Changes>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Lister& /*directory*/, Repositories& /*repository*/, Changes& changer, const telar::CommitChanges& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return changer.commit(request, context.cancellation(), reply);
    }
  };

}
