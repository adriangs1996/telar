module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.workspaces;

import std;
import telar.base.text.utf8;
import telar.runtime.resources.workspaces.launch_program;
import telar.runtime.resources.worktrees;
import telar.wire.worktrees;
import telar.runtime.dispatch;
import telar.runtime.resources.editor;
import telar.runtime.state.memory.geometry_lease;
import telar.sys.posix;
import telar.tbc;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.resources.panes;
import telar.config.runtime;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.limits;
import telar.runtime.state.memory.shutdown;
import telar.runtime.traffic.tap.exchange;
import telar.wire.vocabulary;
import telar.wire.editor;
import telar.wire.files;
import telar.wire.html;
import telar.wire.layout;
import telar.wire.monitor;
import telar.wire.nvim;
import telar.wire.pane_io;
import telar.wire.review;
import telar.wire.runtime;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.runtime.host.event_loop;
import telar.runtime.state.memory.slot_store;
import telar.runtime.dispatch;
import telar.runtime.transport.connection;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// The directory a launch starts in.
export {
  namespace telar::runtime::resources::workspaces {

    using LaunchDirectoryScope = std::variant<std::monostate, WorkspaceLocation, TabLocation>;

    // Storage for a launch's working directory taken from the model, so that the launch borrows none of
    // the model a launch then changes.
    inline constexpr std::size_t launch_directory_bytes = 4096;

    using LaunchDirectory = FixedText<launch_directory_bytes>;

    // A copy of a directory in `storage`, for a launch's cwd: assigning it replaces what that field
    // viewed, as Rust's `launch.cwd = own(&mut storage, directory)` does.
    tbc::val_a<std::string_view> ownDirectory(tbc::mut_a<LaunchDirectory> storage, std::string_view directory);

    // The launch with the directory of the pane it names as its source, or its `~` resolved to this
    // runtime's home, copied into `directory`.
    tbc::val_a<Launch> resolveLaunchDirectory(const RuntimeModel& model, const ClientSession& client, tbc::val_a<Launch> launch, tbc::mut_a<LaunchDirectory> directory, LaunchDirectoryScope scope = {});

  }
}

