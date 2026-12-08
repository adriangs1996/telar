module telar.runtime.resources.workspaces;

import telar.wire.content;
import telar.runtime.nvim.frames;
import telar.platform.process;
import telar.platform.error;
import telar.platform.paths;
import telar.plugins;
import telar.runtime.terminal.text_reader;
import telar.runtime.agent_observation.pane_observer.processor;
import telar.base.ds;
import telar.runtime.state.memory.workspace_notifications;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::resources {

  tbc::val_a<std::string_view> workspaces::ownDirectory(tbc::mut_a<resources::workspaces::LaunchDirectory> storage, std::string_view directory) {
    if (directory.size() > launch_directory_bytes) {
      throw RequestError{FailureCode::invalid_request, "working directory is too long"};
    }

    storage.assign(directory);
    return storage.view();
  }

  tbc::val_a<Launch> workspaces::resolveLaunchDirectory(const RuntimeModel& model, const ClientSession& client, tbc::val_a<Launch> launch, tbc::mut_a<resources::workspaces::LaunchDirectory> directory, LaunchDirectoryScope scope) {
    if (launch.cwd_source == 0) {
      // A window on another machine sends `~` as typed: only this runtime knows the home it means.
      if (launch.cwd == "~" || launch.cwd.starts_with("~/")) {
        const auto below = launch.cwd.substr(1);
        const auto home = processHome();
        if (!home.starts_with('/')) {
          throw RequestError{FailureCode::invalid_request, "HOME is not an absolute path"};
        }

        if (home.size() + below.size() > launch_directory_bytes) {
          throw RequestError{FailureCode::invalid_request, "working directory is too long"};
        }

        ds::Array<char, launch_directory_bytes> joined{};

        std::ranges::copy(below, std::ranges::copy(home, joined.viewMut().begin()).out);
        launch.cwd = resources::workspaces::ownDirectory(directory, {joined.data(), home.size() + below.size()});
      }

      return launch;
    }

    const auto* pane = model.panes.find(launch.cwd_source);
    if (client.attachment(launch.cwd_source) == nullptr || pane == nullptr || pane->close_requested || pane->exit_status) {
      throw RequestError{FailureCode::invalid_request, "cwd source pane is unavailable"};
    }

    const auto* workspace = std::get_if<WorkspaceLocation>(&scope);
    const auto* tab = std::get_if<TabLocation>(&scope);
    if (tab != nullptr) {
      workspace = &tab->workspace;
    }

    if (workspace != nullptr && (workspace->kind != pane->location.workspace.kind || workspace->id != pane->location.workspace.id)) {
      throw RequestError{FailureCode::invalid_request, "cwd source pane is unavailable"};
    }

    if (tab != nullptr && tab->tab_id != pane->location.tab_id) {
      throw RequestError{FailureCode::invalid_request, "cwd source pane is unavailable"};
    }

    launch.cwd = resources::workspaces::ownDirectory(directory, pane->cwd);
    launch.cwd_source = 0;
    return launch;
  }

  Workspaces::Workspaces(ConcurrentMemory& memory)
      : memory_(memory) {}

  Workspace& Workspaces::require(WorkspaceStore& workspaces, WorkspaceLocation location) {
    auto* workspace = workspaces.find(location.id);
    if (location.kind != WorkspaceLocation::Kind::workspace || workspace == nullptr) {
      throw RequestError{FailureCode::workspace_not_found, "Workspace does not exist"};
    }

    return *workspace;
  }

  Tab& Workspaces::requireTab(WorkspaceStore& workspaces, TabLocation location) {
    auto* tab = require(workspaces, location.workspace).tabMut(location.tab_id);
    if (tab == nullptr) {
      throw RequestError{FailureCode::tab_not_found, "Tab does not exist"};
    }

    return *tab;
  }

  bool Workspaces::ownerBarePrompt(const WorkspaceStore& workspaces, const state::memory::Clients& clients, std::uint64_t workspace) noexcept {
    const auto* found = workspaces.find(workspace);
    const auto* sizer = found != nullptr && found->geometry_client ? clients.find(*found->geometry_client) : nullptr;

    return sizer != nullptr && sizer->bare_prompt;
  }

  void Workspaces::renameWorkspace(RuntimeModel& model, ClientSession& client, const RenameWorkspace& request) {
    require(model.workspaces, request.workspace).name.assign(request.name);
    ++model.workspace_revision;
    notify(request.workspace.id, client.id);
    sendWorkspaceSnapshot(model, client, RequestWorkspaceSnapshot{.request_id = request.request_id, .workspace = request.workspace});
  }

  void Workspaces::renameTab(RuntimeModel& model, ClientSession& client, const RenameTab& request) {
    auto& tab = requireTab(model.workspaces, request.location);

    tab.label.assign(request.label);
    ++model.workspace_revision;
    notify(request.location.workspace.id, client.id);
    client.connection.send(TabRenamed{.request_id = request.request_id, .location = request.location, .label = tab.label});
  }

  void Workspaces::moveTab(RuntimeModel& model, ClientSession& client, const MoveTab& request) {
    auto& workspace = require(model.workspaces, request.location.workspace);
    const auto listed = workspace.tabs.view();
    const auto tab = std::ranges::find(listed, request.location.tab_id, &Tab::id);
    if (tab == listed.end()) {
      throw RequestError{FailureCode::tab_not_found, "Tab does not exist"};
    }

    const auto from = static_cast<std::size_t>(tab - listed.begin());
    auto destination = from;

    if (request.relative_to) {
      const auto relative = std::ranges::find(listed, *request.relative_to, &Tab::id);
      if (relative == listed.end()) {
        throw RequestError{FailureCode::tab_not_found, "Relative tab does not exist"};
      }

      destination = static_cast<std::size_t>(relative - listed.begin());
      if (request.direction == TabMoveDirection::previous && from < destination) {
        --destination;
      }

      if (request.direction == TabMoveDirection::next && from > destination) {
        ++destination;
      }
    } else if (request.direction == TabMoveDirection::previous && from != 0) {
      destination = from - 1;
    } else if (request.direction == TabMoveDirection::next && from + 1 < workspace.tabs.size()) {
      destination = from + 1;
    }

    const auto tabs = workspace.tabs.viewMut();

    if (from < destination) {
      const auto moved = tabs.subspan(from, destination - from + 1);

      std::ranges::rotate(moved, std::next(moved.begin()));
    } else if (destination < from) {
      const auto moved = tabs.subspan(destination, from - destination + 1);

      std::ranges::rotate(moved, std::prev(moved.end()));
    }

    ++model.workspace_revision;
    notify(request.location.workspace.id, client.id);
    client.connection.send(TabMoved{.request_id = request.request_id, .location = request.location, .position = static_cast<std::uint16_t>(destination)});
  }

  void Workspaces::closePane(RuntimeModel& model, const ClientSession& client, const ClosePane& request) {
    if (client.attachment(request.pane_id) == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "pane not attached"};
    }

    requestClose(telar::runtime::requirePane(model.panes, request.pane_id));
  }

  void Workspaces::closeTab(RuntimeModel& model, ClientSession& client, const CloseTab& request) {
    auto closed = removeTab(model, request.location);

    notify(request.location.workspace.id, client.id, closed.previous_workspace);
    closed.request_id = request.request_id;
    client.connection.send(closed);
  }

  void Workspaces::forgetWorktree(RuntimeModel& model, state::memory::Clients& clients, worktrees::Checkouts& checkouts, std::uint64_t client_id, const ForgetWorktree& request) {
    if (const auto workspace = checkouts.require(request.worktree).workspace) {
      closeWorkspace(model, clients, *workspace);
    }

    checkouts.forget(request.worktree);
    if (auto* client = clients.find(client_id)) {
      client->connection.send(RequestCompleted{.request_id = request.request_id});
    }
  }

  void Workspaces::closeWorkspace(RuntimeModel& model, state::memory::Clients& clients, std::uint64_t identity) {
    const auto* workspace = model.workspaces.find(identity);

    while (workspace != nullptr && !workspace->tabs.empty()) {
      const auto closed = removeTab(model, TabLocation{.workspace = WorkspaceLocation{.id = identity}, .tab_id = workspace->tabs.front().id});

      broadcastTabClosed(clients, closed, [](const ClientSession&) {});

      workspace = model.workspaces.find(identity);
    }
  }

  void Workspaces::sendTabSnapshot(RuntimeModel& model, state::memory::Clients& clients, std::uint64_t client_id, const RequestTabSnapshot& request) {
    const auto* workspace = model.workspaces.find(request.location.workspace.id);
    const auto* tab = workspace == nullptr ? nullptr : workspace->tab(request.location.tab_id);
    if (request.location.workspace.kind != WorkspaceLocation::Kind::workspace || tab == nullptr || (!firstPane(model.panes, *tab) && !tabHeld(clients, request.location))) {
      throw RequestError{FailureCode::tab_not_found, "tab not found"};
    }

    requireClient(clients, client_id).connection.defer(request);
  }

  void Workspaces::sendWorkspaceSnapshot(RuntimeModel& model, ClientSession& client, const RequestWorkspaceSnapshot& request) {
    const auto* workspace = model.workspaces.find(request.workspace.id);
    if (request.workspace.kind != WorkspaceLocation::Kind::workspace || workspace == nullptr) {
      throw RequestError{FailureCode::workspace_not_found, "workspace not found"};
    }

    client.connection.defer(request);
    if (client.role == ClientRole::control && client.subscribed) {
      client.workspace = workspace->id;
    }
  }

  void Workspaces::publishList(const RuntimeModel& model, ClientSession& client) {
    ds::Array<WorkspaceListEntry, WorkspaceStore::capacity> entries{};
    std::size_t count = 0;

    for (const auto* workspace : model.workspaces.items()) {
      if (workspace != nullptr) {
        entries.atMut(count++) = WorkspaceListEntry{
            .workspace = workspace->id,
            .name = workspace->displayName(),
            .path = workspace->path,
            .tab_count = static_cast<std::uint16_t>(workspace->tabs.size()),
            .branch = workspace->git_branch.view(),
            .dirty = workspace->git_dirty,
        };
      }
    }

    ds::Array<WorktreeListEntry, runtime::Worktrees::capacity> worktrees;
    std::size_t worktree_count = 0;

    for (const auto* entry : model.worktrees.items()) {
      if (entry != nullptr) {
        worktrees.atMut(worktree_count++) = entry->entry();
      }
    }

    client.connection.send(WorkspaceList{.revision = model.workspaceRevision(), .entries = std::span<const WorkspaceListEntry>{entries}.first(count), .worktrees = std::span{worktrees}.first(worktree_count)});
    client.workspace_revision = model.workspaceRevision();
  }

  void Workspaces::deliverNotices(state::memory::Clients& clients) noexcept {
    if (overflowed_) {
      for (auto* client : clients.items()) {
        if (client != nullptr && client->workspace && client->connection.flags().negotiated && !client->connection.flags().closing) {
          client->workspace_resync = ResyncRequired{.workspace = {.id = *client->workspace}};
        }
      }
    }

    for (const auto& notice : std::span{notices_}.first(notice_count_)) {
      notifyWorkspaceObservers(clients, notice.workspace, notice.origin, notice.previous);
    }

    notice_count_ = 0;
    overflowed_ = false;
  }

  void Workspaces::notify(std::uint64_t workspace, std::uint64_t origin, ds::Option<std::uint64_t> previous) noexcept {
    if (notice_count_ == notices_.size()) {
      overflowed_ = true;
      return;
    }

    notices_.atMut(notice_count_++) = {.workspace = workspace, .origin = origin, .previous = previous};
  }

  TabClosed Workspaces::removeTab(RuntimeModel& model, TabLocation location) {
    if (location.workspace.kind != WorkspaceLocation::Kind::workspace) {
      throw RequestError{FailureCode::tab_not_found, "tab not found"};
    }

    auto* workspace = model.workspaces.find(location.workspace.id);
    if (workspace == nullptr) {
      throw RequestError{FailureCode::tab_not_found, "tab not found"};
    }

    const auto* tab = workspace->tab(location.tab_id);
    if (tab == nullptr) {
      throw RequestError{FailureCode::tab_not_found, "tab not found"};
    }

    const auto previous = workspace->tabs.size() == 1 ? previousWorkspace(model.workspaces, workspace->id) : ds::none;

    // The tab's panes, copied: closing one changes the pane store while the tab lies in the
    // workspaces, as Rust copies ids out of one collection before mutating another.
    ds::Array<std::uint64_t, maximum_panes_per_tab> closing{};
    const auto count = std::min(tab->panes.size(), closing.size());

    std::ranges::copy(tab->panes.view().first(count), closing.dataMut());
    for (const auto identity : std::span{closing}.first(count)) {
      if (auto* pane = model.panes.find(identity)) {
        requestClose(*pane);
      }
    }

    workspace->tabs.retain([&](const auto& candidate) {
      return candidate.id != location.tab_id;
    });

    const bool workspace_closed = workspace->tabs.empty();
    if (workspace_closed) {
      model.workspaces.erase(location.workspace.id);
    }

    ++model.workspace_revision;
    return TabClosed{.location = location, .workspace_closed = workspace_closed, .previous_workspace = previous};
  }

  std::uint64_t Workspaces::nextTabIdentity(const RuntimeModel& model) {
    if (model.next_tab_id == 0) {
      throw RequestError{FailureCode::spawn_failed, "could not start the command"};
    }

    return model.next_tab_id;
  }

  ds::Option<std::uint64_t> Workspaces::firstPane(const PaneStore& panes, const Workspace& workspace) noexcept {
    return workspace.tabs.empty() ? ds::none : firstPane(panes, workspace.tabs.front());
  }

  ds::Option<std::uint64_t> Workspaces::firstPane(const PaneStore& panes, const Tab& tab) noexcept {
    for (const auto identity : tab.panes) {
      if (const auto* pane = panes.find(identity); pane != nullptr && !pane->close_requested && !pane->exit_status) {
        return identity;
      }
    }

    return ds::none;
  }

  void Workspaces::createDirectories(std::string_view path) {
    if (path.empty() || path.size() >= PATH_MAX || path.front() != '/') {
      throw RequestError{FailureCode::invalid_request, "Working directory must be an absolute path"};
    }

    ds::Array<char, PATH_MAX> directory{};

    constexpr mode_t owner_only = 0700;

    std::ranges::copy(path, directory.dataMut());
    for (std::size_t index = 1; index <= path.size(); ++index) {
      if (directory[index] != '/' && directory[index] != '\0') {
        continue;
      }

      const char separator = directory[index];

      directory.atMut(index) = '\0';
      [[tbc::unsafe("directory holds the NUL written at index just above")]] const bool made = ::mkdir(directory.data(), owner_only) == 0;
      if (!made && sys::lastError() != EEXIST) {
        throw SystemError{"create working directory"};
      }

      directory.atMut(index) = separator;
    }
  }

  void Workspaces::announceKind(ClientSession& client, const Pane& pane) {
    if (pane.kind() != PaneKind::terminal) {
      client.connection.send(PaneKindNotice{.pane_id = pane.id, .kind = pane.kind()});
    }

    // An editor says which files it holds, which the client is told again only when they change.
    if (const auto editor = asNvim(&pane); editor && !editor->body.editor.screen().files().files.empty()) {
      tellOpenFiles(pane.id, editor->body.editor.screen().files(), [&](const NvimOpenFiles& message) {
        client.connection.send(message);
      });
    }

    ExplorerScratch scratch; // NOLINT(cppcoreguidelines-pro-type-member-init): the decoder writes the windows it hands back, so zeroing them first would be waste

    // An explorer says where its windows are, to a client that did not give them.
    if (const auto kept = explorerKept(pane, scratch)) {
      client.connection.send(*kept);
    }

    // An html pane says which document it shows.
    if (const auto html = htmlPane(pane)) {
      client.connection.send(*html);
    }
  }

  void Workspaces::sendOpened(ClientSession& client, std::uint64_t request, const Pane& pane, bool created, GenerationField generation) {
    announceKind(client, pane);
    client.connection.send(PaneOpened{
        .request_id = request,
        .pane_id = pane.id,
        .location = pane.location,
        .created = created,
        .pane_generation = generation == GenerationField::included ? pane.generation : 0,
    });
  }

  void Workspaces::retainFinalText(ExitedPanes& exited, PaneRef<TerminalBody> pane) noexcept {
    const auto exit_code = pane.core.exitCode();

    try {
      const auto rows = pane.body.terminal.totalRows();
      TextReader reader{memory_, pane.body.terminal, ExitedPanes::maximum_bytes};

      reader.read(PaneTextSource::recent, ExitedPanes::kept_rows);

      exited.record({.id = pane.core.id, .generation = pane.core.generation}, PaneText{
                                                                                  .truncated = reader.truncated() || rows > ExitedPanes::kept_rows,
                                                                                  .text = reader.text(),
                                                                                  .exit_code = exit_code,
                                                                              });
    } catch (...) {
      exited.record({.id = pane.core.id, .generation = pane.core.generation}, PaneText{.truncated = true, .exit_code = exit_code});
    }
  }

}
