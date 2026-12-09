module telar.gui.application;

import std;
import telar.gui.features.notifications;
import telar.gui.foundation.terminal;
import telar.tbc;
import telar.gui.foundation.core;
import telar.gui.features.terminal.graphics;
import telar.config.client;
import telar.config.runtime;
import telar.wire.clients;
import telar.wire.layout;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.shell.syntax;

namespace telar::gui::application {

  Change Session::apply(const ClientCommand& message, ClientCommandHandler& handler) {
    CompleteClientCommand reply;

    static_cast<ClientCommand&>(reply) = message;
    // The reply starts as the command, text included: the actions
    // whose text is only a request argument clear it.
    reply.status = ClientCommandStatus::applied;
    auto change = Change::model;

    try {
      if (message.status != ClientCommandStatus::request) {
        throw EncodingError{"Invalid routed command status"};
      }

      // A page is measured once it loaded: the measure is answered then, by html::measured.
      if (message.action == ClientAction::html_measure) {
        if (!html::command(*this, message)) {
          throw std::runtime_error{"A document is measured already, or the command names none"};
        }

        return Change::html;
      }

      change = executeCommand(message, reply, handler);
    } catch (const std::exception& error) {
      reply.status = ClientCommandStatus::failed;
      reply.text = error.what();
      link.send(reply);

      return Change::none;
    }

    link.send(reply);

    return change;
  }

  Change Session::executeCommand(const ClientCommand& message, tbc::mut_a<CompleteClientCommand> reply, ClientCommandHandler& handler) { // NOLINT(readability-function-size): one case per client action, every one listed as -Wswitch asks
    switch (message.action) {
    case ClientAction::layout_get:
      reply.text = workbench::exportLayout(*this);

      return Change::none;
    case ClientAction::layout_apply:
      workbench::importLayout(*this, message.text);
      reply.text = {};

      return Change::model;
    case ClientAction::tab_next:
    case ClientAction::tab_previous:
    case ClientAction::workspace_select:
    case ClientAction::tab_create:
    case ClientAction::tab_select:
      executeNavigationCommand(message, reply);

      return Change::model;
    case ClientAction::pane_create:
    case ClientAction::pane_split:
    case ClientAction::pane_close:
    case ClientAction::pane_focus:
    case ClientAction::pane_resize:
    case ClientAction::pane_fullscreen:
    case ClientAction::pane_scroll:
    case ClientAction::pane_copy:
      executePaneCommand(message, reply);

      return Change::model;
    case ClientAction::sidebar_get:
    case ClientAction::sidebar_show:
    case ClientAction::sidebar_hide:
    case ClientAction::sidebar_resize:
      return executeSidebarCommand(message, reply);
    case ClientAction::workspace_list_collapse:
    case ClientAction::workspace_list_expand:
      setWorkspaceListCollapsed(message.action == ClientAction::workspace_list_collapse);

      return Change::sidebar;
    case ClientAction::client_clipboard_copy:
      clipboard_.assign(message.text);
      reply.text = {};
      reply.status = ClientCommandStatus::admitted;

      return Change::clipboard;
    case ClientAction::notification_dismiss:
      if (!notifications::dismiss(*this, notifications::NotificationId{message.target_id})) {
        throw EncodingError{"NotificationNotFound"};
      }

      return Change::notification;
    case ClientAction::editor_open: {
      // The tab of the pane the command came from, when this window shows it, is where its
      // editor is looked for; otherwise the focused pane's.
      const auto* named = message.target_id == 0 ? nullptr : findPane(message.target_id);
      const auto* source = named != nullptr && active_tab && sameTab(named->location, *active_tab) ? named : application::focusedPane(panes, tabs, active_tab);
      const auto line = static_cast<std::uint32_t>(std::clamp<std::int64_t>(message.value, 0, std::numeric_limits<std::uint32_t>::max()));

      if (source == nullptr || !nvim::edit(*this, source->id, {.path = message.text, .line = line})) {
        throw EncodingError{"EditorUnavailable"};
      }

      reply.status = ClientCommandStatus::admitted;
      reply.text = {};

      return Change::model;
    }
    case ClientAction::review_open: {
      const auto* named = message.target_id == 0 ? nullptr : findPane(message.target_id);
      const auto* source = named != nullptr && active_tab && sameTab(named->location, *active_tab) ? named : application::focusedPane(panes, tabs, active_tab);

      if (source == nullptr || !nvim::review(*this, source->id, message.text)) {
        throw EncodingError{"EditorUnavailable"};
      }

      reply.status = ClientCommandStatus::admitted;
      reply.text = {};

      return Change::model;
    }
    case ClientAction::html_open:
      if (!html::command(*this, message)) {
        throw EncodingError{"PaneCreationUnavailable"};
      }

      reply.status = ClientCommandStatus::admitted;

      return Change::model;
    // Answered once the page measured, before the switch.
    case ClientAction::html_measure:
      throw EncodingError{"Invalid html command"};
    case ClientAction::client_open_goto:
    case ClientAction::client_open_history:
    case ClientAction::client_copy_mode:
    case ClientAction::client_open_link:
    case ClientAction::config_reload:
    case ClientAction::config_show:
    case ClientAction::plugin_list:
    case ClientAction::plugin_get:
    case ClientAction::plugin_enable:
    case ClientAction::plugin_disable:
    case ClientAction::plugin_run:
      break;
    }

    // The client's own actions, and one outside the enum, go to the handler.
    handler(message, reply);

    return Change::none;
  }

