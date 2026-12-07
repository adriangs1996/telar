export module telar.runtime.resources.agents.refresh;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.resources.agents;
import telar.runtime.resources.agents.deferred_reports;
import telar.runtime.resources.agents.descriptions;
import telar.runtime.resources.agents.observations;
import telar.runtime.resources.agents.session_files;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;
import telar.platform.events;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // What the agents need between events: their panes observed, the reports held back for an
  // observation answered once it came, their states followed from what their panes show, and
  // their session files and descriptions asked for when due. Work that runs out of memory or
  // capacity tries again on the next wake.
  struct Refresh {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::refresh>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<Observing>>, dispatch::Writes<resources::Agents>, dispatch::Calls<dispatch::Of<DeferredReports>>, dispatch::Calls<dispatch::Requests>, dispatch::Calls<resources::Clients>, dispatch::Calls<dispatch::Of<resources::panes::Terminals>>, dispatch::Reads<ClientLayouts>, dispatch::Calls<dispatch::Of<resources::agents::SessionFiles>>, dispatch::Calls<dispatch::Of<resources::agents::Descriptions>>, dispatch::Calls<ConcurrentMemory>>;

    template <typename Observations, typename Reports, typename Requests, typename Terminals, typename Files, typename Descriptions, typename Announce>
    [[tbc::generic]] inline static void run(Observations& observing, resources::Agents& agents, Reports& reports, Requests& requests, resources::Clients& clients, Terminals& terminals, const ClientLayouts& layouts, Files& files, Descriptions& descriptions, ConcurrentMemory& memory, std::chrono::steady_clock::time_point now, const Announce& announce) {
      try {
        observing.service.refresh(observing.model, agents);
        replay(reports, requests, clients.sessions(), observing.model.panes, agents, memory, announce);
        agents.refresh(terminals, clients.sessions(), layouts);
        files.tick(agents, now);
        descriptions.tick(agents);
      } catch (const std::bad_alloc&) { // NOLINT(bugprone-empty-catch): work that runs out of memory tries again on the next wake
      } catch (const RequestError&) {   // NOLINT(bugprone-empty-catch): work that runs out of capacity tries again on the next wake
      }
    }

  private:
    // A due report runs as its client's next request, its payload and the client's frames held
    // apart from the client meanwhile; what it was answered waits for the clients to write it.
    template <typename Reports, typename Requests, typename Announce>
    [[tbc::generic]] inline static void replay(Reports& reports, Requests& requests, state::memory::Clients& clients, const PaneStore& panes, resources::Agents& agents, ConcurrentMemory& memory, const Announce& announce) {
      const auto due = reports.due(clients, panes, agents, ObservationTime::now());

      for (const auto identity : due.ids()) {
        auto* client = clients.find(identity);
        if (client == nullptr) {
          continue;
        }

        ds::Vec<Byte, ConcurrentMemory> payload{memory};

        reports.open(*client, payload);
        telar::runtime::Connection<ConcurrentMemory>::Frames frames{memory};

        client->connection.exchange(frames);
        bool answered = false;
        bool failed = false;

        try {
          if (!client->connection.flags().closing) {
            DecodeStorage storage{frames.decode.viewMut()};

            requests.run(identity, std::span<const Byte>{payload}, storage);
            answered = true;
          }
        } catch (...) {
          failed = true;
        }

        if (auto* current = clients.find(identity)) {
          if (failed) {
            current->connection.closeImmediately();
          }

          current->connection.exchange(frames);
          std::remove_cvref_t<Reports>::close(*current, payload);
          if (answered) {
            announce(state::memory::events::ClientAnswered{.client = identity});
          }
        }
      }
    }
  };

}
