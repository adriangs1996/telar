export module telar.runtime.resources.editor.prepare;

import std;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.editor;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // The Neovim a new editor pane runs, provisioned on the editor's worker behind the
  // configurations taken before it, and handed back to the loop, which starts it.
  struct Prepare {
    using Triggers = dispatch::Triggers<dispatch::OnPassed<telar::CreateNvimPane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<Provision>>;

    template <Provisioning Provisions>
    [[tbc::generic]] inline static void run(Provisions& provision, const telar::CreateNvimPane& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      provision.resolve();
      Prepared{.request_id = request.request_id, .program = provision.program(), .init = provision.ownInit()}.write(reply);
    }
  };

}
