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
#include <poll.h>
#include <sys/stat.h>
#include <termios.h>

import std;
import telar.runtime.dispatch.entry_table;
import telar.runtime.dispatch;
import telar.runtime.resources.workspaces;
import telar.base.memory.allocators;
import telar.config.runtime;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.runtime.terminal.control.clipboard;
import telar.runtime.server.tests.client_peer;
import telar.runtime.server.tests.clipboard_task;
import telar.runtime.terminal.text_reader;
import telar.wire.clipboard;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.testing;
import telar.testing.test_memory;
import telar.platform.process;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.runtime.resources.panes.paste;
import telar.runtime.resources.panes.configure_terminal;
import telar.runtime.transport.connection;
import telar.base.ds;
import telar.runtime.resources.limits;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.clients;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  // Paste paces a terminal's reading by its media only once it resumed one: these tests paste.
  struct UnpacedMedia {
    void updateReadInterest(const auto& /*pane*/) const noexcept {}
  };

  constexpr UnpacedMedia paced{};

  using telar::testing::check;

  // The pane a completion was for; null when it was for none.
  const telar::runtime::Pane* completedPane(const telar::ds::Option<telar::runtime::PaneRef<telar::runtime::TerminalBody>>& pane) {
    return pane ? &pane->core : nullptr;
  }

  using namespace telar;
  using namespace telar::runtime;
  using namespace telar::runtime::control_test;

  namespace {
    std::span<const Byte> bytes(std::string_view text) {
      return {reinterpret_cast<const Byte*>(text.data()), text.size()};
    }

    std::string drain(auto& terminal, auto&... media) {
      std::string result;

      while (!terminal.responses().empty()) {
        const auto pending = terminal.responses();

        result.append(reinterpret_cast<const char*>(pending.data()), pending.size());
        terminal.consumeResponses(pending.size(), media...);
      }

      return result;
    }

    struct MemoryClipboard {
      unsigned inspections = 0;
      unsigned reads = 0;
      unsigned writes = 0;
      bool primary_supported = false;
      std::vector<ClipboardContent> contents{{"text/plain", {'h', 'e', 'l', 'l', 'o'}}, {"text/html", {'<', 'b', '>', 'x', '<', '/', 'b', '>'}}};

      bool supports(bool primary) {
        ++inspections;
        return !primary || primary_supported;
      }

      ClipboardResult read(const OwnedClipboardTask& task) {
        ++reads;
        ClipboardResult result{.status = ClipboardDesktopStatus::success};

        if (task.listing) {
          for (const auto& content : contents) {
            result.available.push_back(content.mime);
          }
        }

        for (const auto& mime : task.mimes) {
          for (const auto& content : contents) {
            if (mime == content.mime) {
              result.contents.push_back(content);
              break;
            }
          }
        }

        return result;
      }

      ClipboardResult write(const OwnedClipboardTask& task) {
        ++writes;
        contents = task.contents;
        return {.status = ClipboardDesktopStatus::success};
      }
    };

    void complete(auto& terminal, const OwnedClipboardTask& task, ClipboardConsent consent, MemoryClipboard& provider) {
      auto& clipboard = terminal.clipboardControl();

      check(clipboard.complete({1, 13}, CompleteClipboardDesktop{
                                            .ticket = task.ticket,
                                            .status = consent == ClipboardConsent::deny ? ClipboardDesktopStatus::denied : ClipboardDesktopStatus::success,
                                            .remember = task.rememberable && consent == ClipboardConsent::session,
                                            .prepared = true,
                                        }));

      if (consent == ClipboardConsent::deny) {
        terminal.resumeControl();
        return;
      }

      check(clipboard.execution().hasValue());
      clipboard.committed();
      const auto result = executeClipboard(task, consent, provider);
      ds::Array<ClipboardRepresentation, 4> contents;
      ds::Array<std::string_view, 16> available;

      for (std::size_t index = 0; index < result.contents.size(); ++index) {
        contents.atMut(index) = {result.contents[index].mime, result.contents[index].data};
      }

      for (std::size_t index = 0; index < result.available.size(); ++index) {
        available.atMut(index) = result.available[index];
      }

      check(terminal.clipboardControl().complete({1, 13}, CompleteClipboardDesktop{
                                                              .ticket = task.ticket,
                                                              .status = result.status,
                                                              .remember = result.status == ClipboardDesktopStatus::success && task.rememberable && consent == ClipboardConsent::session,
                                                              .contents = std::span{contents}.first(result.contents.size()),
                                                              .available = std::span{available}.first(result.available.size()),
                                                          }));

      terminal.resumeControl();
    }

    OwnedClipboardTask take(auto& terminal) {
      auto& clipboard = terminal.clipboardControl();
      const auto request = clipboard.request(7, 11);

      check(request.hasValue());
      std::vector<Byte> wire(Codec::encodedSize(*request));
      ds::Array<Byte, 32 * 1024> arena;
      DecodeStorage storage{arena.viewMut()};
      OwnedClipboardTask task{Codec::decode<ClipboardDesktopRequest>(Codec::encode(*request, wire), storage)};

      std::fill(wire.begin(), wire.end(), 0xff);
      std::ranges::fill(arena.viewMut(), 0xff);
      clipboard.announced();
      return task;
    }

    void finishDesktop(auto& panes, auto& client, auto& pane, const OwnedClipboardTask& task, const ClipboardResult& result) {
      ds::Array<ClipboardRepresentation, 4> contents;
      ds::Array<std::string_view, 16> available;

      check(result.contents.size() <= contents.size() && result.available.size() <= available.size());
      for (std::size_t index = 0; index < result.contents.size(); ++index) {
        contents.atMut(index) = {result.contents[index].mime, result.contents[index].data};
      }

      for (std::size_t index = 0; index < result.available.size(); ++index) {
        available.atMut(index) = result.available[index];
      }

      check(completedPane(resources::Clipboard::complete(panes, client.session(), CompleteClipboardDesktop{
                                                                                      .ticket = task.ticket,
                                                                                      .status = result.status,
                                                                                      .contents = std::span{contents}.first(result.contents.size()),
                                                                                      .available = std::span{available}.first(result.available.size()),
                                                                                  })) == &pane.core);
    }

    void protocolAndPermissions(auto& memory) {
      Terminal terminal{memory, TerminalSize{80, 24, 9, 18}, TerminalPurpose::separate_media};
      auto& clipboard = terminal.clipboardControl();
      MemoryClipboard provider;
      constexpr std::string_view request = "\x1b]5522;type=read:id=req:name=QXBw:pw=cHc=;dGV4dC9wbGFpbiB0ZXh0L2h0bWwgLg==\a";

      terminal.feed(bytes(request));
      check(drain(terminal) == "\x1b]5522;type=read:status=EPERM:id=req\a");
      check(provider.inspections == 0 && !clipboard.route());
      const ds::Array<control::ClipboardRoute, 1> routes{{{1, 13}}};

      clipboard.routes(routes, routes[0]);
      terminal.feed(bytes(request));
      auto task = take(terminal);

      check(task.prompt && task.rememberable && task.name == "App" && task.mimes.size() == 2 && task.listing);
      auto stale = task.ticket;

      ++stale.nonce;
      check(!clipboard.complete(routes[0], CompleteClipboardDesktop{.ticket = stale}));
      check(!clipboard.complete({2, 13}, CompleteClipboardDesktop{.ticket = task.ticket}));
      complete(terminal, task, ClipboardConsent::deny, provider);
      check(provider.inspections == 0 && provider.reads == 0);
      check(drain(terminal) == "\x1b]5522;type=read:status=EPERM:id=req\a");

      terminal.feed(bytes(request));
      task = take(terminal);
      complete(terminal, task, ClipboardConsent::session, provider);
      check(provider.reads == 1);
      check(drain(terminal) == "\x1b]5522;type=read:status=OK:id=req\a"
                               "\x1b]5522;type=read:status=DATA:id=req:mime=Lg==;dGV4dC9wbGFpbiB0ZXh0L2h0bWwK\a"
                               "\x1b]5522;type=read:status=DATA:id=req:mime=dGV4dC9wbGFpbg==;aGVsbG8=\a"
                               "\x1b]5522;type=read:status=DATA:id=req:mime=dGV4dC9odG1s;PGI+eDwvYj4=\a"
                               "\x1b]5522;type=read:status=DONE:id=req\a");
      terminal.feed(bytes(request));
      task = take(terminal);
      check(!task.prompt);
      complete(terminal, task, ClipboardConsent::once, provider);
      drain(terminal);

      terminal.feed(bytes("\x1b]5522;type=write:id=write:name=QXBw:pw=cHc=\x1b\\"
                          "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;aG\x1b\\"
                          "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;VsbG8=\x1b\\"
                          "\x1b]5522;type=wdata:id=other\x1b\\"));
      terminal.controlPolicy().clipboard_write = control::Access::ask;
      task = take(terminal);
      // Write policy was allow at commit; a read grant still does not authorize
      // a subsequent write committed under ask.
      check(task.write && task.contents.size() == 1 && task.contents[0].data == provider.contents[0].data);
      complete(terminal, task, ClipboardConsent::once, provider);
      check(provider.writes == 1);
      check(drain(terminal) == "\x1b]5522;type=write:status=DONE:id=write\x1b\\");
      terminal.feed(bytes("\x1b]5522;type=write:id=again:name=QXBw:pw=cHc=\x1b\\\x1b]5522;type=wdata\x1b\\"));
      task = take(terminal);
      check(task.prompt && task.contents.empty());
      complete(terminal, task, ClipboardConsent::once, provider);
      check(provider.writes == 2 && provider.contents.empty());
      drain(terminal);

      terminal.controlPolicy().clipboard_write = control::Access::deny;
      terminal.feed(bytes("\x1b]5522;type=write:id=denied\a"));
      check(drain(terminal) == "\x1b]5522;type=write:status=EPERM:id=denied\a");
      terminal.feed(bytes("\x1b]52;c;?\a"));
      task = take(terminal);
      check(task.prompt && !task.rememberable);
      complete(terminal, task, ClipboardConsent::deny, provider);
      check(drain(terminal) == "\x1b]52;c;\x1b\\");
      terminal.controlPolicy().clipboard_read = control::Access::allow;
      provider.contents = {{"text/plain", {'h', 'e', 'l', 'l', 'o'}}};
      terminal.feed(bytes("\x1b]52;c;?\a"));
      task = take(terminal);
      check(!task.prompt);
      complete(terminal, task, ClipboardConsent::once, provider);
      check(drain(terminal) == "\x1b]52;c;aGVsbG8=\x1b\\");
      check(terminal.effects().clipboard_revision == 0);
    }

    void lifetimeAndPressure(auto& memory) {
      Terminal terminal{memory, TerminalSize{80, 24, 9, 18}, TerminalPurpose::separate_media};
      auto& clipboard = terminal.clipboardControl();
      const ds::Array<control::ClipboardRoute, 1> routes{{{1, 13}}};

      clipboard.routes(routes, routes[0]);
      constexpr std::string_view request = "\x1b]5522;type=read:id=x;dGV4dC9wbGFpbg==\x1b\\";

      terminal.feed(bytes(request));
      auto task = take(terminal);

      clipboard.routes({}, {});
      terminal.resumeControl();
      check(drain(terminal) == "\x1b]5522;type=read:status=EPERM:id=x\x1b\\");
      check(!clipboard.complete(routes[0], CompleteClipboardDesktop{.ticket = task.ticket}));
      check(clipboard.cancellation()->ticket == task.ticket);
      clipboard.cancelled();
      clipboard.routes(routes, routes[0]);
      terminal.feed(bytes(request));
      task = take(terminal);
      clipboard.expire(control::Clipboard::Clock::now() + std::chrono::seconds{31});
      terminal.resumeControl();
      check(drain(terminal) == "\x1b]5522;type=read:status=EPERM:id=x\x1b\\");

      check(clipboard.cancellation()->ticket == task.ticket);
      clipboard.cancelled();
      terminal.feed(bytes(request));
      task = take(terminal);
      std::string burst;
      std::string expected;

      for (unsigned index = 0; index < 65; ++index) {
        burst.append("\x1b[5n");
        expected.append("\x1b[0n");
      }

      terminal.feed(bytes(burst));
      MemoryClipboard provider;

      complete(terminal, task, ClipboardConsent::once, provider);
      expected.append("\x1b]5522;type=read:status=OK:id=x\x1b\\"
                      "\x1b]5522;type=read:status=DATA:id=x:mime=dGV4dC9wbGFpbg==;aGVsbG8=\x1b\\"
                      "\x1b]5522;type=read:status=DONE:id=x\x1b\\");
      check(drain(terminal) == expected);
      check(!terminal.hasPendingControl() && provider.reads == 1);
    }

    void traditionalEncoding(auto& memory) {
      Terminal terminal{memory, TerminalSize{80, 24, 9, 18}, TerminalPurpose::separate_media};
      auto& clipboard = terminal.clipboardControl();
      const ds::Array<control::ClipboardRoute, 1> routes{{{1, 13}}};

      clipboard.routes(routes, routes[0]);
      MemoryClipboard provider;

      for (const auto encoded : {"YQ==", "YQ", "YR==", "YR", "YWI=", "YWI", "YWJ=", "YWJ"}) {
        terminal.feed(bytes(std::string{"\x1b]52;c;"} + encoded + "\a"));
        const auto task = take(terminal);

        check(task.write && task.contents.size() == 1);
        const std::string expected = std::string_view{encoded}.starts_with("YQ") || std::string_view{encoded}.starts_with("YR") ? "a" : "ab";

        check(std::string_view{reinterpret_cast<const char*>(task.contents[0].data.data()), task.contents[0].data.size()} == expected);
        complete(terminal, task, ClipboardConsent::once, provider);
        check(drain(terminal).empty());
      }

      for (const auto encoded : {"YQ=", "Y===", "YQ===", "YQ==YQ==", "Y Q==", "!!", "A", "AB=C"}) {
        terminal.feed(bytes(std::string{"\x1b]52;c;"} + encoded + "\a"));
        check(!clipboard.request(7, 11));
        check(drain(terminal).empty());
      }

      for (const auto selection : {'c', 'p', 's', 'x'}) {
        const auto sequence = std::string{"\x1b]52;"} + selection + ";?\a";

        terminal.feed(bytes(sequence));
        const auto task = take(terminal);

        check(!task.primary && task.prompt);
        const auto inspections = provider.inspections;

        complete(terminal, task, ClipboardConsent::deny, provider);
        const auto response_kind = selection == 'x' ? 'c' : selection;

        check(drain(terminal) == std::string{"\x1b]52;"} + response_kind + ";\x1b\\");
        check(provider.inspections == inspections);
      }

      terminal.feed(bytes("\x1b]52;c;?\a"));
      const auto task = take(terminal);

      clipboard.routes({}, {});
      terminal.resumeControl();
      check(drain(terminal).empty());
      check(!clipboard.complete(routes[0], CompleteClipboardDesktop{.ticket = task.ticket, .status = ClipboardDesktopStatus::denied, .prepared = true}));
    }

    struct FailingAllocator {
      SystemAllocator system;
      bool fail = false;
      bool fail_small = false;

      void* allocate(std::size_t size, std::size_t alignment) noexcept {
        return fail || (fail_small && size < 128) ? nullptr : system.allocate(size, alignment);
      }

      void deallocate(void* pointer, std::size_t size, std::size_t alignment) noexcept {
        system.deallocate(pointer, size, alignment);
      }
    };

    void encodingFailure(bool retained_paste, bool owner_failure = false) {
      FailingAllocator upstream;
      BudgetAllocator budget{upstream, 64 * 1024 * 1024};
      SynchronizedAllocator synchronized{budget};
      MemoryAdapter adapter{synchronized};
      ConcurrentMemory& memory = adapter;

      {
        Terminal terminal{memory, TerminalSize{80, 24, 9, 18}, TerminalPurpose::separate_media};
        auto& clipboard = terminal.clipboardControl();
        const ds::Array<control::ClipboardRoute, 1> routes{{{1, 13}}};

        clipboard.routes(routes, routes[0]);
        terminal.feed(bytes("\x1b]5522;type=read:id=failure;dGV4dC9wbGFpbg==\x1b\\"));
        auto task = take(terminal);

        if (retained_paste) {
          std::string burst;

          for (unsigned index = 0; index < 64; ++index) {
            burst.append("\x1b[5n");
          }

          terminal.feed(bytes(burst));
          const std::string mime(256, 'a');
          const ds::Array<std::string_view, 16> available{mime, mime, mime, mime, mime, mime, mime, mime, mime, mime, mime, mime, mime, mime, mime, mime};

          check(clipboard.paste(routes[0], false, available));
          terminal.resumeControl();
        }

        MemoryClipboard provider;

        provider.contents = {{"text/plain", std::vector<Byte>(4096, 'x')}};
        upstream.fail = !owner_failure;
        upstream.fail_small = owner_failure;
        complete(terminal, task, ClipboardConsent::once, provider);
        const auto result = drain(terminal);

        check(result.ends_with("\x1b]5522;type=read:status=EIO:id=failure\x1b\\"));
        check(result.find("status=OK:id=failure") == std::string::npos);
        check(!clipboard.route() && !terminal.hasPendingControl());
        upstream.fail = false;
        upstream.fail_small = false;
      }

      check(budget.liveBytes() == 0);
    }

    void resetBeforeConsent(auto& memory) {
      Terminal terminal{memory, TerminalSize{80, 24, 9, 18}, TerminalPurpose::separate_media};
      auto& clipboard = terminal.clipboardControl();
      const ds::Array<control::ClipboardRoute, 1> routes{{{1, 13}}};

      clipboard.routes(routes, routes[0]);
      terminal.controlPolicy().clipboard_write = control::Access::ask;
      terminal.feed(bytes("\x1b]5522;type=write:id=reset\x1b\\\x1b]5522;type=wdata\x1b\\"));
      const auto task = take(terminal);

      terminal.feed(bytes("\x1b"
                          "c"));
      check(clipboard.cancellation()->ticket == task.ticket);
      check(!clipboard.complete(routes[0], CompleteClipboardDesktop{.ticket = task.ticket, .status = ClipboardDesktopStatus::success, .prepared = true}));
      check(!clipboard.execution());
      check(drain(terminal) == "\x1b]5522;type=write:status=EPERM:id=reset\x1b\\");
    }

    void asynchronousOrder(auto& memory) {
      auto responses = std::make_shared<PtyResponseQueue>();
      Terminal terminal{memory, TerminalSize{80, 24, 9, 18}, TerminalPurpose::separate_media, responses};

      terminal.feed(bytes("\x1b[?1004h"));
      drain(terminal);
      auto filler = std::make_shared<std::vector<Byte>>(1024 * 1024, 'x');

      check(responses->tryPushOwned(*filler, filler));
      auto& clipboard = terminal.clipboardControl();
      const ds::Array<control::ClipboardRoute, 1> routes{{{1, 13}}};

      clipboard.routes(routes, routes[0]);
      terminal.feed(bytes("\x1b]5522;type=read:id=order;dGV4dC9wbGFpbg==\x1b\\"));
      const auto task = take(terminal);
      MemoryClipboard provider;

      provider.contents = {{"text/plain", std::vector<Byte>(1024 * 1024, 'a')}};
      complete(terminal, task, ClipboardConsent::once, provider);
      check(clipboard.hasReply());
      terminal.configureClientFacts({.focused = true});
      check(responses->snapshot().messages == 1);
      terminal.consumeResponses(filler->size());
      const auto result = drain(terminal);

      check(result.starts_with("\x1b]5522;type=read:status=OK:id=order\x1b\\"));
      check(result.ends_with("\x1b]5522;type=read:status=DONE:id=order\x1b\\\x1b[I"));
    }

    std::string ptyUntil(int descriptor, std::string_view suffix, std::string_view marker = {}) {
      std::string result;
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{3};

      while (!result.ends_with(suffix) || !result.contains(marker)) {
        check(std::chrono::steady_clock::now() < deadline);
        pollfd pending{.fd = descriptor, .events = POLLIN, .revents = 0};
        if (::poll(&pending, 1, 10) <= 0) {
          continue;
        }

        ds::Array<char, 4096> output;
        const auto count = ::read(descriptor, output.dataMut(), output.size());

        check(count > 0);
        result.append(output.data(), static_cast<std::size_t>(count));
        check(result.size() <= 8192);
      }

      return result;
    }

    std::string pasteGrant(auto& model, auto& clients, auto& panes, auto& client, auto& pane) {
      termios settings{};

      check(::tcgetattr(pane.body.process->descriptor(), &settings) == 0);
      ::cfmakeraw(&settings);
      check(::tcsetattr(pane.body.process->descriptor(), TCSANOW, &settings) == 0);
      pane.body.terminal.feed(bytes("\x1b[?5522h"), *pane.body.media);
      const ds::Array<std::string_view, 1> available{"text/plain"};

      resources::Clients inputs{clients};

      resources::panes::Paste::run(panes, model.panes, inputs, paced, client.session(), PastePaneClipboard{.request_id = 4242, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .listing_only = true, .text = {}, .available = available});
      check(client.template receive<RequestCompleted>().request_id == 4242);
      const auto listing = ptyUntil(pane.body.process->descriptor(), "\x1b\\", "status=DONE:pw=");
      constexpr std::string_view prefix = "\x1b]5522;type=read:status=OK:pw=";

      check(listing.starts_with(prefix));
      const auto end = listing.find("\x1b\\", prefix.size());

      check(end != std::string::npos && end - prefix.size() == 32);
      return listing.substr(prefix.size(), end - prefix.size());
    }

    void actualRouting(ConcurrentMemory& memory) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Clients inputs{clients};
      resources::Limits limits;
      NativeEventLoop<ConcurrentMemory> native_poller{memory};
      dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/clipboard.sock"}};
      resources::Workspaces workspaces{memory};
      ClientPeer first{memory, model, clients, ClientRole::interactive};
      ClientPeer second{memory, model, clients, ClientRole::interactive};
      const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

      workspaces.open(model, panes, clients, first.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      const auto opened = first.receive<PaneOpened>();
      const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);

      panes.attach(model, second.session(), pane.core.id, {80, 24, 9, 18});
      ConfigurePaneDesktop desktop{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .clipboard = true};

      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, first.session(), desktop);
      desktop.focused = true;
      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, second.session(), desktop);
      pane.body.terminal.feed(bytes("\x1b]5522;type=read:id=route;dGV4dC9wbGFpbg==\x1b\\"), *pane.body.media);
      resources::Clipboard service;

      service.advance(clients, pane, std::chrono::steady_clock::now());
      const auto request = second.receive<ClipboardDesktopRequest>();
      OwnedClipboardTask task{request};

      check(task.ticket.pane_id == pane.core.id && task.ticket.client_generation == second.session().generation);
      CompleteClipboardDesktop completion{.ticket = task.ticket, .status = ClipboardDesktopStatus::denied, .prepared = true};

      check(completedPane(service.complete(model.panes, first.session(), completion)) == nullptr);
      ++completion.ticket.pane_generation;
      check(completedPane(service.complete(model.panes, second.session(), completion)) == nullptr);
      --completion.ticket.pane_generation;
      check(completedPane(service.complete(model.panes, second.session(), completion)) == &pane.core);
      check(drain(pane.body.terminal, *pane.body.media) == "\x1b]5522;type=read:status=EPERM:id=route\x1b\\");
      check(completedPane(service.complete(model.panes, second.session(), completion)) == nullptr);

      const auto descriptor = pane.body.process->descriptor();
      termios attributes{};

      check(::tcgetattr(descriptor, &attributes) == 0);
      ::cfmakeraw(&attributes);
      check(::tcsetattr(descriptor, TCSANOW, &attributes) == 0);
      service.configure(clients, pane);
      const ds::Array<std::string_view, 2> available{"text/plain", "text/html"};
      PastePaneClipboard paste{.request_id = 41, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .listing_only = true, .text = bytes("must-not-be-pasted"), .available = available};

      pane.body.terminal.feed(bytes("\x1b[?5522h"), *pane.body.media);
      resources::panes::Paste::run(panes, model.panes, inputs, paced, second.session(), paste);
      check(second.receive<RequestCompleted>().request_id == paste.request_id);
      const auto event = ptyUntil(descriptor, "\x1b\\", "status=DONE:pw=");

      check(event.starts_with("\x1b]5522;type=read:status=OK:pw="));
      check(event.contains("status=DATA:mime=Lg==:pw="));
      check(event.contains(";dGV4dC9wbGFpbiB0ZXh0L2h0bWwK\x1b\\"));
      check(event.contains("status=DONE:pw=") && !event.contains("must-not-be-pasted"));

      const auto password_start = event.find(":pw=") + std::string_view{":pw="}.size();
      const auto password_end = event.find("\x1b\\", password_start);

      check(password_end != std::string::npos && password_end > password_start);
      const auto password = event.substr(password_start, password_end - password_start);
      MemoryClipboard provider;

      for (unsigned step = 0; step < 3; ++step) {
        const auto id = std::to_string(step);
        const auto request_bytes = "\x1b]5522;type=read:id=" + id + ":name=QXBw:pw=" + password + ";" + (step == 0 ? "Lg==" : "dGV4dC9wbGFpbg==") + "\x1b\\";

        pane.body.terminal.feed(bytes(request_bytes), *pane.body.media);
        service.advance(clients, pane, std::chrono::steady_clock::now());
        const OwnedClipboardTask read_task{second.receive<ClipboardDesktopRequest>()};

        check(read_task.prompt == (step == 2) && read_task.listing == (step == 0));
        check(completedPane(service.complete(model.panes, second.session(), CompleteClipboardDesktop{.ticket = read_task.ticket, .status = step == 2 ? ClipboardDesktopStatus::denied : ClipboardDesktopStatus::success, .prepared = true})) == &pane.core);
        if (step != 2) {
          service.advance(clients, pane, std::chrono::steady_clock::now());
          check(second.receive<ClipboardDesktopExecute>().ticket == read_task.ticket);
          finishDesktop(model.panes, second, pane, read_task, executeClipboard(read_task, ClipboardConsent::once, provider));
        }

        panes.flushInput(pane);
        const auto suffix = step == 2 ? std::string{"status=EPERM:id=2\x1b\\"} : "status=DONE:id=" + id + "\x1b\\";
        const auto response = ptyUntil(descriptor, suffix);

        if (step == 2) {
          check(response == "\x1b]5522;type=read:status=EPERM:id=2\x1b\\");
        } else {
          const auto expected_data = step == 0 ? "mime=Lg==;dGV4dC9wbGFpbiB0ZXh0L2h0bWwK" : "mime=dGV4dC9wbGFpbg==;aGVsbG8=";
          const auto expected = "\x1b]5522;type=read:status=OK:id=" + id + "\x1b\\\x1b]5522;type=read:status=DATA:id=" + id + ":" + expected_data + "\x1b\\\x1b]5522;type=read:status=DONE:id=" + id + "\x1b\\";

          check(response == expected);
        }
      }

      check(provider.reads == 2 && provider.writes == 0);

      pane.body.terminal.feed(bytes("\x1b[?5522l"), *pane.body.media);
      ++paste.request_id;
      resources::panes::Paste::run(panes, model.panes, inputs, paced, second.session(), paste);
      check(second.receive<RequestCompleted>().request_id == paste.request_id);
      check(pane.body.input.empty() && pane.body.terminal.responses().empty());
      pane.body.terminal.feed(bytes("\x1b[?5522h\x1b[?2004h"), *pane.body.media);
      ++paste.request_id;
      paste.listing_only = false;
      paste.text = {};
      resources::panes::Paste::run(panes, model.panes, inputs, paced, second.session(), paste);
      check(second.receive<RequestCompleted>().request_id == paste.request_id);
      ++paste.request_id;
      paste.text = bytes("ordinary text");
      resources::panes::Paste::run(panes, model.panes, inputs, paced, second.session(), paste);
      check(second.receive<RequestCompleted>().request_id == paste.request_id);
      check(ptyUntil(descriptor, "\x1b[201~") == "\x1b[200~ordinary text\x1b[201~");
      // A terminator in the clipboard cannot close the frame and run its tail.
      ++paste.request_id;
      paste.text = bytes("safe\x1b[201~touch pwned\r");
      resources::panes::Paste::run(panes, model.panes, inputs, paced, second.session(), paste);
      check(second.receive<RequestCompleted>().request_id == paste.request_id);
      check(ptyUntil(descriptor, "\x1b[201~") == "\x1b[200~safe [201~touch pwned\r\x1b[201~");
      panes.remove(model, clients, pane.core.id);
    }

    void closeBeforeExecution(ConcurrentMemory& memory) {
      RuntimeModel model{memory};
      Clients clients{memory};
      resources::Clients inputs{clients};
      resources::Limits limits;
      NativeEventLoop<ConcurrentMemory> native_poller{memory};
      dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
      resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/clipboard-close.sock"}};
      resources::Workspaces workspaces{memory};
      ClientPeer client{memory, model, clients, ClientRole::interactive};
      const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

      workspaces.open(model, panes, clients, client.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      const auto pane = telar::runtime::requireTerminal(model.panes, client.receive<PaneOpened>().pane_id);
      ConfigurePaneDesktop desktop{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .clipboard = true};

      resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
      pane.body.terminal.feed(bytes("\x1b]5522;type=write:id=close\x1b\\\x1b]5522;type=wdata\x1b\\"), *pane.body.media);
      resources::Clipboard service;

      service.advance(clients, pane, std::chrono::steady_clock::now());
      const OwnedClipboardTask task{client.receive<ClipboardDesktopRequest>()};
      const CompleteClipboardDesktop prepared{.ticket = task.ticket, .status = ClipboardDesktopStatus::success, .prepared = true};

      check(completedPane(service.complete(model.panes, client.session(), prepared)) == &pane.core);
      workspaces.closePane(model, client.session(), ClosePane{.request_id = 2, .pane_id = pane.core.id});
      check(pane.core.close_requested && !pane.core.output_closed);
      service.advance(clients, pane, std::chrono::steady_clock::now());
      service.advance(clients, pane, std::chrono::steady_clock::now());
      const auto response = client.receiveAny<ClipboardDesktopExecute, CancelClipboardDesktop>();
      MemoryClipboard provider;

      if (const auto* execution = std::get_if<ClipboardDesktopExecute>(&response)) {
        check(execution->ticket == task.ticket);
        executeClipboard(task, ClipboardConsent::once, provider);
        std::fprintf(stderr, "Clipboard provider effects after accepted close: reads=%u writes=%u\n", provider.reads, provider.writes);
      }

      check(provider.inspections == 0 && provider.reads == 0 && provider.writes == 0);
      check(std::get<CancelClipboardDesktop>(response).ticket == task.ticket);
      check(drain(pane.body.terminal, *pane.body.media) == "\x1b]5522;type=write:status=EPERM:id=close\x1b\\");
      check(completedPane(service.complete(model.panes, client.session(), prepared)) == nullptr);
      panes.remove(model, clients, pane.core.id);
    }

    void resetPendingOperations(ConcurrentMemory& memory) {
      enum class Stage {
        requested,
        prepared,
        committed,
      };

      constexpr ds::Array<std::string_view, 3> transitions{"\x1b"
                                                           "c",
          "\x1b[!p",
          "\x1b[?1049h\x1b[?1049l"};

      for (const auto transition : transitions) {
        for (const auto stage : {Stage::requested, Stage::prepared, Stage::committed}) {
          RuntimeModel model{memory};
          Clients clients{memory};
          resources::Clients inputs{clients};
          resources::Limits limits;
          NativeEventLoop<ConcurrentMemory> native_poller{memory};
          dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
          resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/clipboard-reset.sock"}};
          resources::Workspaces workspaces{memory};
          ClientPeer client{memory, model, clients, ClientRole::interactive};
          const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

          workspaces.open(model, panes, clients, client.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
          const auto pane = telar::runtime::requireTerminal(model.panes, client.receive<PaneOpened>().pane_id);

          resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), ConfigurePaneDesktop{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .clipboard = true});
          resources::Clipboard service;
          const auto password = pasteGrant(model, clients, panes, client, pane);

          pane.body.terminal.feed(bytes("\x1b]5522;type=write:id=reset\x1b\\\x1b]5522;type=wdata\x1b\\"), *pane.body.media);
          service.advance(clients, pane, std::chrono::steady_clock::now());
          const OwnedClipboardTask task{client.receive<ClipboardDesktopRequest>()};
          const CompleteClipboardDesktop prepared{.ticket = task.ticket, .status = ClipboardDesktopStatus::success, .prepared = true};
          MemoryClipboard provider;
          ds::Option<ClipboardResult> result;

          if (stage != Stage::requested) {
            check(completedPane(service.complete(model.panes, client.session(), prepared)) == &pane.core);
          }

          if (stage == Stage::committed) {
            service.advance(clients, pane, std::chrono::steady_clock::now());
            check(client.receive<ClipboardDesktopExecute>().ticket == task.ticket);
            result = executeClipboard(task, ClipboardConsent::once, provider);
            check(provider.writes == 1);
          }

          pane.body.terminal.feed(bytes(transition), *pane.body.media);
          const bool full_reset = transition == transitions.front();

          service.advance(clients, pane, std::chrono::steady_clock::now());
          if (full_reset) {
            check(client.receive<CancelClipboardDesktop>().ticket == task.ticket);
            check(!pane.body.terminal.clipboardControl().route() && !pane.body.terminal.clipboardControl().execution());
            check(completedPane(service.complete(model.panes, client.session(), prepared)) == nullptr);
            check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = task.ticket, .status = ClipboardDesktopStatus::success})) == nullptr);
            check(drain(pane.body.terminal, *pane.body.media) == "\x1b]5522;type=write:status=EPERM:id=reset\x1b\\");
          } else {
            if (stage == Stage::requested) {
              check(completedPane(service.complete(model.panes, client.session(), prepared)) == &pane.core);
              service.advance(clients, pane, std::chrono::steady_clock::now());
            }

            if (stage != Stage::committed) {
              check(client.receive<ClipboardDesktopExecute>().ticket == task.ticket);
              result = executeClipboard(task, ClipboardConsent::once, provider);
            }

            finishDesktop(model.panes, client, pane, task, *result);
            check(drain(pane.body.terminal, *pane.body.media) == "\x1b]5522;type=write:status=DONE:id=reset\x1b\\");
          }

          const unsigned expected_writes = full_reset && stage != Stage::committed ? 0 : 1;

          check(provider.writes == expected_writes && provider.inspections == expected_writes && provider.reads == 0);
          check(!pane.body.terminal.hasPendingControl());
          pane.body.terminal.feed(bytes("\x1b]5522;type=read:id=otp:name=QXBw:pw=" + password + ";dGV4dC9wbGFpbg==\x1b\\"), *pane.body.media);
          service.advance(clients, pane, std::chrono::steady_clock::now());
          const OwnedClipboardTask otp{client.receive<ClipboardDesktopRequest>()};

          check(otp.prompt == full_reset);
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = otp.ticket, .status = full_reset ? ClipboardDesktopStatus::denied : ClipboardDesktopStatus::success, .prepared = true})) == &pane.core);
          if (!full_reset) {
            service.advance(clients, pane, std::chrono::steady_clock::now());
            check(client.receive<ClipboardDesktopExecute>().ticket == otp.ticket);
            finishDesktop(model.panes, client, pane, otp, executeClipboard(otp, ClipboardConsent::once, provider));
          }

          check(drain(pane.body.terminal, *pane.body.media) == (full_reset ? "\x1b]5522;type=read:status=EPERM:id=otp\x1b\\" : "\x1b]5522;type=read:status=OK:id=otp\x1b\\\x1b]5522;type=read:status=DONE:id=otp\x1b\\"));
          check(provider.reads == (full_reset ? 0u : 1u));
          if (stage == Stage::requested) {
            pane.body.terminal.controlPolicy().clipboard_write = control::Access::ask;
            constexpr std::string_view grant_request = "\x1b]5522;type=write:id=grant:name=QXBw:pw=cHc=\x1b\\\x1b]5522;type=wdata\x1b\\";

            pane.body.terminal.feed(bytes(grant_request), *pane.body.media);
            service.advance(clients, pane, std::chrono::steady_clock::now());
            const OwnedClipboardTask grant{client.receive<ClipboardDesktopRequest>()};

            check(grant.prompt && grant.rememberable);
            check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = grant.ticket, .status = ClipboardDesktopStatus::success, .remember = true, .prepared = true})) == &pane.core);
            service.advance(clients, pane, std::chrono::steady_clock::now());
            check(client.receive<ClipboardDesktopExecute>().ticket == grant.ticket);
            finishDesktop(model.panes, client, pane, grant, executeClipboard(grant, ClipboardConsent::session, provider));
            check(drain(pane.body.terminal, *pane.body.media) == "\x1b]5522;type=write:status=DONE:id=grant\x1b\\");
            pane.body.terminal.feed(bytes(transition), *pane.body.media);
            pane.body.terminal.feed(bytes(grant_request), *pane.body.media);
            service.advance(clients, pane, std::chrono::steady_clock::now());
            const OwnedClipboardTask repeated{client.receive<ClipboardDesktopRequest>()};

            check(repeated.prompt == full_reset);
            check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = repeated.ticket, .status = full_reset ? ClipboardDesktopStatus::denied : ClipboardDesktopStatus::success, .prepared = true})) == &pane.core);
            if (!full_reset) {
              service.advance(clients, pane, std::chrono::steady_clock::now());
              check(client.receive<ClipboardDesktopExecute>().ticket == repeated.ticket);
              finishDesktop(model.panes, client, pane, repeated, executeClipboard(repeated, ClipboardConsent::once, provider));
            }

            check(drain(pane.body.terminal, *pane.body.media) == (full_reset ? "\x1b]5522;type=write:status=EPERM:id=grant\x1b\\" : "\x1b]5522;type=write:status=DONE:id=grant\x1b\\"));
            check(provider.writes == expected_writes + 1 + static_cast<unsigned>(!full_reset));
          }

          panes.remove(model, clients, pane.core.id);
        }
      }
    }

    void doubleQueuePressure(ConcurrentMemory& memory) {
      enum class Cancellation {
        expired,
        closing,
        unannounced,
      };

      for (const auto cancellation : {Cancellation::expired, Cancellation::closing, Cancellation::unannounced}) {
        RuntimeModel model{memory};
        Clients clients{memory};
        resources::Clients inputs{clients};
        resources::Limits limits;
        NativeEventLoop<ConcurrentMemory> native_poller{memory};
        dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
        resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/clipboard-pressure.sock"}};
        resources::Workspaces workspaces{memory};
        ClientPeer client{memory, model, clients, ClientRole::interactive};
        const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

        workspaces.open(model, panes, clients, client.session().id, OpenPane{.request_id = 1, .size = {80, 24, 9, 18}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
        const auto pane = telar::runtime::requireTerminal(model.panes, client.receive<PaneOpened>().pane_id);

        resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), ConfigurePaneDesktop{.pane_id = pane.core.id, .pane_generation = pane.core.generation, .visible = true, .clipboard = true});
        pane.body.terminal.feed(bytes("\x1b]5522;type=write:id=pressure\x1b\\\x1b]5522;type=wdata\x1b\\"), *pane.body.media);
        resources::Clipboard service;
        auto& clipboard = pane.body.terminal.clipboardControl();
        ds::Option<OwnedClipboardTask> task;

        if (cancellation != Cancellation::unannounced) {
          service.advance(clients, pane, std::chrono::steady_clock::now());
          task.emplace(client.receive<ClipboardDesktopRequest>());
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = task->ticket, .status = ClipboardDesktopStatus::success, .prepared = true})) == &pane.core);
          check(clipboard.execution().hasValue());
        }

        constexpr auto client_capacity = OutgoingFrames<ConcurrentMemory>::response_capacity;

        for (std::size_t index = 0; index < client_capacity; ++index) {
          client.session().connection.send(RequestCompleted{.request_id = 900 + index});
        }

        for (std::size_t index = 0; index < PtyResponseQueue::message_capacity; ++index) {
          check(pane.body.pty_responses->tryPush(bytes("N")));
        }

        MemoryClipboard provider;

        service.advance(clients, pane, std::chrono::steady_clock::now());
        if (task) {
          check(clipboard.execution().hasValue());
        }

        if (cancellation == Cancellation::closing) {
          workspaces.closePane(model, client.session(), ClosePane{.request_id = 2, .pane_id = pane.core.id});
          service.advance(clients, pane, std::chrono::steady_clock::now());
        } else {
          service.advance(clients, pane, std::chrono::steady_clock::now() + std::chrono::seconds{31});
        }

        service.advance(clients, pane, std::chrono::steady_clock::now());
        check(!clipboard.execution() && !clipboard.route() && clipboard.hasReply());
        check(clipboard.cancellation().hasValue() == task.hasValue());
        check(!client.session().connection.flags().closing && client.session().connection.responseDepth() == client_capacity);
        check(client.session().connection.droppedResponses() == 0);
        check(pane.body.pty_responses->snapshot().messages == PtyResponseQueue::message_capacity && pane.body.pty_responses->snapshot().dropped == 0);
        check(provider.inspections == 0 && provider.reads == 0 && provider.writes == 0);

        for (std::size_t index = 0; index < client_capacity; ++index) {
          check(client.receive<RequestCompleted>().request_id == 900 + index);
        }

        service.advance(clients, pane, std::chrono::steady_clock::now());
        service.advance(clients, pane, std::chrono::steady_clock::now());
        check(client.session().connection.responseDepth() == (task ? 1 : 0));
        if (task) {
          check(client.receive<CancelClipboardDesktop>().ticket == task->ticket);
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = task->ticket, .status = ClipboardDesktopStatus::success, .prepared = true})) == nullptr);
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = task->ticket, .status = ClipboardDesktopStatus::success})) == nullptr);
        }

        check(drain(pane.body.terminal, *pane.body.media) == std::string(PtyResponseQueue::message_capacity, 'N') + "\x1b]5522;type=write:status=EPERM:id=pressure\x1b\\");
        check(!clipboard.hasReply() && !clipboard.cancellation());
        if (cancellation != Cancellation::closing) {
          pane.body.terminal.feed(bytes("\x1b]5522;type=write:id=again\x1b\\\x1b]5522;type=wdata\x1b\\"), *pane.body.media);
          service.advance(clients, pane, std::chrono::steady_clock::now());
          const OwnedClipboardTask next{client.receive<ClipboardDesktopRequest>()};

          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = next.ticket, .status = ClipboardDesktopStatus::success, .prepared = true})) == &pane.core);
          service.advance(clients, pane, std::chrono::steady_clock::now());
          check(client.receive<ClipboardDesktopExecute>().ticket == next.ticket);
          const auto result = executeClipboard(next, ClipboardConsent::once, provider);

          check(provider.writes == 1);
          const CompleteClipboardDesktop completed{.ticket = next.ticket, .status = result.status};

          check(completedPane(service.complete(model.panes, client.session(), completed)) == &pane.core);
          check(drain(pane.body.terminal, *pane.body.media) == "\x1b]5522;type=write:status=DONE:id=again\x1b\\");
          check(completedPane(service.complete(model.panes, client.session(), completed)) == nullptr && provider.writes == 1);
        }

        panes.remove(model, clients, pane.core.id);
      }
    }

    void revokedCapabilitiesAndReuse(ConcurrentMemory& memory) {
      enum class Change {
        hidden,
        clipboard_disabled,
        control_only,
        pane_reused,
      };

      enum class Stage {
        requested,
        prepared,
        committed,
      };

      for (const auto change : {Change::hidden, Change::clipboard_disabled, Change::control_only, Change::pane_reused}) {
        for (const auto stage : {Stage::requested, Stage::prepared, Stage::committed}) {
          RuntimeModel model{memory};
          Clients clients{memory};
          resources::Clients inputs{clients};
          resources::Limits limits;
          NativeEventLoop<ConcurrentMemory> native_poller{memory};
          dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
          resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/clipboard-capability.sock"}};
          resources::Workspaces workspaces{memory};
          ClientPeer client{memory, model, clients, ClientRole::interactive};
          const ds::Array<std::string_view, 1> arguments{"/bin/cat"};
          const Launch launch{.cwd = "/tmp", .arguments = arguments};
          constexpr TerminalSize size{80, 24, 9, 18};

          workspaces.open(model, panes, clients, client.session().id, OpenPane{.request_id = 1, .size = size, .launch = launch});
          ds::Option<PaneRef<TerminalBody>> pane{telar::runtime::requireTerminal(model.panes, client.receive<PaneOpened>().pane_id)};
          termios settings{};

          check(::tcgetattr(pane->body.process->descriptor(), &settings) == 0);
          ::cfmakeraw(&settings);
          check(::tcsetattr(pane->body.process->descriptor(), TCSANOW, &settings) == 0);
          ConfigurePaneDesktop desktop{.pane_id = pane->core.id, .pane_generation = pane->core.generation, .visible = true, .clipboard = true};

          resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
          resources::Clipboard service;
          const auto password = pasteGrant(model, clients, panes, client, *pane);

          pane->body.terminal.feed(bytes("\x1b]5522;type=write:id=old\x1b\\\x1b]5522;type=wdata\x1b\\"), *pane->body.media);
          service.advance(clients, *pane, std::chrono::steady_clock::now());
          const OwnedClipboardTask old{client.receive<ClipboardDesktopRequest>()};
          const CompleteClipboardDesktop prepared{.ticket = old.ticket, .status = ClipboardDesktopStatus::success, .prepared = true};
          MemoryClipboard provider;

          if (stage != Stage::requested) {
            check(completedPane(service.complete(model.panes, client.session(), prepared)) == &pane->core);
          }

          if (stage == Stage::committed) {
            service.advance(clients, *pane, std::chrono::steady_clock::now());
            check(client.receive<ClipboardDesktopExecute>().ticket == old.ticket);
            check(executeClipboard(old, ClipboardConsent::once, provider).status == ClipboardDesktopStatus::success);
          }

          const auto previous_writes = provider.writes;

          if (change == Change::pane_reused) {
            const auto identity = pane->core.id;
            const auto location = pane->core.location;

            panes.remove(model, clients, identity);
            Command command{memory, launch};

            pane.emplace(panes.launch(model, {.location = location, .size = size}, command, identity));
            check(pane->core.id == old.ticket.pane_id && pane->core.generation != old.ticket.pane_generation);
            panes.attach(model, client.session(), pane->core.id, size);
            bool rejected = false;

            try {
              resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
            } catch (const RequestError&) {
              rejected = true;
            }

            check(rejected);
          } else if (change == Change::control_only) {
            client.session().role = ClientRole::control;
          } else {
            desktop.visible = change != Change::hidden;
            desktop.clipboard = change != Change::clipboard_disabled;
            resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
          }

          check(completedPane(service.complete(model.panes, client.session(), prepared)) == nullptr);
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = old.ticket, .status = ClipboardDesktopStatus::success})) == nullptr);
          service.advance(clients, *pane, std::chrono::steady_clock::now());
          service.advance(clients, *pane, std::chrono::steady_clock::now());
          if (change != Change::pane_reused) {
            check(client.receive<CancelClipboardDesktop>().ticket == old.ticket);
            panes.flushInput(*pane);
            check(ptyUntil(pane->body.process->descriptor(), "status=EPERM:id=old\x1b\\") == "\x1b]5522;type=write:status=EPERM:id=old\x1b\\");
          } else {
            check(drain(pane->body.terminal, *pane->body.media).empty());
          }

          check(provider.writes == previous_writes && previous_writes == (stage == Stage::committed ? 1u : 0u));
          client.session().role = ClientRole::interactive;
          desktop.pane_generation = pane->core.generation;
          desktop.visible = true;
          desktop.clipboard = true;
          resources::panes::ConfigureTerminal::run(panes, model.panes, model.workspaces, resources::Clients{clients}, client.session(), desktop);
          service.configure(clients, *pane);
          pane->body.terminal.feed(bytes("\x1b]5522;type=read:id=otp:name=QXBw:pw=" + password + ";dGV4dC9wbGFpbg==\x1b\\"), *pane->body.media);
          service.advance(clients, *pane, std::chrono::steady_clock::now());
          const OwnedClipboardTask otp{client.receive<ClipboardDesktopRequest>()};

          check(otp.prompt);
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = otp.ticket, .status = ClipboardDesktopStatus::denied, .prepared = true})) == &pane->core);
          check(drain(pane->body.terminal, *pane->body.media) == "\x1b]5522;type=read:status=EPERM:id=otp\x1b\\");
          check(provider.writes == previous_writes && provider.reads == 0);
          pane->body.terminal.feed(bytes("\x1b]5522;type=write:id=fresh\x1b\\\x1b]5522;type=wdata\x1b\\"), *pane->body.media);
          service.advance(clients, *pane, std::chrono::steady_clock::now());
          const OwnedClipboardTask fresh{client.receive<ClipboardDesktopRequest>()};

          check(fresh.ticket.nonce != old.ticket.nonce);
          check(completedPane(service.complete(model.panes, client.session(), prepared)) == nullptr);
          check(completedPane(service.complete(model.panes, client.session(), CompleteClipboardDesktop{.ticket = fresh.ticket, .status = ClipboardDesktopStatus::success, .prepared = true})) == &pane->core);
          service.advance(clients, *pane, std::chrono::steady_clock::now());
          check(client.receive<ClipboardDesktopExecute>().ticket == fresh.ticket);
          finishDesktop(model.panes, client, *pane, fresh, executeClipboard(fresh, ClipboardConsent::once, provider));
          check(provider.writes == previous_writes + 1 && provider.reads == 0);
          check(drain(pane->body.terminal, *pane->body.media) == "\x1b]5522;type=write:status=DONE:id=fresh\x1b\\");
          panes.remove(model, clients, pane->core.id);
        }
      }
    }

    void deferredAllocationFailure() {
      FailingAllocator upstream;
      BudgetAllocator budget{upstream, 64 * 1024 * 1024};
      SynchronizedAllocator synchronized{budget};
      MemoryAdapter adapter{synchronized};
      ConcurrentMemory& memory = adapter;

      {
        RuntimeModel model{memory};
        Clients clients{memory};
        resources::Clients inputs{clients};
        resources::Limits limits;
        NativeEventLoop<ConcurrentMemory> native_poller{memory};
        dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
        resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/unused/control-failure.sock"}};
        const ds::Array<std::string_view, 1> arguments{"/bin/cat"};
        const Launch launch{.cwd = "/tmp", .arguments = arguments};
        const TabLocation location{.workspace = {.id = 7}, .tab_id = 1};
        const auto failed = panes.launch(model, {.location = location, .size = {80, 24, 9, 18}}, launch);
        const auto healthy = panes.launch(model, {.location = location, .size = {80, 24, 9, 18}}, launch);
        const auto failed_id = failed.core.id;
        const auto healthy_id = healthy.core.id;
        std::string input;

        for (unsigned index = 0; index < 65; ++index) {
          input.append("\x1b[5n");
        }

        input.append("\x1bP+q");
        input.append(4096, 'A');
        input.append("\x1b\\");
        failed.body.terminal.feed(bytes(input), *failed.body.media);
        check(failed.body.terminal.hasPendingControl());
        upstream.fail = true;
        panes.flushInput(failed);
        check(failed.core.output_closed && failed.core.close_requested);
        check(!failed.body.terminal.hasPendingControl() && failed.body.pty_responses->empty());
        upstream.fail = false;
        healthy.body.terminal.feed(bytes("\x1b[5n"), *healthy.body.media);
        check(drain(healthy.body.terminal, *healthy.body.media) == "\x1b[0n");
        check(!healthy.core.output_closed);
        panes.remove(model, clients, failed_id);
        panes.remove(model, clients, healthy_id);
      }

      check(budget.liveBytes() == 0);
    }
  }

  // Each case owns the budget its calls share and leaves nothing allocated there.
  template <auto body>
  void budgeted() {
    SystemAllocator system;
    BudgetAllocator budget{system, 64 * 1024 * 1024};
    SynchronizedAllocator synchronized{budget};
    MemoryAdapter adapter{synchronized};
    ConcurrentMemory& memory = adapter;

    body(memory);
    check(budget.liveBytes() == 0);
  }

  template <auto body>
  void unbudgeted() {
    telar::testing::TestMemory memory;

    body(memory);
  }

  const telar::testing::Case case_protocol_and_permissions{
      "control_clipboard.protocol_and_permissions",
      budgeted<[](auto& memory) {
        protocolAndPermissions(memory);
      }>,
  };
  const telar::testing::Case case_traditional_encoding{
      "control_clipboard.traditional_encoding",
      budgeted<[](auto& memory) {
        traditionalEncoding(memory);
      }>,
  };
  const telar::testing::Case case_lifetime_and_pressure{
      "control_clipboard.lifetime_and_pressure",
      budgeted<[](auto& memory) {
        lifetimeAndPressure(memory);
      }>,
  };
  const telar::testing::Case case_reset_before_consent{
      "control_clipboard.reset_before_consent",
      budgeted<[](auto& memory) {
        resetBeforeConsent(memory);
      }>,
  };
  const telar::testing::Case case_asynchronous_order{
      "control_clipboard.asynchronous_order",
      budgeted<[](auto& memory) {
        asynchronousOrder(memory);
      }>,
  };
  const telar::testing::Case case_encoding_failure{
      "control_clipboard.encoding_failure",
      [] {
        encodingFailure(false);
      },
  };
  const telar::testing::Case case_encoding_failure_retained_paste{
      "control_clipboard.encoding_failure_retained_paste",
      [] {
        encodingFailure(true);
      },
  };
  const telar::testing::Case case_encoding_failure_owner{
      "control_clipboard.encoding_failure_owner",
      [] {
        encodingFailure(false, true);
      },
  };
  const telar::testing::Case case_encoding_failure_retained_paste_owner{
      "control_clipboard.encoding_failure_retained_paste_owner",
      [] {
        encodingFailure(true, true);
      },
  };
  const telar::testing::Case case_actual_routing{
      "control_clipboard.actual_routing",
      unbudgeted<[](auto& memory) {
        actualRouting(memory);
      }>,
  };
  const telar::testing::Case case_close_before_execution{
      "control_clipboard.close_before_execution",
      unbudgeted<[](auto& memory) {
        closeBeforeExecution(memory);
      }>,
  };
  const telar::testing::Case case_reset_pending_operations{
      "control_clipboard.reset_pending_operations",
      unbudgeted<[](auto& memory) {
        resetPendingOperations(memory);
      }>,
  };
  const telar::testing::Case case_double_queue_pressure{
      "control_clipboard.double_queue_pressure",
      unbudgeted<[](auto& memory) {
        doubleQueuePressure(memory);
      }>,
  };
  const telar::testing::Case case_revoked_capabilities_and_reuse{
      "control_clipboard.revoked_capabilities_and_reuse",
      unbudgeted<[](auto& memory) {
        revokedCapabilitiesAndReuse(memory);
      }>,
  };
  const telar::testing::Case case_deferred_allocation_failure{"control_clipboard.deferred_allocation_failure", deferredAllocationFailure};

}
