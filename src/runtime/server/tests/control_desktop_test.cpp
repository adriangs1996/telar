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
#include <cmath>
#include <ghostty/vt.h>
#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>
#include <new>
#include <poll.h>
#include <sys/stat.h>
#include <termios.h>

import std;
import telar.runtime.dispatch.entry_table;
import telar.runtime.dispatch;
import telar.runtime.resources.workspaces;
import telar.base.memory.allocators;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.runtime.server.tests.client_peer;
import telar.config.runtime;
import telar.wire.pane_io;
import telar.wire.vocabulary;
import telar.testing;
import telar.testing.test_memory;
import telar.lua;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes.configure_terminal;
import telar.base.ds;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  namespace {
    std::string query(auto& terminal, std::string_view input, auto&... media) {
      terminal.feed({reinterpret_cast<const Byte*>(input.data()), input.size()}, media...);
      std::string output;

      while (!terminal.responses().empty()) {
        const auto response = terminal.responses();

        output.append(reinterpret_cast<const char*>(response.data()), response.size());
        terminal.consumeResponses(response.size(), media...);
      }

      return output;
    }

    void policyConfiguration(ConcurrentMemory& memory) {
      MemoryAdapter erased{memory};
      lua::Vm<Memory> vm{erased};

      vm.execute("return {clipboard_read='allow', clipboard_write='deny', title_report=true, checksum_report=true, color_format='8-bit', answerback='telar'}", "control-policy");
      control::Policy policy;

      config::readControlPolicy(lua::Value{vm.state(), -1, "control_queries"}, policy);
      check(policy.clipboard_read == control::Access::allow && policy.clipboard_write == control::Access::deny);
      check(policy.title_report && policy.checksum_report && policy.color_format == control::ColorFormat::eight_bit);
      check(std::string_view{policy.answerback.data(), policy.answerback_length} == "telar");
      vm.execute("return {clipboard_read='invalid'}", "invalid-control-policy");
      bool refused = false;

      try {
        config::readControlPolicy(lua::Value{vm.state(), -1, "control_queries"}, policy);
      } catch (const lua::Error&) {
        refused = true;
      }

      check(refused);
    }

    void ptyReports(PaneRef<TerminalBody> pane, auto& panes, std::string_view expected) {
      constexpr std::string_view marker = "\x1b[0n";
      constexpr std::string_view status = "\x1b[5n";

      pane.body.terminal.feed({reinterpret_cast<const Byte*>(status.data()), status.size()}, *pane.body.media);
      panes.flushInput(pane);
      std::string actual;
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{3};

      while (actual.size() < expected.size() + marker.size() || !actual.ends_with(marker)) {
        check(std::chrono::steady_clock::now() < deadline);
        pollfd input{.fd = pane.body.process->descriptor(), .events = POLLIN, .revents = 0};
        const auto ready = ::poll(&input, 1, 10);
        if (ready < 0 && errno == EINTR) {
          continue;
        }

        check(ready >= 0);
        if (ready == 0) {
          continue;
        }

        ds::Array<char, 4096> bytes;
        const auto count = ::read(input.fd, bytes.dataMut(), bytes.size());
        if (count < 0 && (errno == EINTR || errno == EAGAIN)) {
          continue;
        }

        check(count > 0);
        actual.append(bytes.data(), static_cast<std::size_t>(count));
        check(actual.size() <= bytes.size());
      }

      if (actual != std::string{expected} + std::string{marker}) {
        std::fputs("Unexpected desktop PTY bytes: ", stderr);
        for (const auto byte : actual) {
          std::fprintf(stderr, "%02x", static_cast<unsigned char>(byte));
        }

        std::fputc('\n', stderr);
      }

      check(actual == std::string{expected} + std::string{marker});
    }

    void paletteNotification(ConcurrentMemory& memory) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Limits limits;
      NativeEventLoop<ConcurrentMemory> native_poller{memory};
      dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/control-notifications.sock"}};
      resources::Workspaces workspaces{memory};
      ClientPeer client{memory, model, clients, ClientRole::interactive};
      const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

      workspaces.open(model, panes, clients, client.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      const auto pane = telar::runtime::requireTerminal(model.panes, client.receive<PaneOpened>().pane_id);
      termios settings{};

      check(::tcgetattr(pane.body.process->descriptor(), &settings) == 0);
      ::cfmakeraw(&settings);
      check(::tcsetattr(pane.body.process->descriptor(), TCSANOW, &settings) == 0);
      ConfigurePaneDesktop desktop{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .light = true};

      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
      query(pane.body.terminal, "\x1b[?2031h", *pane.body.media);
      ptyReports(pane, panes, "");

      desktop.palette = ds::Array<Byte, 48>{};
      (desktop.palette.getMut()).atMut(0) = 17;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
      ptyReports(pane, panes, "\x1b[?997;2n");
      check(query(pane.body.terminal, "\x1b]4;0;#112233\x1b\\\x1b]10;#223344\x1b\\\x1b]21;foreground=#334455\x1b\\", *pane.body.media).empty());
      ptyReports(pane, panes, "");
      panes.remove(model, clients, pane.core.id);
    }

    void notificationTransitions(ConcurrentMemory& memory) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Limits limits;
      NativeEventLoop<ConcurrentMemory> native_poller{memory};
      dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/control-notification-transitions.sock"}};
      resources::Workspaces workspaces{memory};
      ClientPeer first{memory, model, clients, ClientRole::interactive};
      ClientPeer second{memory, model, clients, ClientRole::interactive};
      const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

      workspaces.open(model, panes, clients, first.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      const auto pane = telar::runtime::requireTerminal(model.panes, first.receive<PaneOpened>().pane_id);

      check(!pane.body.terminal.hasPendingControl());
      termios settings{};

      check(::tcgetattr(pane.body.process->descriptor(), &settings) == 0);
      ::cfmakeraw(&settings);
      check(::tcsetattr(pane.body.process->descriptor(), TCSANOW, &settings) == 0);
      ConfigurePaneDesktop one{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .light = true};

      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, first.session(), one);
      constexpr std::string_view subscriptions = "\x1b[?2031;2033;1004;2048h";

      pane.body.terminal.feed({reinterpret_cast<const Byte*>(subscriptions.data()), subscriptions.size()}, *pane.body.media);
      ptyReports(pane, panes, "\x1b[?999;1n\x1b[O\x1b[48;24;80;432;720t");
      panes.attach(model, second.session(), pane.core.id, {80, 24, 9, 18});
      ptyReports(pane, panes, "");

      auto two = one;

      two.light = false;
      two.focused = true;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, second.session(), two);
      ptyReports(pane, panes, "\x1b[I");
      panes.resize(model, second.session(), PaneResize{.pane_id = pane.core.id, .size = {100, 30, 8, 16}});
      ptyReports(pane, panes, "");
      panes.resize(model, first.session(), PaneResize{.pane_id = pane.core.id, .size = {100, 30, 8, 16}});
      ptyReports(pane, panes, "\x1b[48;30;100;480;800t");

      one.visible = false;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, first.session(), one);
      ptyReports(pane, panes, "\x1b[?997;1n");
      one.visible = true;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, first.session(), one);
      ptyReports(pane, panes, "\x1b[?997;2n");
      two.visible = false;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, second.session(), two);
      ptyReports(pane, panes, "\x1b[O");
      two.visible = true;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, second.session(), two);
      ptyReports(pane, panes, "\x1b[I");
      panes.detach(model, clients, {.client = first.session().id, .pane = pane.core.id});
      ptyReports(pane, panes, "\x1b[?997;1n");
      panes.resize(model, second.session(), PaneResize{.pane_id = pane.core.id, .size = {100, 40, 8, 16}});
      ptyReports(pane, panes, "\x1b[48;40;100;640;800t");

      second.session().connection.flagsMut().closing = true;
      panes.detachAll(model, clients, second.session().id);
      ptyReports(pane, panes, "\x1b[?997;1n\x1b[?999;2n\x1b[O");
      check(query(pane.body.terminal, "\x1b[18t", *pane.body.media) == "\x1b[8;40;100t");
      ClientPeer reconnected{memory, model, clients, ClientRole::interactive};

      panes.attach(model, reconnected.session(), pane.core.id, {100, 40, 8, 16});
      check(!pane.body.terminal.hasPendingControl());
      ptyReports(pane, panes, "\x1b[?997;1n");
      panes.resize(model, reconnected.session(), PaneResize{.pane_id = pane.core.id, .size = {120, 50, 8, 16}});
      ptyReports(pane, panes, "\x1b[48;50;120;800;960t");
      auto three = two;

      three.focused = false;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, reconnected.session(), three);
      ptyReports(pane, panes, "\x1b[?997;1n\x1b[?999;1n");

      check(query(pane.body.terminal, "\x1b[?2031;2033;1004;2048l", *pane.body.media).empty());
      three.visible = false;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, reconnected.session(), three);
      panes.resize(model, reconnected.session(), PaneResize{.pane_id = pane.core.id, .size = {120, 60, 8, 16}});
      ptyReports(pane, panes, "");
      check(query(pane.body.terminal, "\x1b[?2031h", *pane.body.media).empty());
      ConfigureTerminalColors colors{{.foreground = ds::Array<Byte, 3>{22, 33, 44}}};

      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, reconnected.session(), colors);
      ptyReports(pane, panes, "\x1b[?997;1n");
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, reconnected.session(), colors);
      ptyReports(pane, panes, "");

      // Only the editor colors changed: the pane's programs see no new colors, and the theme they
      // read through `telar pane theme` has them.
      colors.syntax = ds::Array<Byte, TerminalTheme::syntax_roles * 3>{};
      colors.syntax.getMut().atMut(0) = 7;
      colors.syntax_italic = 0b10;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, reconnected.session(), colors);
      ptyReports(pane, panes, "");
      reconnected.session().connection.send(panes.readTheme(model.panes, &reconnected.session().colors, ReadPaneTheme{.request_id = 9, .pane_id = pane.core.id, .pane_generation = pane.core.generation}));

      const auto theme = reconnected.receive<PaneTheme>();

      check(theme.request_id == 9 && theme.pane_id == pane.core.id);
      check(theme.theme.hasValue() && *theme.theme == static_cast<const TerminalTheme&>(colors));
      reconnected.session().connection.send(panes.readTheme(model.panes, nullptr, ReadPaneTheme{.request_id = 10, .pane_id = pane.core.id, .pane_generation = pane.core.generation}));
      check(!reconnected.receive<PaneTheme>().theme.hasValue());
      panes.remove(model, clients, pane.core.id);
    }

    void interruptedResponseWrites(ConcurrentMemory& memory) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Limits limits;
      NativeEventLoop<ConcurrentMemory> native_poller{memory};
      dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/control-interrupted-writes.sock"}};
      resources::Workspaces workspaces{memory};
      ClientPeer client{memory, model, clients, ClientRole::interactive};
      const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

      workspaces.open(model, panes, clients, client.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      const auto pane = telar::runtime::requireTerminal(model.panes, client.receive<PaneOpened>().pane_id);
      termios settings{};

      check(::tcgetattr(pane.body.process->descriptor(), &settings) == 0);
      ::cfmakeraw(&settings);
      check(::tcsetattr(pane.body.process->descriptor(), TCSANOW, &settings) == 0);
      constexpr std::size_t owned_bytes = 2048;
      auto owned = std::make_shared<std::vector<Byte>>(owned_bytes, 'x');
      const std::weak_ptr lifetime{owned};

      check(pane.body.pty_responses->tryPushOwned(*owned, owned));
      std::string expected(owned_bytes, 'x');

      owned.reset();
      for (std::size_t index = 1; index < PtyResponseQueue::message_capacity; ++index) {
        const auto response = "\x1b[" + std::to_string(index) + "n";

        check(pane.body.pty_responses->tryPush({reinterpret_cast<const Byte*>(response.data()), response.size()}));
        expected += response;
      }

      constexpr std::string_view status = "\x1b[5n";

      pane.body.terminal.feed({reinterpret_cast<const Byte*>(status.data()), status.size()}, *pane.body.media);
      check(pane.body.terminal.hasPendingControl());
      constexpr std::string_view user_input = "USER";

      pane.body.input.append({reinterpret_cast<const Byte*>(user_input.data()), user_input.size()});
      expected += "\x1b[0n";
      expected += user_input;
      enum class Result {
        interrupted,
        short_header,
        would_block,
        across_boundary,
        interrupted_again,
        drain,
      };

      constexpr ds::Array results{Result::interrupted, Result::short_header, Result::would_block, Result::across_boundary, Result::interrupted_again, Result::drain};
      std::size_t calls = 0;
      bool crossed_message = false;
      const auto writer = [&](int descriptor, std::span<const iovec> vectors) -> ssize_t {
        const auto result = calls < results.size() ? results[calls] : Result::drain;

        ++calls;
        if (result == Result::interrupted || result == Result::interrupted_again || result == Result::would_block) {
          errno = result == Result::would_block ? EAGAIN : EINTR;
          return -1;
        }

        auto remaining = result == Result::short_header ? 2 : result == Result::across_boundary ? owned_bytes + 7
                                                                                                : SIZE_MAX;
        ds::Array<iovec, PtyResponseQueue::message_capacity> prefix;
        std::size_t count = 0;

        for (const auto vector : vectors) {
          const auto length = std::min(remaining, vector.iov_len);

          prefix.atMut(count++) = {vector.iov_base, length};
          remaining -= length;
          if (remaining == 0) {
            break;
          }
        }

        const auto written = ::writev(descriptor, prefix.data(), static_cast<int>(count));

        check(written > 0 || (written < 0 && (errno == EAGAIN || errno == EINTR)));
        if (written > 0 && static_cast<std::size_t>(written) > vectors.front().iov_len) {
          crossed_message = true;
        }

        return written;
      };

      const auto original = pane.body.pty_responses->snapshot();

      pane.body.write(writer);
      check(calls == 1 && pane.body.pty_responses->snapshot().bytes == original.bytes && !lifetime.expired());
      pane.body.write(writer);
      check(calls == 2 && pane.body.pty_responses->snapshot().bytes == original.bytes - 2 && !lifetime.expired());
      pane.body.write(writer);
      check(calls == 3 && pane.body.pty_responses->snapshot().bytes == original.bytes - 2 && pane.body.terminal.hasPendingControl());
      pane.body.write(writer);
      check(calls == 4 && pane.body.pty_responses->snapshot().bytes < original.bytes - 2);
      const auto retained = pane.body.pty_responses->snapshot();

      pane.body.write(writer);
      check(calls == 5 && pane.body.pty_responses->snapshot().bytes == retained.bytes);
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{3};

      while (!pane.body.pty_responses->empty()) {
        check(std::chrono::steady_clock::now() < deadline);
        pane.body.write(writer);
      }

      check(calls >= results.size() && crossed_message && lifetime.expired() && !pane.body.terminal.hasPendingControl() && !pane.body.input.empty());
      pane.body.write();
      check(!pane.body.hasInput() && pane.body.pty_responses->snapshot().dropped == 0);
      ptyReports(pane, panes, expected);
      panes.remove(model, clients, pane.core.id);
    }

    void multipleClients(ConcurrentMemory& memory) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Limits limits;
      NativeEventLoop<ConcurrentMemory> native_poller{memory};
      dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/control-desktop.sock"}};
      resources::Workspaces workspaces{memory};
      ClientPeer first{memory, model, clients, ClientRole::interactive};
      ClientPeer second{memory, model, clients, ClientRole::interactive};
      ClientPeer outsider{memory, model, clients, ClientRole::interactive};
      const ds::Array<std::string_view, 1> arguments{"/bin/cat"};
      const Launch launch{.cwd = "/tmp", .arguments = arguments};

      workspaces.open(model, panes, clients, first.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = launch});
      const auto opened = first.receive<PaneOpened>();
      const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);

      panes.attach(model, second.session(), pane.core.id, {80, 24, 9, 18});
      auto* workspace = model.workspaces.find(pane.core.location.workspace.id);

      check(workspace != nullptr);
      workspace->geometry_client = second.session().id;

      check(query(pane.body.terminal, "\x1b[?998n", *pane.body.media) == "\x1b[?999;2n");
      ConfigurePaneDesktop one{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .focused = false, .light = true, .foreground = ds::Array<Byte, 3>{0, 0, 0}, .background = ds::Array<Byte, 3>{255, 255, 255}, .cursor = ds::Array<Byte, 3>{1, 2, 3}};
      ds::Array<Byte, 256> encoded;
      ds::Array<Byte, 512> arena;
      DecodeStorage storage{arena.viewMut()};
      const auto decoded = Codec::decode<ConfigurePaneDesktop>(Codec::encode(one, encoded.viewMut()), storage);

      check(decoded == one);
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, first.session(), decoded);
      auto two = one;

      two.light = false;
      two.focused = true;
      two.cursor = ds::Array<Byte, 3>{4, 5, 6};
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, second.session(), two);
      check(query(pane.body.terminal, "\x1b[?996n\x1b[?998n\x1b]12;?\x1b\\", *pane.body.media) == "\x1b[?997;2n\x1b[?999;1n\x1b]12;rgb:0101/0202/0303\x1b\\");

      bool stale = false;
      auto old = one;

      ++old.pane_generation;
      try {
        resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, first.session(), old);
      } catch (const RequestError&) {
        stale = true;
      }

      check(stale);
      bool unattached = false;

      try {
        resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, outsider.session(), one);
      } catch (const RequestError&) {
        unattached = true;
      }

      check(unattached);

      panes.release(model, clients, {.client = first.session().id, .pane = pane.core.id});
      check(query(pane.body.terminal, "\x1b[?996n\x1b[?998n\x1b]12;?\x1b\\", *pane.body.media) == "\x1b[?997;1n\x1b[?999;1n\x1b]12;rgb:0404/0505/0606\x1b\\");
      second.session().connection.flagsMut().closing = true;
      panes.detachAll(model, clients, second.session().id);
      check(query(pane.body.terminal, "\x1b[?996n\x1b[?998n", *pane.body.media) == "\x1b[?997;1n\x1b[?999;2n");
      panes.remove(model, clients, pane.core.id);
    }
  }

  const telar::testing::Case case_policy_configuration{
      "control_desktop.policy_configuration",
      [] {
        telar::testing::TestMemory adapter;
        ConcurrentMemory& memory = adapter;

        policyConfiguration(memory);
      },
  };
  const telar::testing::Case case_multiple_clients{
      "control_desktop.multiple_clients",
      [] {
        telar::testing::TestMemory adapter;
        ConcurrentMemory& memory = adapter;

        multipleClients(memory);
      },
  };
  const telar::testing::Case case_palette_notification{
      "control_desktop.palette_notification",
      [] {
        telar::testing::TestMemory adapter;
        ConcurrentMemory& memory = adapter;

        paletteNotification(memory);
      },
  };
  const telar::testing::Case case_notification_transitions{
      "control_desktop.notification_transitions",
      [] {
        telar::testing::TestMemory adapter;
        ConcurrentMemory& memory = adapter;

        notificationTransitions(memory);
      },
  };
  const telar::testing::Case case_interrupted_response_writes{
      "control_desktop.interrupted_response_writes",
      [] {
        telar::testing::TestMemory adapter;
        ConcurrentMemory& memory = adapter;

        interruptedResponseWrites(memory);
      },
  };

}
