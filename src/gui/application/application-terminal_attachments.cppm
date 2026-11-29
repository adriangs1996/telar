// Images attached to a pane's prompt as ui shows them: the types the shelf, its catalog, the
// clipboard capture and the preview hold, and the image a session stages on its machine for an
// agent's pane there. The shelf belongs to the window; the rows it takes from the panes are the
// workbench's (application::workbench::reserveBottom).
export module telar.gui.application:terminal_attachments;

import std;

import :session;
import telar.gui.features.terminal.attachments;
import telar.wire.clipboard;
import telar.wire.runtime;
import telar.base.ds;

export namespace telar::gui::application::terminal::attachments {

  using features::terminal::attachments::AttachmentCatalog;
  using features::terminal::attachments::AttachmentEviction;
  using features::terminal::attachments::AttachmentItem;
  using features::terminal::attachments::AttachmentMarkerDeletion;
  using features::terminal::attachments::AttachmentMarkerInput;
  using features::terminal::attachments::AttachmentMarkerPlan;
  using features::terminal::attachments::AttachmentMarkerReach;
  using features::terminal::attachments::AttachmentMarkerScreen;
  using features::terminal::attachments::AttachmentModalGeometry;
  using features::terminal::attachments::AttachmentPreviewBounds;
  using features::terminal::attachments::AttachmentPreviewSize;
  using features::terminal::attachments::AttachmentSnapshot;
  using features::terminal::attachments::AttachmentStaging;
  using features::terminal::attachments::ClipboardCaptureState;
  using features::terminal::attachments::PathAttachmentMarkers;

}

export namespace telar::gui::application::terminal::attachments {

  // Whether the session's runtime stages images for its agents' panes.
  [[nodiscard]] bool stages(const Session& session) noexcept;

  // Stages `png` on the session's machine for the agent of `target`'s pane, and pastes the path
  // of the file that holds it there once it arrived. False when the runtime stages no image, one
  // is already on its way, or the connection takes no request now.
  bool stage(Session& session, AttachmentTarget target, std::span<const std::byte> png);

}

// What the session's routing hands the staging; ui never calls these.
namespace telar::gui::application::terminal::attachments {

  Change receive(Session& session, const AttachmentStaged& message);

  // A failed request: none when it is not the chunk in flight.
  ds::Option<Change> fail(Session& session, const RequestFailed& message);

}
