module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.resources.limits;

import std;
import telar.base.ds;
import telar.runtime.state.memory.slot_store;
import telar.wire.clients;
import telar.base.ds;
import telar.runtime.state.memory.limits;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::resources {

  namespace {

    // A notification's text, written into a fixed buffer that keeps what fits, as snprintf truncates.
    class NotificationText {
    public:
      void appendText(std::string_view part) noexcept {
        const auto count = std::min(part.size(), bytes_.size() - length_);

        std::ranges::copy(std::span<const char>{part}.first(count), bytes_.viewMut().subspan(length_).begin());
        length_ += count;
      }

      void appendNumber(std::uint64_t value) noexcept {
        ds::Array<char, std::numeric_limits<std::uint64_t>::digits10 + 1> digits{};
        const auto view = digits.viewMut();
        const auto* const end = std::to_chars(view.data(), std::to_address(view.end()), value).ptr;

        appendText({view.data(), end});
      }

      [[nodiscard]] std::string_view view() const noexcept {
        return {bytes_.data(), length_};
      }

    private:
      static constexpr std::size_t capacity = 255;

      ds::Array<char, capacity> bytes_{};
      std::size_t length_ = 0;
    };

  }

  void Limits::receive(state::memory::Limits& limits, ClientSession& client, const ReportLimit& message) {
    if (!admit(limits, client)) {
      return;
    }

    const auto recorded = limits.clients.record(message.reach, message.hits);
    if (recorded.show && client.role == ClientRole::control) {
      queueShow(Ledger::clients, recorded.slot);
    }
  }

  void Limits::report(const LimitReach& reach) noexcept { // NOLINT(bugprone-exception-escape): every reach is named by the runtime's own literals, which fit the ledger's texts
    if (reports_ == reached_.size()) {
      dropped_ = saturatedAdd(dropped_, 1);
      return;
    }

    auto& copy = reached_.atMut(reports_++);

    copy.name.assign(reach.name);
    copy.noun.assign(reach.noun);
    copy.route.assign(reach.route);
    copy.value = reach.value;
    copy.requested = reach.requested;
  }

  void Limits::query(ClientSession& client, const QueryLimits& request) {
    client.connection.defer(request);
  }

  void Limits::deliver(state::memory::Limits& recorded_limits, state::memory::Clients& clients) noexcept {
    for (const auto& reached : std::span{reached_}.first(reports_)) {
      const auto recorded = recorded_limits.runtime.record({.name = reached.name.view(), .noun = reached.noun.view(), .value = reached.value, .requested = reached.requested, .route = reached.route.view()}, 1);
      if (recorded.show) {
        queueShow(Ledger::runtime, recorded.slot);
      }
    }

    reports_ = 0;
    if (dropped_ != 0) {
      recorded_limits.refused_reports = saturatedAdd(recorded_limits.refused_reports, dropped_);
      dropped_ = 0;
    }

    for (const auto& [ledger, slot] : std::span{shown_}.first(shows_)) {
      const auto rows = (ledger == Ledger::clients ? recorded_limits.clients : recorded_limits.runtime).rows();
      if (slot < rows.size()) {
        show(clients, rows[slot]);
      }
    }

    shows_ = 0;
  }

  void Limits::queueShow(Ledger ledger, std::size_t slot) noexcept {
    if (shows_ < shown_.size()) {
      shown_.atMut(shows_++) = {ledger, slot};
    }
  }

  bool Limits::admit(state::memory::Limits& limits, ClientSession& client) noexcept {
    const auto now = std::chrono::steady_clock::now();
    if (now - client.limit_report_window >= std::chrono::seconds{1}) {
      client.limit_report_window = now;
      client.limit_reports = 0;
    }

    if (client.limit_reports == reports_per_second) {
      limits.refused_reports = saturatedAdd(limits.refused_reports, 1);
      return false;
    }

    ++client.limit_reports;
    return true;
  }

  void Limits::show(state::memory::Clients& clients, const LimitLedger::Row& row) noexcept {
    NotificationText text;
    const auto reach = row.reach();
    const std::string_view separator = reach.noun.empty() ? "" : " ";

    text.appendText(reach.name);
    if (reach.requested) {
      text.appendText(": ");
      text.appendNumber(*reach.requested);
      text.appendText(separator);
      text.appendText(reach.noun);
      text.appendText("; limit ");
      text.appendNumber(reach.value);
    } else if (reach.value == 0) {
      text.appendText(": limit reached");
    } else {
      text.appendText(": limit ");
      text.appendNumber(reach.value);
      text.appendText(separator);
      text.appendText(reach.noun);
      text.appendText(" reached");
    }

    if (row.hits > 1) {
      text.appendText(" (");
      text.appendNumber(row.hits);
      text.appendText(" times)");
    }

    const Notification notification{NotificationBody{.level = NotificationLevel::warning, .duration_ms = 8000, .title = "Limit reached", .message = text.view()}};

    broadcast(clients, [](const ClientSession& client) {
      return client.role == ClientRole::interactive;
    },
        notification);
  }

}
