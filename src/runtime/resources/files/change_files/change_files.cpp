module telar.runtime.resources.files.change_files;

import std;

namespace telar::runtime::resources::files {

  void ChangeFiles::run(Directory& /*directory*/, Repository& repository, Changer& /*changer*/, const telar::QueryChanges& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    repository.changes(request, context.cancellation(), reply);
  }

  void ChangeFiles::run(Directory& directory, Repository& /*repository*/, Changer& changer, const telar::ChangeFiles& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    // What is below a directory changes without the directory changing: no size stands.
    directory.forget();
    changer.change(request, context.cancellation(), reply);
  }

  void ChangeFiles::run(Directory& directory, Repository& /*repository*/, Changer& changer, const telar::UndoFileChanges& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    directory.forget();
    changer.undo(request, reply);
  }

  void ChangeFiles::run(Directory& /*directory*/, Repository& /*repository*/, Changer& changer, const telar::CommitChanges& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    changer.commit(request, context.cancellation(), reply);
  }

}
