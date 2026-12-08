module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.limits;

import telar.base.memory.containers;
import telar.runtime.state.memory.limits;
import std;
import telar.tbc;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.base.diagnostics;
import telar.wire.vocabulary;
import telar.wire.nvim;
import telar.wire.runtime;
import telar.runtime.terminal.control;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/limit_service.cppm
export {
  namespace telar::runtime::resources {

    // Limits the runtime and its clients reach. Any service may report one: a report is copied into a
    // fixed queue, and the runtime delivers the queue once no client is borrowed, recording each limit and
    // showing it to interactive clients. Nothing the service holds moves, so many services keep it.
    class [[tbc::shared]] Limits {
    public:
      Limits() = default;
      ~Limits() = default;
      Limits(const Limits&) = delete;
      Limits& operator=(const Limits&) = delete;
      Limits(Limits&&) = delete;
      Limits& operator=(Limits&&) = delete;

      // Records a client's report at once, so a query in the same batch sees it; a control client's report
      // that is due is shown at the next delivery.
      void receive(state::memory::Limits& limits, ClientSession& client, const ReportLimit& message);

      void report(const LimitReach& reach) noexcept;

      static void query(ClientSession& client, const QueryLimits& request);

      // Records the reported limits and shows those that are due.
      void deliver(state::memory::Limits& recorded_limits, state::memory::Clients& clients) noexcept;

    private:
      enum class Ledger : std::uint8_t {
        runtime,
        clients,
      };

      struct Reached {
        FixedText<LimitLedger::Row::name_bytes> name;
        FixedText<LimitLedger::Row::noun_bytes> noun;
        FixedText<LimitLedger::Row::route_bytes> route;
        std::uint64_t value = 0;
        ds::Option<std::uint64_t> requested;
      };

      void queueShow(Ledger ledger, std::size_t slot) noexcept;

      static bool admit(state::memory::Limits& limits, ClientSession& client) noexcept;

      static void show(state::memory::Clients& clients, const LimitLedger::Row& row) noexcept;

      static constexpr unsigned reports_per_second = 32;
      // The reports and shows held between two deliveries.
      static constexpr std::size_t held_reports = 32;
      static constexpr std::size_t held_shows = 64;

      ds::Array<Reached, held_reports> reached_{};
      std::size_t reports_ = 0;
      std::uint64_t dropped_ = 0;
      ds::Array<std::pair<Ledger, std::size_t>, held_shows> shown_{};
      std::size_t shows_ = 0;
    };

    // The limits as clients/deliver_limits calls them, with the ledger the composition binds:
    // what reached a limit is recorded there, and shown to the clients.
    struct LimitsDelivery {
      tbc::mut_a<Limits> limits;
      tbc::mut_a<state::memory::Limits> ledger;
    };

  }
}
