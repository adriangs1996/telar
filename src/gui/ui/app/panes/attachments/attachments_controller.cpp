module telar.gui.ui.app.panes.attachments;

import std;
import telar.gui.qt;
import telar.gui.ui.kit.input;
import telar.gui.ui.kit.models;
import telar.gui.application;
import telar.gui.foundation.actions;
import telar.base.ds;
import telar.gui.foundation.core;
import telar.gui.platform;
import telar.wire.vocabulary;

namespace telar::gui::qt {
  using Qt::StringLiterals::operator""_s;

  namespace {

    AttachmentMarkerPolicy markerPolicy(AgentAttachmentMarkers markers) noexcept {
      switch (markers) {
      case AgentAttachmentMarkers::stable_number:
        return AttachmentMarkerPolicy::stable_number;
      case AgentAttachmentMarkers::pasted_path:
        return AttachmentMarkerPolicy::pasted_path;
      case AgentAttachmentMarkers::none:
      case AgentAttachmentMarkers::ordered:
        return AttachmentMarkerPolicy::ordered;
      }

      // Markers outside the enum keep the ordered policy.
      return AttachmentMarkerPolicy::ordered;
    }

    // Ctrl+V, which an agent reads as "paste the clipboard's image".
    bool pastesImage(const TerminalKey& key) noexcept {
      return key.phase == KeyPhase::press && key.code == KeyChord::Key::character && (key.codepoint == 'v' || key.codepoint == 'V') && key.has(KeyChord::Modifier::control) && !key.has(KeyChord::Modifier::alt) && !key.has(KeyChord::Modifier::shift);
    }

  }

  AttachmentsController::AttachmentsController(Store& store, ApplicationAllocator& memory, QObject* parent)
      : QObject(parent),
        store_(store),
        shelf_(memory) {
    connect(&shelf_, &AttachmentShelf::changed, this, &AttachmentsController::shelfChanged);
    connect(&shelf_, &AttachmentShelf::adopted, this, &AttachmentsController::reconcileFrame);
    connect(&shelf_, &AttachmentShelf::dismissRequested, this, &AttachmentsController::dismiss);
    connect(&shelf_, &AttachmentShelf::captured, this, [this](qulonglong pane_id, qulonglong pane_generation, QByteArrayView png) {
      captured({.pane_id = pane_id, .pane_generation = pane_generation}, png);
    });

    connect(&shelf_, &AttachmentShelf::missed, this, [this](qulonglong pane_id, qulonglong pane_generation) {
      missed({.pane_id = pane_id, .pane_generation = pane_generation});
    });

    connect(&shelf_, &AttachmentShelf::failed, this, [this](const QString& message) {
      const auto bytes = message.toUtf8();

      application::notifications::publish(sourceMut().session, {.level = NotificationLevel::failure, .title = "Image preview failed", .message = {bytes.constData(), static_cast<std::size_t>(bytes.size())}, .link = {}});
      if (store_.machines().active() == source().key.machine.slot) {
        store_.commit();
      }
    });

    connect(&shelf_, &AttachmentShelf::quotaReached, this, [this](platform::ClipboardImageError error) {
      std::string_view name;
      std::string_view noun = "bytes";
      std::uint64_t value = 0;

      switch (error) {
      case platform::ClipboardImageError::source_bytes:
        name = "attachments.max_source_bytes";
        value = AttachmentLimits::maximum_source_bytes;
        break;
      case platform::ClipboardImageError::png_bytes:
        name = "attachments.max_png_bytes";
        value = AttachmentLimits::maximum_png_bytes;
        break;
      case platform::ClipboardImageError::pixels:
        name = "attachments.max_pixels";
        noun = "pixels";
        value = AttachmentLimits::maximum_pixels;
        break;
      case platform::ClipboardImageError::no_image:
      case platform::ClipboardImageError::changed:
      case platform::ClipboardImageError::invalid_image:
      case platform::ClipboardImageError::read_failed:
        return;
      }

      // An error outside the enum names no limit.
      if (name.empty()) {
        return;
      }

      application::notifications::reportLimit(sourceMut().session, {.name = name, .noun = noun, .value = value});
    });

    connect(&shelf_, &AttachmentShelf::evicted, this, [this](application::terminal::attachments::AttachmentEviction reason, qulonglong requested) {
      const bool items = reason == application::terminal::attachments::AttachmentEviction::items;

      application::notifications::reportLimit(sourceMut().session, {.name = items ? "attachments.max_items" : "attachments.max_retained_bytes", .noun = items ? "previews" : "bytes", .value = items ? AttachmentLimits::maximum_items : AttachmentLimits::maximum_retained_bytes, .requested = requested});
    });
  }

