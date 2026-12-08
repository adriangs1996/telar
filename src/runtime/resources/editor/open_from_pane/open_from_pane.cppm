export module telar.runtime.resources.editor.open_from_pane;

import telar.runtime.dispatch;
import telar.runtime.resources.editor.remote_editor;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.editor;

export namespace telar::runtime::resources::editor {

  // Opens in an editor beside a pane what the pane points at, in one of the editors find_editors
  // found in the pane's tab when one opens it.
  struct OpenFromPane {
    using Triggers = dispatch::Triggers<dispatch::OnPassed<telar::OpenEditor>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<RemoteEditor>>;

    template <Reusing Editors>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Editors& editor, const telar::OpenEditor& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return editor.open(request, context, reply);
    }
  };

}
