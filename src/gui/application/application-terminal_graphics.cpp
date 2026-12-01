module telar.gui.application;

import std;

import :access;
import telar.base.text.utf8;
import telar.gui.features.terminal.graphics;
import telar.gui.features.workbench;
import telar.gui.foundation.text;
import telar.wire.graphics;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::gui::application::terminal::graphics {

  namespace {

    namespace feature = features::terminal::graphics;

    // A graphics message the transport refuses means the connection is lost: the session
    // recovers it before the error reaches the caller.
    template <typename Message>
    void send(Session& session, const Message& message) {
      try {
        session.link.send(message);
      } catch (const std::exception& error) {
        Access::recoverRuntime(session, error.what());

        throw;
      }
    }

    BoundedText<max_notification_title_bytes> pauseTitle(const Session& session, std::uint64_t pane_id) {
      BoundedText<max_notification_title_bytes> title;

      title.append("Images paused");
      const auto* pane = findPane(session.panes, pane_id);
      const auto* tab = pane == nullptr ? nullptr : features::workbench::find(session.tabs, pane->location);
      const auto index = tab == nullptr ? 0 : tab->layout.displayIndex(pane_id);
      if (pane != nullptr && index != 0) {
        const std::string_view foreground{pane->foreground};
        const auto name = !foreground.empty() && inspectUtf8(foreground) == Utf8Validation::valid ? foreground : "shell";

        title.append(" in pane ");
        title.appendDecimal(static_cast<std::uint16_t>(index));
        title.append(": ");
        title.append(name);
      }

      return title;
    }

    void showPause(Session& session, features::notifications::LimitSlot slot, std::uint64_t pane_id) {
      const auto message = notifications::describeLimit(session, slot);
      const auto title = pauseTitle(session, pane_id);

      notifications::publish(session, {.level = NotificationLevel::warning, .target = {.kind = NotificationTarget::Kind::pane, .id = pane_id}, .title = title.view(), .message = message.view(), .link = {}, .duration_ns = features::notifications::LimitNotices::duration_ns});
    }

    void pause(Session& session, std::uint64_t pane_id, const feature::GraphicsLimitError& error) {
      const auto slot = notifications::countLimitReach(session, {.name = error.what(), .route = "runtime_message"}).slot;

      feature::pause(session.graphics, pane_id, Access::now(session), [&session](std::uint64_t paused_pane) {
        requestSnapshot(session, paused_pane);
      },
          [&session, slot](std::uint64_t paused_pane) {
            showPause(session, slot, paused_pane);
          });
    }

    template <typename Message, typename Source = std::nullptr_t>
    Change apply(Session& session, const Message& message, Source source = nullptr) {
      const auto pane_id = message.header.pane_id;
      auto* pane = findPaneMut(session.panes, pane_id);
      if (pane == nullptr || !pane->attached) {
        return Change::none;
      }

      bool changed = false;

      try {
        if constexpr (std::same_as<Message, GraphicsSnapshot>) {
          changed = pane->graphics.snapshot(message);
          if (changed) {
            const auto now = Access::now(session);

            feature::receive(session.graphics, pane_id, message.phase, now);
          }
        } else if constexpr (std::same_as<Message, GraphicsImage>) {
          changed = pane->graphics.image(message);
        } else if constexpr (std::same_as<Message, GraphicsSharedImage>) {
          changed = pane->graphics.sharedImage(message, source);
        } else if constexpr (std::same_as<Message, GraphicsImageChunk>) {
          changed = pane->graphics.chunk(message);
        } else if constexpr (std::same_as<Message, GraphicsPlacementMessage>) {
          changed = pane->graphics.placement(message);
        } else {
          changed = pane->graphics.erase(message);
        }
      } catch (const feature::GraphicsLimitError& error) {
        pause(session, pane_id, error);
      } catch (const feature::GraphicsResyncRequired&) {
        requestSnapshot(session, pane_id);
      }

      // Pausing and asking again reach the session, so the pane is found again for its credit.
      pane = findPaneMut(session.panes, pane_id);
      if (const auto credit = pane == nullptr ? 0 : pane->graphics.takeCredit(); credit != 0) {
        send(session, GraphicsCredit{pane_id, credit});
      }

      Access::changedPane(session) = pane_id;

      return changed ? Change::terminal : Change::none;
    }

  }

  bool paused(const Session& session, std::uint64_t pane_id) noexcept {
    return feature::paused(session.graphics, pane_id);
  }

  std::uint64_t recoveryRevision(const Session& session) noexcept {
    return feature::revision(session.graphics);
  }

  ds::Option<std::uint64_t> resumeDeadline(const Session& session) noexcept {
    return feature::deadline(session.graphics);
  }

  void resume(Session& session) {
    if (session.ready()) {
      feature::resume(session.graphics, Access::now(session), [&session](std::uint64_t pane_id) {
        requestSnapshot(session, pane_id);
      });
    }
  }

  void requestSnapshot(Session& session, std::uint64_t pane_id) {
    send(session, RequestGraphicsSnapshot{pane_id});
  }

  void focus(Session& session, std::uint64_t pane_id) {
    feature::focus(session.graphics, pane_id, Access::now(session), [&session](std::uint64_t paused_pane) {
      requestSnapshot(session, paused_pane);
    });
  }

  void forgetClosed(Session& session) {
    feature::forgetClosed(session.graphics, [&session](std::uint64_t pane_id) {
      return findPane(session.panes, pane_id) != nullptr;
    });
  }

  Change receive(Session& session, const GraphicsSnapshot& message) {
    return apply(session, message);
  }

  Change receive(Session& session, const GraphicsImage& message) {
    return apply(session, message);
  }

  Change receive(Session& session, const GraphicsSharedImage& message) {
    if (Access::sharesImages(session)) {
      return apply(session, message, Access::sharedImage(session, message.name));
    }

    throw EncodingError{"Shared graphics was not negotiated"};
  }

  Change receive(Session& session, const GraphicsImageChunk& message) {
    return apply(session, message);
  }

  Change receive(Session& session, const GraphicsPlacementMessage& message) {
    return apply(session, message);
  }

  Change receive(Session& session, const GraphicsDeleteImage& message) {
    return apply(session, message);
  }

  Change receive(Session& session, const GraphicsDeletePlacement& message) {
    return apply(session, message);
  }

}