  void Session::executeNavigationCommand(const ClientCommand& message, CompleteClientCommand& reply) {
    switch (message.action) {
    case ClientAction::tab_next:
    case ClientAction::tab_previous: {
      if (!active_tab) {
        throw EncodingError{"NoActiveTab"};
      }

      const auto before = *active_tab;

      workbench::selectTabBeside(*this, message.action == ClientAction::tab_next ? 1 : -1);
      reply.status = sameTab(before, *active_tab) ? ClientCommandStatus::applied : ClientCommandStatus::admitted;
      break;
    }
    case ClientAction::workspace_select: {
      if (message.target_id == 0) {
        throw EncodingError{"InvalidWorkspaceId"};
      }

      const WorkspaceLocation location{.kind = WorkspaceLocation::Kind::workspace, .id = message.target_id};

      if (std::ranges::none_of(workspace_list, [&](const auto& workspace) {
            return workspace.location.kind == WorkspaceLocation::Kind::workspace && workspace.location.id == message.target_id;
          })) {
        throw EncodingError{"WorkspaceNotFound"};
      }

      if (active_tab && sameWorkspace(active_tab->workspace, location)) {
        break;
      }

      if (!workbench::selectWorkspace(*this, location)) {
        throw EncodingError{"ClientBusy"};
      }

      reply.status = ClientCommandStatus::admitted;
      break;
    }
    case ClientAction::tab_create:
      if (workbench::createTab(*this, message.text) != TabCreationOutcome::requested) {
        throw EncodingError{"ClientBusy"};
      }

      reply.text = {};
      reply.status = ClientCommandStatus::admitted;
      break;
    case ClientAction::tab_select: {
      const auto* const tab = std::ranges::find_if(tabs, [&](const auto& entry) {
        return entry->location.tab_id == message.target_id;
      });
      if (message.target_id == 0 || tab == tabs.end()) {
        throw EncodingError{"TabNotFound"};
      }

      if (active_tab && sameTab(*active_tab, (*tab)->location)) {
        break;
      }

      workbench::selectTab(*this, (*tab)->location);
      reply.status = ClientCommandStatus::admitted;
      break;
    }
    case ClientAction::pane_create:
    case ClientAction::pane_split:
    case ClientAction::pane_close:
    case ClientAction::pane_focus:
    case ClientAction::pane_resize:
    case ClientAction::pane_fullscreen:
    case ClientAction::pane_scroll:
    case ClientAction::sidebar_get:
    case ClientAction::sidebar_show:
    case ClientAction::sidebar_hide:
    case ClientAction::sidebar_resize:
    case ClientAction::workspace_list_expand:
    case ClientAction::workspace_list_collapse:
    case ClientAction::client_open_goto:
    case ClientAction::client_open_history:
    case ClientAction::client_copy_mode:
    case ClientAction::notification_dismiss:
    case ClientAction::client_open_link:
    case ClientAction::client_clipboard_copy:
    case ClientAction::pane_copy:
    case ClientAction::layout_get:
    case ClientAction::layout_apply:
    case ClientAction::config_reload:
    case ClientAction::config_show:
    case ClientAction::plugin_list:
    case ClientAction::plugin_get:
    case ClientAction::plugin_enable:
    case ClientAction::plugin_disable:
    case ClientAction::plugin_run:
    case ClientAction::editor_open:
    case ClientAction::review_open:
    case ClientAction::html_measure:
    case ClientAction::html_open:
      throw EncodingError{"Invalid navigation command"};
    }
  }

  void Session::admitPaneSplit(ClientLayoutAxis axis, CompleteClientCommand& reply) {
    if (!workbench::split(*this, axis)) {
      throw EncodingError{"PaneCreationUnavailable"};
    }

    reply.status = ClientCommandStatus::admitted;
  }