// The workspaces, their tabs and the panes in them.
export {
  namespace telar::runtime::resources {

    class Workspaces {
    public:
      static constexpr std::string_view owner = "workspaces";
      static constexpr dispatch::Place place = dispatch::Place::memory;

      explicit Workspaces(ConcurrentMemory& memory);

      static Workspace& require(WorkspaceStore& workspaces, WorkspaceLocation location);

      static Tab& requireTab(WorkspaceStore& workspaces, TabLocation location);

      // Whether a workspace's geometry owner draws telar's editor, so its new panes' shells print no prompt.
      static bool ownerBarePrompt(const WorkspaceStore& workspaces, const state::memory::Clients& clients, std::uint64_t workspace) noexcept;

      template <typename Panes>
      [[tbc::generic]] inline void open(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const OpenPane& request) {
        ds::Option<std::uint64_t> pane;
        bool created = false;

        if (request.target.kind == PaneTarget::Kind::pane) {
          const auto& target = telar::runtime::requirePane(model.panes, request.target.id);
          if (target.close_requested || target.exit_status) {
            throw RequestError{FailureCode::pane_not_found, "pane not found"};
          }

          pane = target.id;
        } else if (request.target.kind == PaneTarget::Kind::workspace) {
          pane = firstPane(model.panes, require(model.workspaces, WorkspaceLocation{.id = request.target.id}));
        } else {
          if (!request.launch) {
            throw RequestError{FailureCode::invalid_request, "default pane launch is missing"};
          }

          resources::workspaces::LaunchDirectory directory;
          const auto launch = resources::workspaces::resolveLaunchDirectory(model, requireClient(clients, client_id), *request.launch, directory);
          const Workspace* workspace = nullptr;

          for (const auto* candidate : model.workspaces.items()) {
            if (candidate != nullptr && candidate->path == launch.cwd) {
              workspace = candidate;
              break;
            }
          }

          if (workspace != nullptr) {
            pane = firstPane(model.panes, *workspace);
            if (!pane && !workspace->tabs.empty()) {
              pane = createAt(model, panes, clients, {.client_id = client_id, .location = TabLocation{.workspace = WorkspaceLocation{.id = workspace->id}, .tab_id = workspace->tabs.front().id}, .launch = launch, .size = request.size});
              created = true;
            }
          } else {
            pane = createRoot(model, panes, clients, {.client_id = client_id, .launch = launch, .size = request.size});
            created = true;
          }
        }

        if (!pane) {
          throw RequestError{FailureCode::pane_not_found, "workspace has no running pane"};
        }

        auto& client = requireClient(clients, client_id);

        panes.attach(model, client, *pane, request.size);
        sendOpened(client, request.request_id, telar::runtime::requirePane(model.panes, *pane), created);
      }

      template <typename Panes>
      [[tbc::generic]] inline void createWorkspace(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const CreateWorkspace& request) {
        resources::workspaces::LaunchDirectory directory;
        const auto launch = resources::workspaces::resolveLaunchDirectory(model, requireClient(clients, client_id), request.launch, directory);

        if (request.create_cwd && request.launch.cwd_source == 0) {
          createDirectories(launch.cwd);
        }

        const auto pane = createRoot(model, panes, clients, {.client_id = client_id, .launch = launch, .size = request.size, .name = request.name, .replace_view = true});

        sendOpened(requireClient(clients, client_id), request.request_id, telar::runtime::requirePane(model.panes, pane), true, GenerationField::omitted);
      }

      // Who asks for a pane, and what the pane is to be: a terminal that runs the request's
      // launch, or an editor on it.
      // A client's request for an editor pane.
      struct EditorRequest {
        std::uint64_t client_id = 0;
        const CreateNvimPane& request;
      };

      struct Asked {
        std::uint64_t client_id = 0;
        PaneKind kind = PaneKind::terminal;
      };

      template <typename Panes>
      [[tbc::generic]] inline void createTab(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const CreateTab& request) {
        createTab(model, panes, clients, Asked{.client_id = client_id}, request);
      }

      template <typename Panes>
      [[tbc::generic]] inline void createTab(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, Asked asked, const CreateTab& request) {
        const auto [client_id, kind] = asked;

        if (!acquireGeometry(model.panes, model.metrics, requireClient(clients, client_id), require(model.workspaces, request.workspace))) {
          throw RequestError{FailureCode::resource_limit, "workspace geometry is leased by another client"};
        }

        resources::workspaces::LaunchDirectory directory;
        const auto launch = resources::workspaces::resolveLaunchDirectory(model, requireClient(clients, client_id), request.launch, directory, request.workspace);
        auto& workspace = require(model.workspaces, request.workspace);
        if (workspace.tabs.size() == maximum_tabs) {
          throw RequestError{FailureCode::resource_limit, "Workspace tab limit reached"};
        }

        const auto tab_id = nextTabIdentity(model);

        workspace.tabs.emplace(memory_, tab_id, request.label);

        try {
          const auto pane = createAt(model, panes, clients, {.client_id = client_id, .location = TabLocation{.workspace = request.workspace, .tab_id = tab_id}, .launch = launch, .size = request.size, .kind = kind});

          ++model.next_tab_id;
          const auto& opened = telar::runtime::requirePane(model.panes, pane);
          const auto& tabs = require(model.workspaces, request.workspace).tabs;

          announceKind(requireClient(clients, client_id), opened);
          requireClient(clients, client_id).connection.send(TabCreated{
              .request_id = request.request_id,
              .location = opened.location,
              .position = static_cast<std::uint16_t>(tabs.size() - 1),
              .label = tabs.back().label,
              .root_pane_id = opened.id,
              .pane_generation = opened.generation,
          });
        } catch (...) {
          if (auto* current = model.workspaces.find(request.workspace.id); current != nullptr && current->tabs.back().panes.empty()) {
            current->tabs.truncate(current->tabs.size() - 1);
          }

          throw;
        }
      }

      // A tab launched without a client, in the colors of its workspace's geometry owner. The
      // clients that view its workspace, but `origin` (zero for none), are told of it.
      template <typename Panes>
      [[tbc::generic]] inline std::uint64_t launchBackground(RuntimeModel& model, Panes& panes, const state::memory::Clients& clients, const LaunchTab& request, std::uint64_t origin) {
        if (request.launch.cwd_source != 0) {
          throw RequestError{FailureCode::invalid_request, "A background tab requires an explicit working directory"};
        }

        auto& workspace = require(model.workspaces, WorkspaceLocation{.id = request.workspace});
        if (workspace.tabs.size() == maximum_tabs) {
          throw RequestError{FailureCode::resource_limit, "Workspace tab limit reached"};
        }

        const auto tab_id = nextTabIdentity(model);

        workspace.tabs.emplace(memory_, tab_id, request.label);
        try {
          auto launch = request.launch;
          resources::workspaces::LaunchDirectory directory;

          if (launch.cwd.empty()) {
            launch.cwd = resources::workspaces::ownDirectory(directory, workspace.path);
          }

          const auto pane = panes.launch(model, {.owner_colors = telar::runtime::ownerColors(model.workspaces, clients, request.workspace), .bare_prompt = ownerBarePrompt(model.workspaces, clients, request.workspace), .location = TabLocation{.workspace = {.id = request.workspace}, .tab_id = tab_id}, .size = request.size}, launch).core.id;

          require(model.workspaces, WorkspaceLocation{.id = request.workspace}).tabs.backMut().panes.push(pane);
          ++model.next_tab_id;
          ++model.workspace_revision;
          notify(request.workspace, origin);
          return pane;
        } catch (...) {
          if (auto* current = model.workspaces.find(request.workspace)) {
            current->tabs.truncate(current->tabs.size() - 1);
          }

          throw;
        }
      }

      template <typename Panes>
      [[tbc::generic]] inline void launchTab(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const LaunchTab& request) {
        const auto pane = launchBackground(model, panes, clients, request, client_id);
        const auto& launched = telar::runtime::requirePane(model.panes, pane);

        sendOpened(requireClient(clients, client_id), request.request_id, launched, false);
      }

      template <typename Panes>
      [[tbc::generic]] inline void createPane(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const CreatePane& request) {
        createPane(model, panes, clients, Asked{.client_id = client_id}, request);
      }

      template <typename Panes>
      [[tbc::generic]] inline void createPane(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, Asked asked, const CreatePane& request) {
        const auto [client_id, kind] = asked;

        const auto* workspace = model.workspaces.find(request.location.workspace.id);
        const auto* tab = workspace == nullptr ? nullptr : workspace->tab(request.location.tab_id);
        if (request.location.workspace.kind != WorkspaceLocation::Kind::workspace || tab == nullptr || (!firstPane(model.panes, *tab) && !tabHeld(clients, request.location))) {
          throw RequestError{FailureCode::pane_not_found, "tab not found"};
        }

        const auto pane = createAt(model, panes, clients, {.client_id = client_id, .location = request.location, .launch = request.launch, .size = request.size, .kind = kind});

        sendOpened(requireClient(clients, client_id), request.request_id, telar::runtime::requirePane(model.panes, pane), true, GenerationField::omitted);
      }

      // An editor pane on the request's files, in a tab of its own or beside a tab's panes.
      template <typename Panes>
      [[tbc::generic]] inline void createEditor(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, EditorRequest asked, const resources::editor::Prepared& prepared) {
        const auto client_id = asked.client_id;
        const auto& request = asked.request;
        // The program, the flag that makes it speak its UI protocol on its pipes, telar's own
        // configuration, where the cursor starts and then the files.
        constexpr std::size_t cursor_capacity = 48;
        constexpr std::size_t fixed_arguments = 5;
        ds::Array<std::string_view, max_nvim_files + fixed_arguments> arguments;
        ds::Array<char, cursor_capacity> cursor{};
        std::size_t count = 0;

        arguments.atMut(count++) = prepared.program;
        arguments.atMut(count++) = "--embed";
        // Never the user's configuration: telar's own, or none when it could not be written.
        arguments.atMut(count++) = "-u";
        arguments.atMut(count++) = prepared.init.empty() ? std::string_view{"NONE"} : prepared.init;

        if (request.line != 0 && !request.files.empty()) {
          // Two numbers the runtime writes itself: nothing a client sent is run as a command.
          const auto written = std::format_to_n(cursor.dataMut(), cursor.size(), "+call cursor({},{})", request.line, std::max<std::uint32_t>(request.column, 1));

          arguments.atMut(count++) = std::string_view{cursor.data(), static_cast<std::size_t>(written.size)};
        }

        for (const auto file : request.files) {
          // A name that starts as an option would be read as one.
          if (file.starts_with('-') || file.starts_with('+')) {
            throw RequestError{FailureCode::invalid_request, "A file to edit cannot start with - or +"};
          }

          arguments.atMut(count++) = file;
        }

        const Launch launch{.cwd = request.cwd, .arguments = arguments.view().first(count)};

        if (request.new_tab) {
          createTab(model, panes, clients, Asked{.client_id = client_id, .kind = PaneKind::nvim}, CreateTab{.request_id = request.request_id, .workspace = request.location.workspace, .size = request.size, .launch = launch});
        } else {
          createPane(model, panes, clients, Asked{.client_id = client_id, .kind = PaneKind::nvim}, CreatePane{.request_id = request.request_id, .location = request.location, .size = request.size, .launch = launch});
        }
      }

      // An explorer pane beside a tab's panes, with the windows the request gives it. A tab has
      // one at most: a second is refused.
      template <typename Panes>
      [[tbc::generic]] inline void createExplorer(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const CreateExplorerPane& request) {
        const auto* workspace = model.workspaces.find(request.location.workspace.id);
        const auto* tab = workspace == nullptr ? nullptr : workspace->tab(request.location.tab_id);

        for (const auto identity : tab == nullptr ? std::span<const std::uint64_t>{} : tab->panes.view()) {
          if (const auto* pane = model.panes.find(identity); pane != nullptr && pane->kind() == PaneKind::explorer && !pane->close_requested) {
            throw RequestError{FailureCode::invalid_request, "This tab already has an explorer"};
          }
        }

        openStill(
            model,
            panes,
            clients,
            client_id,
            {.request_id = request.request_id, .location = request.location, .size = request.size},
            [&](std::string_view directory) {
              return panes.launchExplorer(model, {.location = request.location, .size = request.size}, directory).core.id;
            },
            [&](std::uint64_t pane) {
              requireExplorer(model.panes, pane).body.keep(request.layout);
            }
        );
      }

      // An html pane beside a tab's panes, which shows the request's document. Whether the
      // document is in the history is for the window to find out: the loop does not read it.
      template <typename Panes>
      [[tbc::generic]] inline void createHtml(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const CreateHtmlPane& request) {
        openStill(
            model,
            panes,
            clients,
            client_id,
            {.request_id = request.request_id, .location = request.location, .size = request.size},
            [&](std::string_view directory) {
              return panes.launchHtml(model, {.location = request.location, .size = request.size}, directory, request.id).core.id;
            },
            [](std::uint64_t /*pane*/) {}
        );
      }

      // Opens the workspace of a worktree, or the one it has, with a tab that runs the request's
      // program in the worktree; the worktree notes that it runs it.
      template <typename Panes>
      [[tbc::generic]] inline void launchWorktree(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, worktrees::Checkouts& checkouts, std::uint64_t client_id, const LaunchWorktree& request) {
        constexpr std::size_t workspace_title_bytes = 128;

        const auto& entry = checkouts.require(request.worktree);
        const auto* found = entry.workspace ? model.workspaces.find(*entry.workspace) : nullptr;
        const bool created = found == nullptr;
        auto workspace = found == nullptr ? std::uint64_t{0} : found->id;

        if (created) {
          workspace = model.workspaces.nextId();
          const auto title = entry.title.view().empty() ? entry.branch.view() : entry.title.view();
          auto owned = ds::makeBox<Workspace>(memory_, memory_, WorkspaceSpec{.id = workspace, .path = entry.path, .name = utf8Prefix(title, workspace_title_bytes)});

          model.workspaces.insertProvisional(workspace, std::move(owned));
        }

        std::uint64_t pane = 0;

        try {
          auto launch = request.launch;
          resources::workspaces::LaunchDirectory directory;

          launch.cwd = resources::workspaces::ownDirectory(directory, checkouts.require(request.worktree).path);
          launch.cwd_source = 0;
          pane = launchBackground(model, panes, clients, LaunchTab{.request_id = request.request_id, .workspace = workspace, .label = request.label, .size = request.size, .launch = launch}, client_id);
        } catch (...) {
          if (created) {
            model.workspaces.erase(workspace);
          }

          throw;
        }

        model.workspaces.advanceCounter(workspace + 1);
        checkouts.launched(request.worktree, workspace, pane, workspaces::launchedProgram(request.launch.arguments));
        const auto& launched = telar::runtime::requirePane(model.panes, pane);

        if (auto* client = clients.find(client_id)) {
          client->connection.send(PaneOpened{.request_id = request.request_id, .pane_id = launched.id, .location = launched.location, .created = created, .pane_generation = launched.generation});
        }
      }

      // Closes a worktree's workspace and forgets the worktree.
      static void forgetWorktree(RuntimeModel& model, state::memory::Clients& clients, worktrees::Checkouts& checkouts, std::uint64_t client_id, const ForgetWorktree& request);

      void renameWorkspace(RuntimeModel& model, ClientSession& client, const RenameWorkspace& request);

      void renameTab(RuntimeModel& model, ClientSession& client, const RenameTab& request);

      void moveTab(RuntimeModel& model, ClientSession& client, const MoveTab& request);

      static void closePane(RuntimeModel& model, const ClientSession& client, const ClosePane& request);

      // Takes a pane whose program exited out of its tab, and the tab out of its workspace once empty.
      template <typename Panes>
      [[tbc::generic]] inline void closeExited(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t identity) {
        auto* pane = model.panes.find(identity);
        if (pane == nullptr) {
          return;
        }

        // What a terminal last showed is kept for a client that reads it after the pane is gone.
        if (const auto terminal = asTerminal(pane)) {
          retainFinalText(model.exited_panes, *terminal);
        }

        const auto location = pane->location;

        panes.remove(model, clients, identity);
        auto* workspace = model.workspaces.find(location.workspace.id);
        auto* tab = workspace == nullptr ? nullptr : workspace->tabMut(location.tab_id);
        if (tab == nullptr) {
          leaveEmptyViews(model, panes, clients, location.workspace.id);
          return;
        }

        tab->panes.retain([&](const auto& value) {
          return value != identity;
        });

        releaseEmptyTab(model, panes, clients, location);
        leaveEmptyViews(model, panes, clients, location.workspace.id);
      }

      template <typename Panes>
      [[tbc::generic]] inline void holdTab(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, const HoldTab& request) {
        TELAR_TRACE("runtime.holdTab");
        const auto* workspace = model.workspaces.find(request.location.workspace.id);
        if (request.location.workspace.kind != WorkspaceLocation::Kind::workspace || workspace == nullptr || workspace->tab(request.location.tab_id) == nullptr) {
          throw RequestError{FailureCode::tab_not_found, "tab not found"};
        }

        auto& client = requireClient(clients, client_id);
        if (request.held && !client.held_tabs.insert(request.location)) {
          throw RequestError{FailureCode::resource_limit, "this client holds too many tabs"};
        }

        if (!request.held && client.held_tabs.erase(request.location)) {
          releaseEmptyTab(model, panes, clients, request.location);
        }

        if (auto* current = clients.find(client_id)) {
          current->connection.send(RequestCompleted{.request_id = request.request_id});
        }
      }

      template <typename Panes>
      [[tbc::generic]] inline void releaseHeldTabs(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id) {
        while (auto* client = clients.find(client_id)) {
          const auto location = client->held_tabs.pop();
          if (!location) {
            return;
          }

          releaseEmptyTab(model, panes, clients, *location);
        }
      }

      void closeTab(RuntimeModel& model, ClientSession& client, const CloseTab& request);

      static void closeWorkspace(RuntimeModel& model, state::memory::Clients& clients, std::uint64_t identity);

      static void sendTabSnapshot(RuntimeModel& model, state::memory::Clients& clients, std::uint64_t client_id, const RequestTabSnapshot& request);

      static void sendWorkspaceSnapshot(RuntimeModel& model, ClientSession& client, const RequestWorkspaceSnapshot& request);

      // Not inlined: StateProjection::prepare runs for every lane of every client write and publishes the
      // list only when it changed; its locals in that frame would put each write on stack pages that cost
      // a page fault after a pane's fork() (see Connection::read).
      [[gnu::noinline]] static void publishList(const RuntimeModel& model, ClientSession& client);

      // Marks the clients viewing the workspaces changed since the last delivery for a resync.
      void deliverNotices(state::memory::Clients& clients) noexcept;

    private:
      // What a pane that runs no program is opened with.
      struct StillPane {
        std::uint64_t request_id = 0;
        TabLocation location{};
        TerminalSize size{};
      };

      // Opens a pane that runs no program beside a tab's panes: `launch` makes it in the
      // workspace's directory, `prepare` gives it what is its own before a client sees it.
      template <typename Panes, typename Launch, typename Prepare>
      [[tbc::generic]] inline void openStill(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t client_id, StillPane opened, Launch&& launch, Prepare&& prepare) {
        const auto location = opened.location;
        const auto* workspace = model.workspaces.find(location.workspace.id);
        const auto* tab = workspace == nullptr ? nullptr : workspace->tab(location.tab_id);
        if (location.workspace.kind != WorkspaceLocation::Kind::workspace || tab == nullptr || (!firstPane(model.panes, *tab) && !tabHeld(clients, location))) {
          throw RequestError{FailureCode::pane_not_found, "tab not found"};
        }

        if (tab->panes.size() == maximum_panes_per_tab) {
          throw RequestError{FailureCode::resource_limit, "Tab pane limit reached"};
        }

        if (!acquireGeometry(model.panes, model.metrics, requireClient(clients, client_id), require(model.workspaces, location.workspace))) {
          throw RequestError{FailureCode::resource_limit, "workspace geometry is leased by another client"};
        }

        // The workspace's directory has storage of its own, which the new pane copies.
        resources::workspaces::LaunchDirectory directory;
        const auto started_in = resources::workspaces::ownDirectory(directory, require(model.workspaces, location.workspace).path);
        const std::uint64_t pane = std::forward<Launch>(launch)(started_in);

        try {
          std::forward<Prepare>(prepare)(pane);
          panes.attach(model, requireClient(clients, client_id), pane, opened.size);
          requireTab(model.workspaces, location).panes.push(pane);
        } catch (...) {
          panes.remove(model, clients, pane);
          throw;
        }

        ++model.workspace_revision;
        notify(location.workspace.id, client_id);
        sendOpened(requireClient(clients, client_id), opened.request_id, telar::runtime::requirePane(model.panes, pane), true, GenerationField::omitted);
      }

      struct Notice {
        std::uint64_t workspace = 0;
        std::uint64_t origin = 0;
        ds::Option<std::uint64_t> previous;
      };

      // Queues a workspace change for the clients that view it but did not make it.
      void notify(std::uint64_t workspace, std::uint64_t origin, ds::Option<std::uint64_t> previous = {}) noexcept;

      template <typename Panes>
      [[tbc::generic]] inline void releaseEmptyTab(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, TabLocation location) {
        const auto* workspace = model.workspaces.find(location.workspace.id);
        const auto* tab = workspace == nullptr ? nullptr : workspace->tab(location.tab_id);
        if (tab == nullptr || !tab->panes.empty() || tabHeld(clients, location)) {
          return;
        }

        const auto closed = removeTab(model, location);
        ds::Array<std::uint64_t, client_capacity> viewers{};
        std::size_t count = 0;

        broadcastTabClosed(clients, closed, [&](const ClientSession& client) {
          viewers.atMut(count++) = client.id;
        });

        if (closed.workspace_closed) {
          for (const auto viewer : std::span{viewers}.first(count)) {
            panes.detachAll(model, clients, viewer);
          }
        }
      }

      // Tells each client viewing the closed tab's workspace, after `seen` notes it; one whose queue
      // is full resynchronizes the workspace instead.
      template <typename Seen>
      [[tbc::generic]] inline static void broadcastTabClosed(state::memory::Clients& clients, const TabClosed& closed, const Seen& seen) noexcept {
        deliver(clients, [&](const ClientSession& client) {
          return client.connection.flags().negotiated && client.workspace == closed.location.workspace.id;
        },
            [&](ClientSession& client) {
              seen(client);
              if (!client.connection.trySend(closed)) {
                client.workspace_resync = ResyncRequired{.workspace = closed.location.workspace, .workspace_closed = closed.workspace_closed, .previous_workspace = closed.previous_workspace};
              }
            });
      }

      static TabClosed removeTab(RuntimeModel& model, TabLocation location);

      template <typename Panes>
      [[tbc::generic]] inline void leaveEmptyViews(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, std::uint64_t workspace) noexcept {
        for (const auto* pane : model.panes.items()) {
          if (pane != nullptr && pane->location.workspace.id == workspace && pane->exit_status) {
            return;
          }
        }

        ds::Array<std::uint64_t, client_capacity> viewers{};
        std::size_t count = 0;

        for (const auto* client : clients.items()) {
          if (client != nullptr && client->workspace == workspace && client->attachments.empty()) {
            viewers.atMut(count++) = client->id;
          }
        }

        for (const auto viewer : std::span{viewers}.first(count)) {
          panes.detachAll(model, clients, viewer);
        }
      }

      void retainFinalText(ExitedPanes& exited, PaneRef<TerminalBody> pane) noexcept;

      // How a client opens a workspace: the pane it starts with, its name, and whether the client leaves
      // the panes it shows for it.
      struct WorkspaceOpening {
        std::uint64_t client_id = 0;
        Launch launch;
        TerminalSize size{};
        std::string_view name;
        bool replace_view = false;
      };

      template <typename Panes>
      [[tbc::generic]] inline std::uint64_t createRoot(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, const WorkspaceOpening& opening) {
        const auto& [client_id, launch, size, name, replace_view] = opening;

        if (model.next_tab_id == 0 || model.workspaces.nextCounter() == 0) {
          throw RequestError{FailureCode::resource_limit, "could not create workspace"};
        }

        const auto workspace_id = model.workspaces.nextId();
        auto workspace = ds::makeBox<Workspace>(memory_, memory_, WorkspaceSpec{.id = workspace_id, .path = launch.cwd, .name = name});
        const auto tab_id = model.next_tab_id;

        workspace.getMut().tabs.emplace(memory_, tab_id, std::string_view{});
        model.workspaces.insertProvisional(workspace_id, std::move(workspace));
        ds::Option<std::uint64_t> pane;

        try {
          const TabLocation location{.workspace = {.id = workspace_id}, .tab_id = tab_id};
          const auto* requester = clients.find(client_id);

          pane = panes.launch(model, {.bare_prompt = requester != nullptr && requester->bare_prompt, .location = location, .size = size}, launch).core.id;
          if (auto* created = model.workspaces.find(workspace_id)) {
            created->tabs.atMut(0).panes.push(*pane);
          }

          if (replace_view) {
            panes.detachAll(model, clients, client_id);
          }

          panes.attach(model, requireClient(clients, client_id), *pane, size);
        } catch (...) {
          if (pane) {
            panes.remove(model, clients, *pane);
          }

          model.workspaces.erase(workspace_id);
          throw;
        }

        model.workspaces.advanceCounter(workspace_id + 1);
        ++model.next_tab_id;
        ++model.workspace_revision;
        notify(workspace_id, client_id);
        return *pane;
      }

      static std::uint64_t nextTabIdentity(const RuntimeModel& model);

      // A pane launched into a tab whose workspace the client takes the geometry of.
      struct TabOpening {
        std::uint64_t client_id = 0;
        TabLocation location;
        Launch launch;
        TerminalSize size{};
        PaneKind kind = PaneKind::terminal;
      };

      template <typename Panes>
      [[tbc::generic]] inline std::uint64_t createAt(RuntimeModel& model, Panes& panes, state::memory::Clients& clients, const TabOpening& opening) {
        const auto& [client_id, location, requested, size, kind] = opening;
        auto launch = requested;

        requireTab(model.workspaces, location);
        const auto& client = requireClient(clients, client_id);
        if (!acquireGeometry(model.panes, model.metrics, client, require(model.workspaces, location.workspace))) {
          throw RequestError{FailureCode::resource_limit, "workspace geometry is leased by another client"};
        }

        resources::workspaces::LaunchDirectory directory;

        launch = resources::workspaces::resolveLaunchDirectory(model, client, launch, directory, location);
        if (requireTab(model.workspaces, location).panes.size() == maximum_panes_per_tab) {
          throw RequestError{FailureCode::resource_limit, "Tab pane limit reached"};
        }

        // The workspace's directory has storage of its own: the launch may still view `directory`.
        resources::workspaces::LaunchDirectory fallback;

        if (launch.cwd.empty()) {
          launch.cwd = resources::workspaces::ownDirectory(fallback, require(model.workspaces, location.workspace).path);
        }

        // An editor's plugins and state are kept apart from the user's own Neovim, and from telar's files.
        if (kind == PaneKind::nvim && launch.environment.empty()) {
          launch.environment = resources::editor::nvimEnvironment(launch.arguments);
        }

        const resources::panes::Placement placement{.owner_colors = &client.colors, .bare_prompt = client.bare_prompt, .location = location, .size = size};
        const auto pane = kind == PaneKind::nvim ? panes.launchEditor(model, placement, launch).core.id : panes.launch(model, placement, launch).core.id;

        try {
          panes.attach(model, requireClient(clients, client_id), pane, size);
          requireTab(model.workspaces, location).panes.push(pane);
        } catch (...) {
          panes.remove(model, clients, pane);
          throw;
        }

        ++model.workspace_revision;
        notify(location.workspace.id, client_id);
        return pane;
      }

      static ds::Option<std::uint64_t> firstPane(const PaneStore& panes, const Workspace& workspace) noexcept;

      static ds::Option<std::uint64_t> firstPane(const PaneStore& panes, const Tab& tab) noexcept;

      static void createDirectories(std::string_view path);

      enum class GenerationField : std::uint8_t {
        included,
        omitted,
      };

      static void sendOpened(ClientSession& client, std::uint64_t request, const Pane& pane, bool created, GenerationField generation = GenerationField::included);

      // Says what a pane is before the message that first names it to a client, which takes a
      // pane it was told nothing about for a terminal.
      static void announceKind(ClientSession& client, const Pane& pane);

      static constexpr std::size_t maximum_tabs = 64;
      static constexpr std::size_t maximum_panes_per_tab = 64;
      ConcurrentMemory& memory_;
      static constexpr std::size_t notice_capacity = 64;
      ds::Array<Notice, notice_capacity> notices_{};
      std::size_t notice_count_ = 0;
      bool overflowed_ = false;
    };

  }

  namespace telar::runtime::resources::workspaces {

    // The tabs as another resource launches them, with no client asking: the workspaces, the
    // layout they write and the panes they launch into, lent by the loop.
    template <typename Panes>
    struct [[tbc::generic]] Tabs {
      tbc::mut_a<resources::Workspaces> workspaces;
      tbc::mut_a<RuntimeModel> model;
      tbc::mut_a<Panes> panes;
      tbc::ref_a<state::memory::Clients> clients;

      // The pane of a new tab in the request's workspace, which its clients are told of.
      inline std::uint64_t launch(const LaunchTab& request) {
        const auto pane = workspaces.launchBackground(model, panes, clients, request, 0);

        ++model.workspace_revision;
        return pane;
      }
    };

  }
}
