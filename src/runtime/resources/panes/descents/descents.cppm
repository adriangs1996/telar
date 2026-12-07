module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.panes.descents;

import std;
import telar.tbc;

import telar.runtime.workers.request_worker;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.process_probe;

import telar.wire.monitor;

import telar.wire.vocabulary;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.client;

namespace telar::runtime {
  using namespace state::memory;
}

// descent_service
export {
  namespace telar::runtime::resources::panes {

    // Checks on a worker that a client's process descends from a pane. A request is held in its client
    // until the caller schedules the held checks.
    // Kept whole: tests instantiate it with their own fake Inspector (agents_test's TestProcessInspector).
    template <LineageInspector Inspector>
    class [[tbc::generic]] Descents {
    public:
      inline explicit Descents(const Inspector& inspector)
          : worker_(std::in_place, inspector) {}

      inline static void verify(const PaneStore& panes, ClientSession& client, const VerifyPaneDescent& request) {
        const auto* pane = findPane(panes, {.id = request.pane_id, .generation = request.pane_generation});
        if (pane == nullptr || pane->exit_status) {
          throw RequestError{FailureCode::pane_not_found, "Pane not found"};
        }

        if (client.pending_descent) {
          throw RequestError{FailureCode::resource_limit, "A descent verification is already pending"};
        }

        client.verified_pane = 0;
        client.verified_generation = 0;
        client.verified_lineage = {};
        if (!client.peer_identity || pane->process_id <= 0) {
          throw RequestError{FailureCode::foreign_process, "The process does not descend from this pane"};
        }

        client.pending_descent = DescentCheck{.client = client.id, .client_generation = client.generation, .pane = pane->id, .pane_generation = pane->generation, .request_id = request.request_id, .peer = *client.peer_identity, .root = pane->process_id};
        client.connection.flagsMut().read_paused = true;
      }

      inline void collect(Clients& clients, const PaneStore& panes) {
        if (!pending_) {
          return;
        }

        worker_.collect([&](const DescentProbe<Inspector>::Result& result) {
          pending_ = false;
          for (const auto& completed : std::span{result.checks}.first(result.count)) {
            finish(clients, panes, completed);
          }
        });

        schedule(clients);
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

      // Submits the held checks no worker runs yet.
      inline void schedule(Clients& clients) {
        if (pending_) {
          return;
        }

        typename DescentProbe<Inspector>::Request request;

        for (const auto* client : clients.items()) {
          if (client != nullptr && client->pending_descent && !client->descent_running && !client->connection.flags().closing) {
            request.checks.atMut(request.count++) = *client->pending_descent;
          }
        }

        if (request.count == 0 || !worker_.submit(request)) {
          return;
        }

        pending_ = true;
        for (const auto& check : std::span{request.checks}.first(request.count)) {
          if (auto* client = clients.find(check.client)) {
            client->descent_running = true;
          }
        }
      }

    private:
      inline static void finish(Clients& clients, const PaneStore& panes, const DescentProbe<Inspector>::Completion& completed) noexcept {
        const auto& check = completed.check;
        auto* client = clients.find(check.client);
        if (client == nullptr || client->generation != check.client_generation) {
          return;
        }

        client->pending_descent.reset();
        client->descent_running = false;
        client->connection.flagsMut().read_paused = false;
        if (client->connection.flags().closing) {
          return;
        }

        try {
          const auto* pane = findPane(panes, {.id = check.pane, .generation = check.pane_generation});
          if (pane == nullptr || pane->exit_status) {
            client->connection.send(RequestFailed{.request_id = check.request_id, .code = FailureCode::pane_not_found, .message = "Pane not found"});
          } else if (!completed.lineage.descends) {
            client->connection.send(RequestFailed{.request_id = check.request_id, .code = FailureCode::foreign_process, .message = "The process does not descend from this pane"});
          } else {
            client->verified_pane = pane->id;
            client->verified_generation = pane->generation;
            client->verified_lineage = completed.lineage;
            client->connection.send(RequestCompleted{.request_id = check.request_id});
          }
        } catch (...) {
          client->connection.flagsMut().closing = true;
        }
      }

      ObservationWorker<DescentProbe<Inspector>> worker_;
      bool pending_ = false;
    };

  }
}

export namespace telar::runtime::resources::panes {

  // The worker that checks the descents panes claim answered.
  struct DescentsChecked {};

}