  void Session::executePaneCommand(const ClientCommand& message, CompleteClientCommand& reply) {
    switch (message.action) {
    case ClientAction::pane_create:
      admitPaneSplit(ClientLayoutAxis::horizontal, reply);
      break;
    case ClientAction::pane_split:
      if (message.text != "horizontal" && message.text != "vertical") {
        throw EncodingError{"InvalidSplitAxis"};
      }

      focusCommandPane(message.target_id);
      admitPaneSplit(message.text == "horizontal" ? ClientLayoutAxis::horizontal : ClientLayoutAxis::vertical, reply);
      reply.text = {};
      break;
    case ClientAction::pane_close:
      focusCommandPane(message.target_id);
      if (!workbench::closePane(*this, message.target_id)) {
        throw EncodingError{"PaneClosureUnavailable"};
      }

      reply.status = ClientCommandStatus::admitted;
      break;
    case ClientAction::pane_focus:
      focusCommandPane(message.target_id);
      break;
    case ClientAction::pane_resize: {
      const auto direction = parseDirection(message.text);

      focusCommandPane(message.target_id);
      if (!workbench::resizeToward(*this, direction)) {
        throw EncodingError{"PaneResizeUnavailable"};
      }

      reply.text = {};
    } break;
    case ClientAction::pane_fullscreen: {
      focusCommandPane(message.target_id);
      workbench::toggleFullscreen(*this);
      const auto* tab = activeTab();
      if (tab == nullptr) {
        throw EncodingError{"PaneFullscreenUnavailable"};
      }

      reply.value = static_cast<std::int64_t>(tab->fullscreen);
    } break;
    case ClientAction::pane_scroll:
      if (message.value < std::numeric_limits<std::int32_t>::min() || message.value > std::numeric_limits<std::int32_t>::max()) {
        throw EncodingError{"InvalidScrollDelta"};
      }

      if (!commandPane(message.target_id).attached || features::terminal::copy_mode::view(copy_mode).active()) {
        throw EncodingError{"PaneViewportUnavailable"};
      }

      scroll({.pane_id = message.target_id, .rows = -message.value});
      break;
    case ClientAction::pane_copy:
      if (!commandPane(message.target_id).attached) {
        throw EncodingError{"TerminalPaneNotAttached"};
      }

      link.send(CopyRangeParser::parse(message.target_id, message.text));
      reply.text = {};
      reply.status = ClientCommandStatus::admitted;
      break;
    case ClientAction::workspace_select:
    case ClientAction::tab_create:
    case ClientAction::tab_select:
    case ClientAction::tab_next:
    case ClientAction::tab_previous:
    case ClientAction::sidebar_get:
    case ClientAction::sidebar_show:
    case ClientAction::sidebar_hide:
    case ClientAction::sidebar_resize:
    case ClientAction::workspace_list_expand:
    case ClientAction::workspace_list_collapse:
    case ClientAction::client_open_goto:
    case ClientAction::client_open_history:
    case ClientAction::client_copy_mode:
    case ClientAction::notification_dismiss:
    case ClientAction::client_open_link:
    case ClientAction::client_clipboard_copy:
    case ClientAction::layout_get:
    case ClientAction::layout_apply:
    case ClientAction::config_reload:
    case ClientAction::config_show:
    case ClientAction::plugin_list:
    case ClientAction::plugin_get:
    case ClientAction::plugin_enable:
    case ClientAction::plugin_disable:
    case ClientAction::plugin_run:
    case ClientAction::editor_open:
    case ClientAction::review_open:
    case ClientAction::html_measure:
    case ClientAction::html_open:
      throw EncodingError{"Invalid pane command"};
    }
  }

  Change Session::executeSidebarCommand(const ClientCommand& message, CompleteClientCommand& reply) {
    bool changed = false;

    if (message.action == ClientAction::sidebar_resize) {
      const auto width = SidebarColumns::clamp(host_columns_, message.value);

      changed = width != sidebar_columns_;
      sidebar_columns_ = width;
      if (changed) {
        workbench::retainLayout(*this);
      }
    } else if (message.action != ClientAction::sidebar_get) {
      changed = configuration.sidebar_visible != (message.action == ClientAction::sidebar_show);
      if (changed) {
        setSidebarVisible(message.action == ClientAction::sidebar_show);
      }
    }

    reply.value = sidebar_columns_;
    reply.text = configuration.sidebar_visible ? "visible" : "hidden";

    return changed ? Change::sidebar : Change::none;
  }

  PaneDirection Session::parseDirection(std::string_view text) {
    if (text == "left") {
      return PaneDirection::left;
    }

    if (text == "right") {
      return PaneDirection::right;
    }

    if (text == "up") {
      return PaneDirection::up;
    }

    if (text == "down") {
      return PaneDirection::down;
    }

    throw EncodingError{"Invalid pane direction"};
  }

  const Pane<Memory>& Session::commandPane(std::uint64_t identity) const {
    const auto* pane = findPane(identity);
    if (pane == nullptr || !active_tab || !sameTab(pane->location, *active_tab)) {
      throw EncodingError{"Pane does not belong to the active tab"};
    }

    return *pane;
  }

  void Session::focusCommandPane(std::uint64_t identity) {
    workbench::focusPane(*this, commandPane(identity).id);
  }

  Change Session::apply(const PaneFocusCommand& message) {
    auto outcome = PaneFocusOutcome::source_not_focused;
    const auto* source = focusedPane();
    if (source != nullptr && source->id == message.pane_id && source->generation == message.pane_generation) {
      const auto neighbor = workbench::neighbor(*this, message.direction);

      outcome = neighbor == 0 ? PaneFocusOutcome::no_neighbor : PaneFocusOutcome::focused;
      if (neighbor != 0) {
        workbench::focusPane(*this, neighbor);
      }
    }

    const auto* focused = focusedPane();

    link.send(CompletePaneFocus{.requester = message.requester, .request_id = message.request_id, .pane_id = message.pane_id, .pane_generation = message.pane_generation, .outcome = outcome, .focused_pane_id = focused == nullptr ? 0 : focused->id});

    return Change::model;
  }

}
