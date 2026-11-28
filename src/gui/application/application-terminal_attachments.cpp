module telar.gui.application;

import std;

import telar.gui.features.terminal.attachments;
import telar.wire.clipboard;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::gui::application::terminal::attachments {

  namespace {

    Change report(Session& session, std::string_view message) {
      notifications::publish(session, {.level = NotificationLevel::failure, .title = "Could not paste the image", .message = message, .link = {}});

      return Change::notification;
    }

    // Sends the chunk that is due; false when the connection takes no request now.
    bool ask(Session& session) {
      const auto chunk = session.attachment_staging.next();
      if (!chunk) {
        return true;
      }

      const auto request = session.link.ask(*chunk);
      if (!request) {
        return false;
      }

      session.attachment_staging.asked(*request);

      return true;
    }

  }

  bool stages(const Session& session) noexcept {
    return session.speaks(ClientTag::stage_attachment);
  }

  bool stage(Session& session, AttachmentTarget target, std::span<const std::byte> png) {
    if (!stages(session) || !session.attachment_staging.begin(target, png)) {
      return false;
    }

    if (!ask(session)) {
      session.attachment_staging.reset();
      return false;
    }

    return true;
  }

  Change receive(Session& session, const AttachmentStaged& message) {
    const auto settled = session.attachment_staging.receive(message);

    switch (settled.outcome) {
    case AttachmentStaging::Outcome::ignored:
      return Change::none;
    case AttachmentStaging::Outcome::failed:
      return report(session, "The machine answered out of order");
    case AttachmentStaging::Outcome::advanced:
      if (!ask(session)) {
        session.attachment_staging.reset();
        return report(session, "The connection to the machine is busy");
      }

      return Change::none;
    case AttachmentStaging::Outcome::staged:
      break;
    }

    // The agent takes the path as the image it names: a pane that went, or that another program
    // took since, is given nothing.
    const auto* pane = findPane(session.panes, settled.target.pane_id);
    if (pane == nullptr || pane->generation != settled.target.pane_generation || !pane->attached || pane->exited) {
      return Change::none;
    }

    session.pasteBytes(pane->id, message.path);

    return Change::none;
  }

  ds::Option<Change> fail(Session& session, const RequestFailed& message) {
    if (!session.attachment_staging.fail(message.request_id)) {
      return ds::none;
    }

    return report(session, message.message);
  }

}
