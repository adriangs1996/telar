module telar.gui.application;

import std;

import :access;
import telar.base.diagnostics;
import telar.gui.features.notifications;
import telar.gui.foundation.core;
import telar.gui.foundation.system;
import telar.platform.events;
import telar.wire.agents;
import telar.wire.vocabulary;

namespace telar::gui::application::notifications {

  namespace {

    namespace feature = features::notifications;

    bool deliverHostNotification(Session& session, const NotificationInput& input) noexcept {
      if (session.configuration.notification_delivery != NotificationDelivery::system) {
        return false;
      }

      try {
        return Access::effects(session).postNotification(NotificationPayload::create(input.title, input.message));
      } catch (...) {
        return false;
      }
    }

    void startSound(Session& session, AgentSound sound) {
      try {
        if (!Access::effects(session).playSound(sound)) {
          feature::soundFailed(session.notifications);
        }
      } catch (...) {
        feature::soundFailed(session.notifications);
        throw;
      }
    }

  }

  const NotificationCenter& center(const Session& session) noexcept {
    return feature::center(session.notifications);
  }

  std::uint64_t revision(const Session& session) noexcept {
    return feature::revision(session.notifications);
  }

  void publish(Session& session, NotificationInput input) {
    publish(session, input, Access::now(session));
  }

  void publish(Session& session, NotificationInput input, std::uint64_t now_ns) {
    feature::publish(session.notifications, input, now_ns);

    static_cast<void>(deliverHostNotification(session, input));
  }

  bool advance(Session& session, std::uint64_t now_ns) noexcept {
    return feature::advance(session.notifications, now_ns);
  }

  bool dismiss(Session& session, NotificationId id) noexcept {
    return feature::dismiss(session.notifications, id, Access::now(session));
  }

  bool activate(Session& session, NotificationId id) {
    const auto target = feature::activate(session.notifications, id, Access::now(session));
    if (!target) {
      return false;
    }

    switch (target->kind) {
    case NotificationTarget::Kind::pane:
      workbench::focusPane(session, target->id);
      break;
    case NotificationTarget::Kind::tab: {
      const auto& tabs = session.tabs;
      const auto* const tab = std::ranges::find_if(tabs, [&](const auto& candidate) {
        return candidate->location.tab_id == target->id;
      });
      if (tab != tabs.end()) {
        workbench::selectTab(session, (*tab)->location);
      }
    } break;
    case NotificationTarget::Kind::workspace:
      workbench::selectWorkspace(session, {.kind = WorkspaceLocation::Kind::workspace, .id = target->id});
      break;
    case NotificationTarget::Kind::review:
      static_cast<void>(activity::review(session, target->id, ds::none));
      break;
    case NotificationTarget::Kind::none:
      break;
    }

    return true;
  }

  bool targetVisible(const Session& session, NotificationTarget target) noexcept {
    const auto* tab = activeTab(session.tabs, session.active_tab);

    return target.kind == NotificationTarget::Kind::pane && tab != nullptr && tab->layout.contains(target.id);
  }

  feature::LimitRecorded countLimitReach(Session& session, LimitReach reach) {
    const auto awake_ms = static_cast<std::int64_t>(Access::now(session) / NotificationInput::nanoseconds_per_millisecond);
    const feature::LimitTime sampled{.awake_ms = awake_ms, .real_ms = runtime::ObservationTime::now().milliseconds};
    auto& state = session.notifications;
    const auto recorded = feature::record(state, reach, sampled);
    if (const auto report = feature::takeReport(state, recorded.slot, awake_ms)) {
      bool delivered = false;

      try {
        delivered = session.link.report(*report);
      } catch (const std::exception&) {
        delivered = false;
      }

      if (!delivered) {
        feature::restoreReport(state, recorded.slot, report->hits);
      }
    }

    return recorded;
  }

  feature::LimitNotices::Description describeLimit(const Session& session, feature::LimitSlot slot) {
    return feature::describe(session.notifications, slot);
  }

  void reportLimit(Session& session, LimitReach reach) {
    const auto recorded = countLimitReach(session, reach);
    if (recorded.show) {
      const auto message = describeLimit(session, recorded.slot);

      publish(session, {.level = NotificationLevel::warning, .title = "Limit reached", .message = message.view(), .link = {}, .duration_ns = feature::LimitNotices::duration_ns});
    }
  }

  void completeSound(Session& session) {
    if (const auto next = feature::completeSound(session.notifications)) {
      startSound(session, *next);
    }
  }

  Change receive(Session& session, const Notification& message) {
    // What an agent changed since a send is told on its card: it takes the place of the window's own.
    if (message.target.kind == NotificationTarget::Kind::review) {
      for (std::size_t index = 0; index < center(session).items().size(); ++index) {
        const auto item = center(session).items()[index].id;
        const auto target = center(session).items()[index].target;

        if (target.id == message.target.id && (target.kind == NotificationTarget::Kind::pane || target.kind == NotificationTarget::Kind::review)) {
          static_cast<void>(dismiss(session, item));
        }
      }
    }

    publish(session, {.level = message.level, .target = message.target, .title = message.title, .message = message.message, .link = message.link, .duration_ns = static_cast<std::uint64_t>(message.duration_ms) * NotificationInput::nanoseconds_per_millisecond});

    return Change::notification;
  }

  Change receive(Session& session, const AgentSoundNotification& message) {
    const auto& agents = session.agents();
    const auto current = std::ranges::any_of(agents, [&](const auto& agent) {
      return agent.pane_id == message.pane_id && agent.pane_generation == message.pane_generation;
    });
    if (current) {
      const auto outcome = feature::requestSound(session.notifications, message.sound);
      if (outcome.state == feature::SoundRequestOutcome::State::start) {
        startSound(session, outcome.sound);
      }
    }

    return Change::none;
  }

}
