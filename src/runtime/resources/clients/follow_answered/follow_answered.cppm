export module telar.runtime.resources.clients.follow_answered;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients.admission;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

export namespace telar::runtime::resources::clients {

  // A client answered apart from its connection's read is watched for writing, as serve watches
  // the clients it answered.
  struct FollowAnswered {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::ClientAnswered>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Clients>, dispatch::Calls<dispatch::Of<Admission>>>;

    template <typename Admission>
    [[tbc::generic]] inline static void run(state::memory::Clients& clients, Admission& admission, const state::memory::events::ClientAnswered& answered) {
      if (auto* client = clients.find(answered.client)) {
        admission.follow(*client);
      }
    }
  };

}
