export module telar.runtime.resources.files.change_files;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Lists, changes, undoes and commits changes of a repository.
  struct ChangeFiles {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::QueryChanges, telar::ChangeFiles, telar::UndoFileChanges, telar::CommitChanges>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
