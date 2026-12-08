export module telar.runtime.resources.editor.configure;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.editor;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.nvim;
import telar.wire.runtime;

export namespace telar::runtime::resources::editor {

  // Takes a client's editor configuration, on the editor's worker: the Neovim of a pane asked
  // after it is prepared behind it, and starts on it.
  struct Configure {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimConfiguration>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Writes<Provision>>;

    template <Provisioning Provisions>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Provisions& provision, const telar::NvimConfiguration& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      auto done = provision.configure(request.files);

      if (done) {
        reply.send(RequestCompleted{.request_id = request.request_id});
      }

      return done;
    }
  };

}
