export module telar.runtime.resources.review.act_on_cards;

import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.review;

export namespace telar::runtime::resources::review {

  // Acts on a review's cards, through the editor that shows them.
  struct ActOnCards {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimCardAction, telar::NvimSlotMeasured>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<ConcurrentMemory>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, ConcurrentMemory& memory, const state::memory::ClientSession& client, const telar::NvimCardAction& request) {
      const auto call = action(memory, request);

      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.review(call.view());
      });
    }

    // An older window measured a card the editor no longer keeps rows for.
    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& /*editors*/, ConcurrentMemory& /*memory*/, const state::memory::ClientSession& /*client*/, const telar::NvimSlotMeasured& /*request*/) {}

    // The editor's call for a button: one on a reply acts on that reply; the thread's own on the
    // thread.
    static tbc::val_a<ds::String<ConcurrentMemory>> action(tbc::mut_a<ConcurrentMemory> memory, const telar::NvimCardAction& request);
  };

}
