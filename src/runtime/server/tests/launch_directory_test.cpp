#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include "telar_base/diagnostics/config.hpp"
#include <cassert>
#include <cerrno>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <limits.h>
#include <sys/mman.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>
#if (defined(__APPLE__))
#include <sys/event.h>
#endif
#if (defined(__linux__))
#include <climits>
#endif
#if (defined(__linux__))
#include <sched.h>
#endif
#if (defined(__linux__))
#include <sys/epoll.h>
#endif
#if (defined(__linux__))
#include <sys/syscall.h>
#endif
#include <ghostty/vt.h>
#include <new>
#include <sys/stat.h>

import std;
import telar.runtime.dispatch.entry_table;
import telar.runtime.dispatch;
import telar.runtime.resources.workspaces;
import telar.base.memory.allocators;

import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.runtime.server.tests.client_peer;
import telar.wire.layout;
import telar.wire.pane_io;
import telar.wire.vocabulary;
import telar.testing;
import telar.testing.test_memory;
import telar.platform.process;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.geometry_lease;
import telar.runtime.terminal.ghostty;
import telar.base.ds;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  constexpr TerminalSize size{80, 24, 0, 0};
  constexpr ds::Array<std::string_view, 1> arguments{"/bin/cat"};

  template <typename Operation>
  void expectFailure(Operation operation, FailureCode code, std::string_view message) {
    bool rejected = false;

    try {
      operation();
    } catch (const RequestError& failure) {
      rejected = failure.code() == code && failure.what() == message;
    }

    check(rejected);
  }

  void testLaunchScopes(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/launch-fixture.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};
    ClientPeer outsider{memory, model, clients, ClientRole::interactive};

    workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 1, .size = size, .launch = Launch{.cwd = "/", .arguments = arguments}});
    const auto opened = owner.receive<PaneOpened>();
    const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);

    pane.core.cwd.assign("/observed/directory");
    const Launch launch{.cwd = "/explicit", .cwd_source = pane.core.id, .arguments = arguments};
    resources::workspaces::LaunchDirectory directory;

    for (const resources::workspaces::LaunchDirectoryScope scope : {resources::workspaces::LaunchDirectoryScope{}, resources::workspaces::LaunchDirectoryScope{pane.core.location.workspace}, resources::workspaces::LaunchDirectoryScope{pane.core.location}}) {
      const auto resolved = resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory, scope);

      check(resolved.cwd == pane.core.cwd && resolved.cwd_source == 0 && resolved.arguments.data() == arguments.data());
    }

    check(resources::workspaces::resolveLaunchDirectory(model, outsider.session(), Launch{.cwd = "/explicit"}, directory).cwd == "/explicit");

    constexpr std::string_view unavailable = "cwd source pane is unavailable";

    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, outsider.session(), launch, directory);
    },
        FailureCode::invalid_request,
        unavailable);
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory, WorkspaceLocation{.id = pane.core.location.workspace.id + 1});
    },
        FailureCode::invalid_request,
        unavailable);
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory, TabLocation{pane.core.location.workspace, pane.core.location.tab_id + 1});
    },
        FailureCode::invalid_request,
        unavailable);

    requestClose(pane.core);
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory);
    },
        FailureCode::invalid_request,
        unavailable);
    requestClose(pane.core);
    check(pane.core.close_requested);
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory);
    },
        FailureCode::invalid_request,
        unavailable);
    pane.core.close_requested = false;
    pane.core.exit_status = 0;
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory);
    },
        FailureCode::invalid_request,
        unavailable);
    pane.core.exit_status.reset();
    panes.detach(model, clients, {.client = owner.session().id, .pane = pane.core.id});
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory);
    },
        FailureCode::invalid_request,
        unavailable);

    owner.session().attachments.push(ds::makeBox<Attachment>(memory, memory, owner.session().graphics_credit, pane.core.id, pane.body.media));
    panes.remove(model, clients, pane.core.id);
    expectFailure([&] {
      resources::workspaces::resolveLaunchDirectory(model, owner.session(), launch, directory);
    },
        FailureCode::invalid_request,
        unavailable);
  }

  void testEmptyDefaultTab(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/launch-fixture.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};
    ClientPeer spectator{memory, model, clients, ClientRole::interactive};
    const auto identity = model.workspaces.nextId();
    auto workspace = ds::makeBox<Workspace>(memory, memory, WorkspaceSpec{.id = identity, .path = "/", .name = "Existing"});

    workspace.getMut().tabs.emplace(memory, model.next_tab_id++, "Default");
    workspace.getMut().tabs.emplace(memory, model.next_tab_id++, "Running");
    auto& stored = workspace.getMut();

    model.workspaces.insert(identity, std::move(workspace));
    const TabLocation empty{WorkspaceLocation{.id = identity}, stored.tabs.front().id};
    const Launch launch{.cwd = "/", .arguments = arguments};
    Command command{memory, launch};
    const auto existing = panes.launch(model, {.location = TabLocation{empty.workspace, stored.tabs.back().id}, .size = size}, command);

    stored.tabs.atMut(stored.tabs.size() - 1).panes.push(existing.core.id);

    expectFailure([&] {
      workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 1, .target = {.kind = PaneTarget::Kind::workspace, .id = identity}, .size = size});
    },
        FailureCode::pane_not_found,
        "workspace has no running pane");
    expectFailure([&] {
      workspaces.createPane(model, panes, clients, owner.session().id, CreatePane{.request_id = 2, .location = empty, .size = size, .launch = launch});
    },
        FailureCode::pane_not_found,
        "tab not found");

    stored.geometry_client = spectator.session().id;
    expectFailure([&] {
      workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 3, .size = size, .launch = launch});
    },
        FailureCode::resource_limit,
        "workspace geometry is leased by another client");
    releaseAllGeometry(model.workspaces, clients, spectator.session().id);
    workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 4, .size = size, .launch = launch});
    const auto created = owner.receive<PaneOpened>();

    check(created.created && created.location.workspace.id == identity && created.location.tab_id == empty.tab_id);
    check(stored.tabs.front().panes.size() == 1 && stored.tabs.back().panes.size() == 1);

    workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 5, .target = {.kind = PaneTarget::Kind::workspace, .id = identity}, .size = size});
    const auto reused = owner.receive<PaneOpened>();

    check(!reused.created && reused.pane_id == created.pane_id);
  }

  void testFailedLaunchLease(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/launch-fixture.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};
    ClientPeer spectator{memory, model, clients, ClientRole::interactive};
    const auto identity = model.workspaces.nextId();
    auto workspace = ds::makeBox<Workspace>(memory, memory, WorkspaceSpec{.id = identity, .path = "/", .name = "Existing"});

    workspace.getMut().tabs.emplace(memory, model.next_tab_id++, "Default");
    auto& stored = *workspace;

    model.workspaces.insert(identity, std::move(workspace));
    const CreateTab request{.request_id = 1, .workspace = {.id = identity}, .label = "Invalid", .size = size, .launch = {.cwd = "/", .cwd_source = 999, .arguments = arguments}};

    expectFailure([&] {
      workspaces.createTab(model, panes, clients, owner.session().id, request);
    },
        FailureCode::invalid_request,
        "cwd source pane is unavailable");
    check(stored.tabs.size() == 1);

    // The client whose CreateTab failed still sizes the workspace, so another client's tab waits.
    const CreateTab valid{.request_id = 2, .workspace = {.id = identity}, .label = "Valid", .size = size, .launch = {.cwd = "/", .arguments = arguments}};

    expectFailure([&] {
      workspaces.createTab(model, panes, clients, spectator.session().id, valid);
    },
        FailureCode::resource_limit,
        "workspace geometry is leased by another client");

    // Once the owner leaves, as when it disconnects, the other client creates its tab.
    releaseAllGeometry(model.workspaces, clients, owner.session().id);
    workspaces.createTab(model, panes, clients, spectator.session().id, valid);
    check(spectator.receive<TabCreated>().request_id == 2);
  }

  void testPaneReuseAndBackgroundColors(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/launch-fixture.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};

    owner.session().colors.foreground = ds::Array<Byte, 3>{17, 34, 51};
    const Launch launch{.cwd = "/", .arguments = arguments};
    const OpenPane request{.request_id = 1, .size = size, .launch = launch};

    workspaces.open(model, panes, clients, owner.session().id, request);
    const auto opened = owner.receive<PaneOpened>();
    const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);

    pane.body.terminal.refresh();
    const auto revision = pane.body.terminal.screen().revision;
    const auto* attachment = owner.session().attachment(pane.core.id);

    workspaces.open(model, panes, clients, owner.session().id, request);
    const auto reused = owner.receive<PaneOpened>();

    pane.body.terminal.refresh();
    check(!reused.created && reused.pane_id == pane.core.id);
    check(owner.session().attachment(pane.core.id) == attachment && pane.body.terminal.screen().revision == revision);

    const auto background = requireTerminal(model.panes, workspaces.launchBackground(model, panes, clients, LaunchTab{.request_id = 2, .workspace = opened.location.workspace.id, .label = "Background", .size = size, .launch = launch}, 0));
    GhosttyColorRgb foreground;

    checkGhostty(ghostty_terminal_get(background.body.terminal.handle(), GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, &foreground));
    check(foreground.r == 17 && foreground.g == 34 && foreground.b == 51);
  }

  void testExhaustedTabIdentities(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/launch-fixture.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};
    const Launch launch{.cwd = "/", .arguments = arguments};

    workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 1, .size = size, .launch = launch});
    const auto opened = owner.receive<PaneOpened>();

    model.next_tab_id = 0;

    expectFailure([&] {
      workspaces.createWorkspace(model, panes, clients, owner.session().id, CreateWorkspace{.request_id = 2, .size = size, .launch = launch});
    },
        FailureCode::resource_limit,
        "could not create workspace");
    expectFailure([&] {
      workspaces.createTab(model, panes, clients, owner.session().id, CreateTab{.request_id = 3, .workspace = opened.location.workspace, .size = size, .launch = launch});
    },
        FailureCode::spawn_failed,
        "could not start the command");
    expectFailure([&] {
      workspaces.launchBackground(model, panes, clients, LaunchTab{.request_id = 4, .workspace = opened.location.workspace.id, .size = size, .launch = launch}, 0);
    },
        FailureCode::spawn_failed,
        "could not start the command");
    check(model.workspaces.size() == 1 && model.panes.size() == 1);
    check(model.workspaces.find(opened.location.workspace.id)->tabs.size() == 1);
  }

  // A tab no client asked for, as a new agent's or a worktree command's, is told to the window
  // that shows its workspace, which then asks for the workspace and shows the tab.
  void testBackgroundTabIsTold(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/launch-fixture.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer window{memory, model, clients, ClientRole::interactive};
    const Launch launch{.cwd = "/", .arguments = arguments};

    workspaces.open(model, panes, clients, window.session().id, OpenPane{.request_id = 1, .size = size, .launch = launch});
    const auto opened = window.receive<PaneOpened>();

    workspaces.deliverNotices(clients);
    window.session().workspace_resync.reset();
    static_cast<void>(workspaces.launchBackground(model, panes, clients, LaunchTab{.request_id = 2, .workspace = opened.location.workspace.id, .size = size, .launch = launch}, 0));
    workspaces.deliverNotices(clients);
    check(window.session().workspace_resync && window.session().workspace_resync->workspace.id == opened.location.workspace.id && !window.session().workspace_resync->workspace_closed, "the window that shows the workspace is told of its new tab");
  }

  void testLaunchDirectory() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;

    testLaunchScopes(memory);
    testEmptyDefaultTab(memory);
    testFailedLaunchLease(memory);
    testPaneReuseAndBackgroundColors(memory);
    testExhaustedTabIdentities(memory);
    testBackgroundTabIsTold(memory);
  }

  const telar::testing::Case case_launch_directory{"launch_directory.launch_directory", testLaunchDirectory};

}