  AttachmentShelf* AttachmentsController::shelf() noexcept {
    return &shelf_;
  }

  bool AttachmentsController::modalOpen() const noexcept {
    return modal_open_;
  }

  void AttachmentsController::setDisplay(const application::window::DisplayMetrics& display) {
    display_ = display;
  }

  QVariantMap AttachmentsController::geometry() const {
    const auto& session = store_.session();
    const auto* const tab = session.activeTab();
    if (tab == nullptr || !shelf_.hasVisibleItems()) {
      return {};
    }

    const auto area = application::workbench::geometry(session).pixels(tab->layout.reservedArea());
    const auto density = display_.density;

    return {{u"x"_s, static_cast<double>(area.x) / density}, {u"y"_s, static_cast<double>(area.y) / density}, {u"width"_s, static_cast<double>(area.width) / density}, {u"height"_s, static_cast<double>(area.height) / density}};
  }

  QVariantMap AttachmentsController::modalGeometry() const {
    const auto density = display_.density;
    const auto& host = application::workbench::geometry(store_.session());
    const auto terminal = display_.geometry.terminal;
    const auto global = [&](Rect area) {
      area.x += terminal.x;
      area.y += terminal.y;

      return toQRectF(area, density);
    };

    const auto geometry = application::terminal::attachments::AttachmentModalGeometry::measure(host.cellArea());
    const auto bounds = host.pixels(geometry.bounds);
    const auto local = [&](CellRectangle cells) {
      auto area = host.pixels(cells);

      area.x -= bounds.x;
      area.y -= bounds.y;

      return toQRectF(area, density);
    };

    return {{u"host"_s, global(host.pixels(host.cellArea()))}, {u"bounds"_s, global(bounds)}, {u"title"_s, local(geometry.title)}, {u"close"_s, local(geometry.close)}, {u"image"_s, local(geometry.image)}, {u"footer"_s, local(geometry.footer)}};
  }

  void AttachmentsController::publishGeometry() {
    const auto& session = store_.session();
    const auto* const tab = session.activeTab();
    const auto shelf = tab != nullptr && shelf_.hasVisibleItems();
    const Inputs inputs{
        .host = application::workbench::geometry(session),
        .terminal = display_.geometry.terminal,
        .reserved = !shelf || tab == nullptr ? CellRectangle{} : tab->layout.reservedArea(),
        .density = display_.density,
        .shelf = shelf,
    };

    if (published_ != inputs) {
      published_ = inputs;
      geometryChanged();
    }
  }

  void AttachmentsController::shelfChanged() {
    const bool open = !shelf_.modal().isEmpty();
    if (open != modal_open_) {
      modal_open_ = open;
      modalChanged(open);
    }

    changed();
  }

  const MachineClient& AttachmentsController::source() const noexcept {
    if (source_) {
      if (const auto* const client = store_.find(*source_)) {
        return *client;
      }
    }

    return store_.client(application::machines::Machines::local_slot);
  }

  MachineClient& AttachmentsController::sourceMut() noexcept {
    if (source_) {
      if (auto* const client = store_.findMut(*source_)) {
        return *client;
      }
    }

    return store_.clientMut(application::machines::Machines::local_slot);
  }

