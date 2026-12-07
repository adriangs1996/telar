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
import telar.runtime.diagnostics.line;
import telar.runtime.terminal.control;
import telar.runtime.server.tests.client_peer;
import telar.testing;
import telar.testing.test_memory;
import telar.wire.clients;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.base.ds;
#if (TELAR_DIAGNOSTICS)
import telar.runtime.server.telemetry;
import telar.runtime.resources.limits;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes.send_input;

namespace telar::runtime {
  using namespace state::memory;
}
#endif

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  void testInputCapacity() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Clients inputs{clients};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/input-capacity.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};
    ClientPeer control{memory, model, clients, ClientRole::control};
    const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

    workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 1, .size = {80, 24, 0, 0}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
    const auto opened = owner.receive<PaneOpened>();
    const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);
    const std::vector<Byte> retained(TerminalBody::input_limit, 'a');

    pane.body.input.append(retained);
    const auto revision = pane.core.input_revision;
    unsigned observations = 0;
    const auto observe = [&](const auto&, std::span<const Byte>) {
      ++observations;
    };
    const auto sent = [&](const state::memory::events::InputSent&) {
      ++observations;
    };

    const ds::Array<Byte, 3> rejected{'b', 'a', 'd'};

    resources::panes::SendInput::run(panes, model.panes, inputs, owner.session(), PaneInput{pane.core.id, rejected}, sent);
    limits.deliver(model.limits, clients);
    owner.receive<Notification>();
    check(pane.body.input.readable().size() == retained.size() && std::equal(retained.begin(), retained.end(), pane.body.input.readable().begin()));
    check(observations == 0 && !pane.core.last_input);
    check(owner.session().last_input_pane == pane.core.id && owner.session().last_input_sequence == 1);

    constexpr std::string_view paste_mode = "\x1b[?2004h";

    pane.body.terminal.feed({reinterpret_cast<const Byte*>(paste_mode.data()), paste_mode.size()}, *pane.body.media);
    panes.sendText(model.panes, control.session(), SendPaneText{.request_id = 2, .pane_id = pane.core.id, .mode = PaneTextMode::prompt, .text = "new"}, {}, observe);
    const auto failure = control.receive<RequestFailed>();

    check(failure.request_id == 2 && failure.code == FailureCode::resource_limit);
    check(pane.core.input_revision == revision && observations == 0 && pane.body.input.size() == retained.size());

    limits.deliver(model.limits, clients);
    resources::Limits::query(control.session(), QueryLimits{.request_id = 3});
    const auto listed = control.receive<LimitList>();

    check(listed.entries.size() == 1 && listed.entries.front().hits == 2);
    check(listed.entries.front().reach.name == "panes.input_queue_capacity");
    check(listed.entries.front().reach.requested == retained.size() + 16);
#if TELAR_DIAGNOSTICS
    check(pane.body.input_dropped_bytes == 19);
    diagnostics::Line sample;

    sample.reset();
    diagnostics::writeRuntimeSample(sample, model, clients);
    check(sample.finish().contains("\"pane_input_dropped_bytes\":19"));
    pane.body.input_dropped_bytes = std::numeric_limits<std::uint64_t>::max() - 1;
#endif

    control.session().last_input_sequence = 7;
    clients.input_sequence = std::numeric_limits<std::uint64_t>::max();
    resources::panes::SendInput::run(panes, model.panes, inputs, owner.session(), PaneInput{pane.core.id, rejected}, sent);
    check(owner.session().last_input_sequence == 1);
    check(control.session().last_input_sequence == 0 && observations == 0);
#if TELAR_DIAGNOSTICS
    check(pane.body.input_dropped_bytes == std::numeric_limits<std::uint64_t>::max());
#endif

    pane.body.input.truncate(retained.size() - rejected.size());
    resources::panes::SendInput::run(panes, model.panes, inputs, owner.session(), PaneInput{pane.core.id, rejected}, sent);
    check(observations == 1 && pane.core.last_input);
    check(owner.session().last_input_sequence == 2);

    // A terminator in typed text cannot close the paste frame and run its tail.
    pane.body.input.truncate(0);
    std::string observed;
    const auto record = [&](const auto&, std::span<const Byte> bytes) {
      observed.append(reinterpret_cast<const char*>(bytes.data()), bytes.size());
    };

    panes.sendText(model.panes, control.session(), SendPaneText{.request_id = 4, .pane_id = pane.core.id, .mode = PaneTextMode::prompt, .text = "a\x1b[201~b"}, {}, record);
    check(control.receive<RequestCompleted>().request_id == 4);
    // The queue was flushed to the pty, so what it received is what the observer saw.
    check(observed == "\x1b[200~a [201~b\x1b[201~\r");
    panes.remove(model, clients, pane.core.id);
  }

  // A command the editor runs is answered: refused while the pane's input queue is full, with
  // nothing typed, and completed once there is room, as the editor keeps a refused one.
  void testCommandIsAnswered() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Clients inputs{clients};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/input-capacity.sock"}};
    resources::Workspaces workspaces{memory};
    ClientPeer owner{memory, model, clients, ClientRole::interactive};
    ClientPeer outsider{memory, model, clients, ClientRole::interactive};
    const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

    workspaces.open(model, panes, clients, owner.session().id, OpenPane{.request_id = 1, .size = {80, 24, 0, 0}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
    const auto opened = owner.receive<PaneOpened>();
    const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);
    const std::vector<Byte> retained(TerminalBody::input_limit, 'a');
    const ds::Array<Byte, 4> command{'m', 'a', 'k', 'e'};

    pane.body.input.append(retained);
    resources::panes::SendInput::run(panes, model.panes, inputs, owner.session(), RunPaneCommand{.request_id = 2, .pane_id = pane.core.id, .text = command}, [](const state::memory::events::InputSent&) {});
    const auto refused = owner.receive<RequestFailed>();

    check(refused.request_id == 2 && refused.code == FailureCode::resource_limit && refused.message.contains("input queue"), "a full queue refuses the command with why");
    check(pane.body.input.size() == retained.size(), "and types none of it");

    pane.body.input.truncate(0);
    resources::panes::SendInput::run(panes, model.panes, inputs, owner.session(), RunPaneCommand{.request_id = 3, .pane_id = pane.core.id, .text = command}, [](const state::memory::events::InputSent&) {});
    check(owner.receive<RequestCompleted>().request_id == 3, "a command typed is completed");

    bool rejected = false;

    try {
      resources::panes::SendInput::run(panes, model.panes, inputs, outsider.session(), RunPaneCommand{.request_id = 4, .pane_id = pane.core.id, .text = command}, [](const state::memory::events::InputSent&) {});
    } catch (const RequestError& error) {
      rejected = error.code() == FailureCode::invalid_request;
    }

    check(rejected, "a client the pane is not attached to is refused");
    panes.remove(model, clients, pane.core.id);
  }

  const telar::testing::Case case_input_capacity{"input_capacity.input_capacity", testInputCapacity};
  const telar::testing::Case case_command_is_answered{"input_capacity.command_is_answered", testCommandIsAnswered};
}
