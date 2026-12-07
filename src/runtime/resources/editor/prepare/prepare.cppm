export module telar.runtime.resources.editor.prepare;

import std;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.editor.provision;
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

    static void run(Provision& provision, const telar::CreateNvimPane& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);
  };

  // What Prepare hands back: the request it prepared, the program and telar's own init.lua, as
  // `request id (8) | program length (4) | program | init`.
  struct Prepared {
    std::uint64_t request_id = 0;
    std::string_view program;
    std::string_view init;

    void write(EncodedReply<ConcurrentMemory>& reply) const;

    // Views `bytes`, what the worker handed back; none when they do not hold one.
    [[nodiscard]] static ds::Option<Prepared> read(std::span<const Byte> bytes) noexcept;
  };

}