  ds::Option<AttachmentPrompt> AttachmentsController::promptOf(const MachineClient& client) {
    const auto* const pane = client.session.focusedPane();
    if (pane == nullptr || !pane->attached || pane->exited) {
      return ds::none;
    }

    const auto& agents = client.session.agents();
    const auto* const agent = std::ranges::find_if(agents, [&](const auto& entry) {
      return entry.pane_id == pane->id && sameTab(entry.location, pane->location);
    });
    if (agent == agents.end() || agent->attachments == AgentAttachmentMarkers::none) {
      return ds::none;
    }

    // An agent on another machine is given its images only by a runtime that stages them.
    if (client.key.machine.slot != application::machines::Machines::local_slot && !application::terminal::attachments::stages(client.session)) {
      return ds::none;
    }

    return AttachmentPrompt{.source = client.key, .runtime_generation = client.runtime_generation, .target = {.pane_id = agent->pane_id, .pane_generation = agent->pane_generation}, .attachment_generation = pane->attachment_generation, .policy = markerPolicy(agent->attachments)};
  }

  void AttachmentsController::synchronize() {
    const auto& active = store_.client(store_.machines().active());

    // The shelf moves to the active machine once it shows an agent that takes images, and gives
    // the machine it leaves its rows back.
    if (promptOf(active) && source().key != active.key) {
      application::workbench::reserveBottom(sourceMut().session, ds::none);
      held_.reset();
      source_ = active.key;
    }

    const auto& client = source();
    const auto prompt = promptOf(client);
    const bool presented = store_.machines().active() == client.key.machine.slot;

    shelf_.setSource({.source = client.key, .runtime_generation = client.runtime_generation});
    shelf_.setPrompt(prompt, presented);
    ds::Option<PaneBottomReservation> reservation;

    if (prompt && shelf_.hasVisibleItems()) {
      reservation = PaneBottomReservation{.pane_id = prompt->target.pane_id};
    }

    application::workbench::reserveBottom(sourceMut().session, reservation);
  }

  bool AttachmentsController::interceptKey(QKeyEvent& event) {
    if (!modal_open_) {
      return false;
    }

    if (event.type() == QEvent::KeyPress && event.key() == Qt::Key_Escape) {
      shelf_.close();
    }

    return true;
  }

  void AttachmentsController::reconcileFrame(std::uint64_t pane_id) {
    const auto* const pane = sourceMut().session.findPane(pane_id);
    const auto& prompt = shelf_.capturePrompt();
    if (prompt && prompt->target.pane_id == pane_id && pane != nullptr && prompt->policy != AttachmentMarkerPolicy::ordered) {
      shelf_.reconcile(application::terminal::attachments::AttachmentMarkerScreen::from(pane->screen));
    }
  }

  void AttachmentsController::dismiss(std::uint64_t identity) try {
    synchronize();
    const auto target = shelf_.prompt() ? ds::Option{shelf_.prompt()->target.pane_id} : ds::none;
    const auto* const pane = target ? store_.session().findPane(*target) : nullptr;
    if (pane == nullptr || !pane->attached || pane->exited) {
      return;
    }

    const auto plan = shelf_.removalPlan(identity, application::terminal::attachments::AttachmentMarkerScreen::from(pane->screen));
    if (plan.limit) {
      std::string_view name;
      std::string_view noun = "editor steps";
      std::uint64_t value = 0;

      switch (*plan.limit) {
      case application::terminal::attachments::AttachmentMarkerReach::navigation:
        name = "attachments.max_marker_navigation_steps";
        value = AttachmentLimits::maximum_marker_navigation_steps;
        break;
      case application::terminal::attachments::AttachmentMarkerReach::path_cells:
        name = "attachments.path_marker.max_cells";
        value = application::terminal::attachments::PathAttachmentMarkers::maximum_cells;
        break;
      case application::terminal::attachments::AttachmentMarkerReach::keys:
        name = "attachments.max_removal_keys";
        noun = "keys";
        value = AttachmentLimits::maximum_removal_keys;
        break;
      }

      application::notifications::reportLimit(store_.sessionMut(), {.name = name, .noun = noun, .value = value, .requested = plan.requested});

      return;
    }

    if (plan.removal) {
      const application::terminal::attachments::AttachmentMarkerInput input{*plan.removal, pane->screen.modes()};
      // Read first: the session the pane lies in is borrowed whole to send the input.
      const auto pane_id = pane->id;

      store_.sessionMut().input(pane_id, input.view());
      static_cast<void>(shelf_.remove(identity));
    }
  } catch (const std::exception& error) {
    failed(QString::fromUtf8(error.what()));
  }

  bool AttachmentsController::takeKey(std::uint64_t pane_id, const QKeyEvent& event) try {
    if (store_.machines().active() == application::machines::Machines::local_slot || event.type() != QEvent::KeyPress) {
      return false;
    }

    const auto key = NativeKeyAdapter::terminalKey(event);
    if (!key || !pastesImage(*key)) {
      return false;
    }

    synchronize();
    const auto prompt = shelf_.prompt();
    if (!prompt || prompt->target.pane_id != pane_id) {
      return false;
    }

    // One image at a time: a Ctrl+V while one is taken or staged goes nowhere.
    if (held_ || source().session.attachment_staging.active()) {
      return true;
    }

    if (!shelf_.requestCapture()) {
      return false;
    }

    held_ = HeldPaste{.source = prompt->source, .target = prompt->target, .key = *key};

    return true;
  } catch (const std::exception& error) {
    failed(QString::fromUtf8(error.what()));

    return false;
  }

  void AttachmentsController::captured(AttachmentTarget target, QByteArrayView png) {
    if (!held_ || held_->target != target) {
      return;
    }

    const auto held = *std::exchange(held_, ds::none);
    auto* const client = store_.findMut(held.source);
    if (client == nullptr) {
      return;
    }

    if (!application::terminal::attachments::stage(client->session, target, std::as_bytes(std::span{std::string_view{png.constData(), static_cast<std::size_t>(png.size())}}))) {
      application::notifications::publish(client->session, {.level = NotificationLevel::failure, .title = "Could not paste the image", .message = "The machine takes no image now", .link = {}});
    }

    store_.commit();
  }

  void AttachmentsController::missed(AttachmentTarget target) {
    if (!held_ || held_->target != target) {
      return;
    }

    const auto held = *std::exchange(held_, ds::none);
    auto* const client = store_.findMut(held.source);
    if (client == nullptr) {
      return;
    }

    const auto* const pane = client->session.findPane(target.pane_id);
    if (pane == nullptr || pane->generation != target.pane_generation || !pane->attached || pane->exited) {
      return;
    }

    // The clipboard holds no image: the agent is given its Ctrl+V, as it would have been.
    const auto bytes = encodeKey(held.key, pane->screen.modes());

    client->session.input(target.pane_id, {bytes.constData(), static_cast<std::size_t>(bytes.size())});
  }

  void AttachmentsController::key(std::uint64_t pane_id, const TerminalKey& key) try {
    const bool capture = pastesImage(key);
    const bool named = key.code == KeyChord::Key::enter || key.code == KeyChord::Key::backspace || key.code == KeyChord::Key::erase;
    const bool modified = key.has(KeyChord::Modifier::control) || key.has(KeyChord::Modifier::alt);
    if (!capture && (!shelf_.prompt() || (!named && !modified))) {
      return;
    }

    synchronize();
    const auto& prompt = shelf_.prompt();
    if (!prompt || prompt->target.pane_id != pane_id) {
      return;
    }

    if (capture) {
      static_cast<void>(shelf_.requestCapture());
    }

    if (const auto* pane = store_.session().findPane(pane_id)) {
      shelf_.observeKey(key, application::terminal::attachments::AttachmentMarkerScreen::from(pane->screen));
    }
  } catch (const std::exception& error) {
    failed(QString::fromUtf8(error.what()));
  }

}
