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
#include <sys/stat.h>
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
#include <pthread.h>
#include <termios.h>

import std;
import telar.runtime.dispatch.entry_table;
import telar.runtime.dispatch;
import telar.runtime.resources.workspaces;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.config.runtime;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.runtime.server.tests.client_peer;
import telar.runtime.resources.agents;
import telar.runtime.resources.agents.deferred_reports;
import telar.runtime.resources.panes.descents;
import telar.wire.agents;
import telar.wire.layout;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.wire.worktrees;
import telar.testing;
import telar.testing.test_memory;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.host.process_probe;
import telar.runtime.terminal.text_reader;
import telar.runtime.agent_observation.screen_inference;
import telar.runtime.agent_observation.description_generator;
import telar.runtime.agent_observation.snapshot;
import telar.runtime.state.memory.slot_store;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.base.ds;
import telar.runtime.resources.limits;
import telar.runtime.resources.worktrees.add;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  struct TestProcessInspector {
    AgentProvider active = AgentProvider::claude;
    ProcessIdentity current{71, 1, 10, 0};
    bool descendant = true;
    mutable unsigned descent_checks = 0;

    ProcessLineage lineage(const ProcessIdentity&, pid_t root) const noexcept {
      ++descent_checks;
      return {.processes = {root}, .count = 1, .descends = descendant};
    }
  };

  template <typename Verification>
  void verifyAndWait(Verification& verification, RuntimeModel& model, Clients& clients, ClientPeer& reporter, const VerifyPaneDescent& request) {
    verification.verify(model.panes, reporter.session(), request);
    verification.schedule(clients);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};

    while (reporter.session().pending_descent) {
      verification.collect(clients, model.panes);
      check(std::chrono::steady_clock::now() < deadline);
      std::this_thread::yield();
    }
  }

  void feedAgent(Terminal& terminal, std::string_view text, auto&... media) {
    terminal.feed({reinterpret_cast<const Byte*>(text.data()), text.size()}, media...);
    terminal.refresh();
  }

  void testScreenEvidence(ConcurrentMemory& memory) {
    Terminal terminal{memory, TerminalSize{80, 24, 8, 16}};

    feedAgent(terminal, "\x1b]0;◐ Working\x1b\\\x1b[22;1H❯ ");
    check(AgentScreenReader{terminal}.observe(AgentProvider::claude).status == AgentStatus::working);
    feedAgent(terminal, "\x1b]0;✳ Idle\x1b\\");
    check(AgentScreenReader{terminal}.observe(AgentProvider::claude).status == AgentStatus::ready);
    feedAgent(terminal, "\x1b[22;1H❯ restored prompt");
    check(AgentScreenReader{terminal}.observe(AgentProvider::claude).restored_draft);
    feedAgent(terminal, "\x1b[22;1H\x1b[2K❯ \x1b[2mplaceholder\x1b[0m\x1b[22;3H");
    check(!AgentScreenReader{terminal}.observe(AgentProvider::claude).restored_draft);
    feedAgent(terminal, "\x1b[2J\x1b[20;1HWorking (12s)\x1b[22;1H› ");
    check(AgentScreenReader{terminal}.observe(AgentProvider::codex).status == AgentStatus::working);
    feedAgent(terminal, "\x1b[20;1H\x1b[2K\x1b[22;3H");
    check(AgentScreenReader{terminal}.observe(AgentProvider::codex).status == AgentStatus::ready);
    feedAgent(terminal, "\x1b[2J\x1b[22;1H→ Add a follow-up");
    check(AgentScreenReader{terminal}.observe(AgentProvider::cursor).status == AgentStatus::ready);
    feedAgent(terminal, "\x1b[20;1H⠞ Working");
    check(AgentScreenReader{terminal}.observe(AgentProvider::cursor).status == AgentStatus::working);

    feedAgent(terminal, "\x1b[2J\x1b[?25l\x1b]0;✳ Idle\x1b\\\x1b[20;1H❯ \x1b[7m \x1b[0m\x1b[22;1H❯ restored draft");
    const auto software_cursor = AgentScreenReader{terminal}.observe(AgentProvider::claude);

    check(software_cursor.status == AgentStatus::ready && software_cursor.restored_draft);

    feedAgent(terminal, "\x1b[2J\x1b[?25h\x1b[20;1HWorking (12s)\x1b[22;1H› Ask Codex to do anything\x1b[22;3H");
    const AgentManifests no_manifests;

    check(!AgentScreenReader{terminal, no_manifests}.observe(AgentProvider::codex).status);

    feedAgent(terminal, "\x1b[2J\x1b[1;1H❯        \x1b[1;9H");
    check(!AgentScreenReader{terminal}.observe(AgentProvider::claude).status);
    feedAgent(terminal, "\x1b[1;8H");
    check(AgentScreenReader{terminal}.observe(AgentProvider::claude).status == AgentStatus::ready);
    feedAgent(terminal, "\x1b[1;1H");
    check(AgentScreenReader{terminal}.observe(AgentProvider::claude).status == AgentStatus::ready);

    Terminal wide{memory, TerminalSize{1030, 6, 8, 16}};

    feedAgent(wide, "\x1b[1;1HWorking (1s)\x1b[3;1025H─\x1b[5;1H› ");
    check(AgentScreenReader{wide}.observe(AgentProvider::codex).status == AgentStatus::ready);
  }

  void testReportsAndIdentity(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/unused-agent-test.sock"}};
    resources::Workspaces workspaces{memory};
    ClientLayouts layouts{memory};
    resources::panes::Terminals<decltype(panes)> terminals{panes, model.panes};
    TestProcessInspector inspector;
    resources::Agents agents{memory};
    resources::panes::Descents<decltype(inspector)> verification{inspector};
    ClientPeer reporter{memory, model, clients, ClientRole::control};
    const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

    workspaces.open(model, panes, clients, reporter.session().id, OpenPane{.request_id = 1, .size = {80, 24, 8, 16}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
    const auto opened = reporter.receive<PaneOpened>();
    const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);

    reporter.session().peer_identity = inspector.current;
    inspector.descendant = false;
    verifyAndWait(verification, model, clients, reporter, VerifyPaneDescent{2, pane.core.id, pane.core.generation});
    check(reporter.receive<RequestFailed>().code == FailureCode::foreign_process);
    inspector.descendant = true;
    verifyAndWait(verification, model, clients, reporter, VerifyPaneDescent{2, pane.core.id, pane.core.generation});
    check(reporter.receive<RequestCompleted>().request_id == 2);
    agents.report(model.panes, reporter.session(), ReportAgent{.request_id = 3, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .provider = AgentProvider::claude, .state = AgentReportState::working, .session = "session-one"});
    reporter.receive<RequestCompleted>();
    const auto now = std::chrono::steady_clock::now();

    agents.observeProcess(pane.core, inspector.current, inspector.active);
    agents.refresh(terminals, clients, layouts, now);
    agents.query(model, reporter.session());
    auto snapshot = reporter.receive<AgentSnapshot>();

    check(snapshot.entries.size() == 1 && snapshot.entries[0].status == AgentStatus::working);
    ReportAgent file_report{.request_id = 30, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .provider = AgentProvider::claude, .state = AgentReportState::working, .session = "session-one", .session_file = "/tmp/first-transcript"};

    agents.report(model.panes, reporter.session(), file_report);
    reporter.receive<RequestCompleted>();
    const auto first_probe = agents.nextSessionFile(now);

    check(first_probe.hasValue());
    file_report.session_file = "/tmp/second-transcript";
    agents.report(model.panes, reporter.session(), file_report);
    reporter.receive<RequestCompleted>();
    SessionFileResult obsolete{.request = *first_probe, .offset = 10, .title = FixedText<96>{}};

    obsolete.title.getMut().assign("Obsolete title");
    agents.completeSessionFile(obsolete, now);
    check(agents.find(pane.core.id, pane.core.generation)->title.view().empty());
    const auto second_probe = agents.nextSessionFile(now);

    check(second_probe && second_probe->watch.path.view() == file_report.session_file);
    auto completed = obsolete;

    completed.request = *second_probe;
    completed.title.getMut().assign("Current title");
    agents.completeSessionFile(completed, now);
    check(agents.find(pane.core.id, pane.core.generation)->title.view() == "Current title");
    check(!agents.nextSessionFile(now + std::chrono::milliseconds{999}));
    check(agents.nextSessionFile(now + std::chrono::seconds{1}).hasValue());
    completed.request.generation += 1;
    completed.title.getMut().assign("Wrong generation");
    agents.completeSessionFile(completed, now);
    check(agents.find(pane.core.id, pane.core.generation)->title.view() == "Current title");
    agents.reportTitle(model.panes, reporter.session(), ReportAgentTitle{.request_id = 31, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .provider = AgentProvider::claude});
    reporter.receive<RequestCompleted>();

    const std::vector<Byte> blocked_input(TerminalBody::input_limit, 'a');

    pane.body.input.append(blocked_input);

    agents.interrupt(model.manifests, terminals, reporter.session(), InterruptAgent{4, pane.core.id, pane.core.generation}, false);
    check(reporter.receive<RequestCompleted>().request_id == 4);
    check(pane.body.input.size() == blocked_input.size());
    limits.deliver(model.limits, clients);
    check(model.limits.runtime.rows().size() == 1 && model.limits.runtime.rows().front().reach().name == "panes.input_queue_capacity");
#if TELAR_DIAGNOSTICS
    check(pane.body.input_dropped_bytes > 0);
#endif
    pane.body.input.clear();
    feedAgent(pane.body.terminal, "\x1b]0;◐ Working\x1b\\\x1b[22;1H❯ ", *pane.body.media);
    agents.refresh(terminals, clients, layouts, now + std::chrono::seconds{4});
    agents.query(model, reporter.session());
    check(reporter.receive<AgentSnapshot>().entries[0].status == AgentStatus::working);
    feedAgent(pane.body.terminal, "\x1b]0;✳ Idle\x1b\\", *pane.body.media);
    agents.refresh(terminals, clients, layouts, now + std::chrono::seconds{5});
    agents.refresh(terminals, clients, layouts, now + std::chrono::milliseconds{5600});
    agents.query(model, reporter.session());
    // The turn telar stopped is idle, with no result to read.
    check(reporter.receive<AgentSnapshot>().entries[0].status == AgentStatus::ready, "a turn telar interrupted reads as done");
    inspector.active = AgentProvider::codex;
    ++inspector.current.started_seconds;
    agents.observeProcess(pane.core, inspector.current, inspector.active);
    agents.refresh(terminals, clients, layouts, now + std::chrono::seconds{7});
    agents.query(model, reporter.session());
    snapshot = reporter.receive<AgentSnapshot>();
    check(snapshot.entries[0].provider == AgentProvider::codex && snapshot.entries[0].status == AgentStatus::unknown);
    check(snapshot.entries[0].confidence == 100 && snapshot.entries[0].expires_at_ms == INT64_MAX);
    agents.observeProcess(pane.core, inspector.current, AgentProvider::unknown);
    agents.query(model, reporter.session());
    check(reporter.receive<AgentSnapshot>().entries.empty());
  }

  void testProgressAndPromptBudget() {
    AgentProgress progress;

    check(progress.apply(ReportAgentProgress{.plan_op = AgentPlanOp::add, .plan_text = "First"}));
    check(progress.apply(ReportAgentProgress{.plan_op = AgentPlanOp::add, .plan_text = "Second"}));
    check(progress.apply(ReportAgentProgress{.plan_op = AgentPlanOp::mark, .plan_index = 1, .plan_status = AgentPlanStatus::in_progress}));
    check(progress.step() == "Second" && progress.total() == 2 && progress.done() == 0);
    progress.apply(ReportAgentProgress{.plan_op = AgentPlanOp::mark, .plan_index = 0, .plan_status = AgentPlanStatus::deleted});
    progress.apply(ReportAgentProgress{.final_message = "Finished", .plan_op = AgentPlanOp::mark, .plan_index = 1, .plan_status = AgentPlanStatus::completed});
    check(progress.total() == 1 && progress.done() == 1 && progress.step().empty());
    progress.apply(ReportAgentProgress{});
    check(progress.finalMessage() == "Finished");
    for (std::size_t index = 2; index < AgentProgress::task_capacity; ++index) {
      check(progress.apply(ReportAgentProgress{.plan_op = AgentPlanOp::add, .plan_text = "Another task"}));
    }

    check(!progress.apply(ReportAgentProgress{.final_message = "Preserved at capacity", .plan_op = AgentPlanOp::add, .plan_text = "Overflow"}));
    check(progress.finalMessage() == "Preserved at capacity");
    PromptBudget budget;
    const auto now = std::chrono::steady_clock::now();

    for (unsigned index = 0; index < 8; ++index) {
      check(budget.spend(1, 2, now));
    }

    check(!budget.spend(1, 2, now));
    check(budget.spend(1, 3, now));
    check(budget.spend(1, 2, now + std::chrono::seconds{60}));
  }

  void testReporterCredentials(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/unused-credentials-test.sock"}};
    resources::Workspaces workspaces{memory};
    ClientLayouts layouts{memory};
    TestProcessInspector inspector;
    resources::Agents agents{memory};
    resources::panes::Descents<decltype(inspector)> verification{inspector};
    ClientPeer reporter{memory, model, clients, ClientRole::control};
    ClientPeer other_client{memory, model, clients, ClientRole::control};
    const ds::Array<std::string_view, 1> arguments{"/bin/cat"};
    ds::Array<std::uint64_t, 2> identities;

    for (auto& identity : identities.viewMut()) {
      workspaces.createWorkspace(model, panes, clients, reporter.session().id, CreateWorkspace{.request_id = 1, .size = {80, 24, 8, 16}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      identity = reporter.receive<PaneOpened>().pane_id;
    }

    const auto pane = telar::runtime::requireTerminal(model.panes, identities[0]);
    const auto other_pane = telar::runtime::requireTerminal(model.panes, identities[1]);
    ReportAgent report{.request_id = 2, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .provider = AgentProvider::claude, .state = AgentReportState::working};
    const auto rejected = [&](auto&& action, FailureCode expected) {
      try {
        action();
      } catch (const RequestError& error) {
        return error.code() == expected;
      }

      return false;
    };

    check(rejected([&] {
      agents.report(model.panes, reporter.session(), report);
    },
        FailureCode::foreign_process));
    reporter.session().peer_identity = inspector.current;
    verifyAndWait(verification, model, clients, reporter, VerifyPaneDescent{3, pane.core.id, pane.core.generation});
    reporter.receive<RequestCompleted>();
    check(inspector.descent_checks == 1);

    // A reporter's pane must still run the generation it names and be the one it was verified in.
    check(&requireReporterPane(model.panes, reporter.session(), {.id = pane.core.id, .generation = pane.core.generation}) == &pane.core);
    check(findPane(model.panes, {.id = pane.core.id, .generation = 0}) == nullptr && livePane(model.panes, {.id = pane.core.id, .generation = pane.core.generation}) == &pane.core);
    check(rejected([&] {
      static_cast<void>(requireReporterPane(model.panes, other_client.session(), {.id = pane.core.id, .generation = pane.core.generation}));
    },
        FailureCode::foreign_process));
    pane.core.exit_status = 0;
    check(livePane(model.panes, {.id = pane.core.id, .generation = pane.core.generation}) == nullptr);
    check(rejected([&] {
      static_cast<void>(requireReporterPane(model.panes, reporter.session(), {.id = pane.core.id, .generation = pane.core.generation}));
    },
        FailureCode::pane_not_found));
    const RegisterWorktree from_exited{.request_id = 9, .source = pane.core.location.workspace.id, .created_by = pane.core.id, .path = "/tmp", .branch = "exited"};

    check(rejected([&] {
      resources::worktrees::Add::run(model.worktrees, model.workspaces, model.panes, reporter.session(), from_exited);
    },
        FailureCode::foreign_process));
    pane.core.exit_status.reset();

    inspector.descendant = false;
    for (unsigned index = 0; index < 3; ++index) {
      agents.report(model.panes, reporter.session(), report);
      reporter.receive<RequestCompleted>();
    }

    check(inspector.descent_checks == 1);
    check(rejected([&] {
      agents.report(model.panes, other_client.session(), report);
    },
        FailureCode::foreign_process));

    auto wrong_generation = report;

    ++wrong_generation.pane_generation;
    check(rejected([&] {
      agents.report(model.panes, reporter.session(), wrong_generation);
    },
        FailureCode::pane_not_found));
    auto wrong_pane = report;

    wrong_pane.pane_id = other_pane.core.id;
    wrong_pane.pane_generation = other_pane.core.generation;
    check(rejected([&] {
      agents.report(model.panes, reporter.session(), wrong_pane);
    },
        FailureCode::foreign_process));
    auto wrong_provider = report;

    wrong_provider.provider = AgentProvider::codex;
    check(rejected([&] {
      agents.report(model.panes, reporter.session(), wrong_provider);
    },
        FailureCode::foreign_process));

    verifyAndWait(verification, model, clients, reporter, VerifyPaneDescent{4, other_pane.core.id, other_pane.core.generation});
    check(reporter.receive<RequestFailed>().code == FailureCode::foreign_process);
    check(reporter.session().verified_pane == 0 && reporter.session().verified_generation == 0);
    check(rejected([&] {
      agents.report(model.panes, reporter.session(), report);
    },
        FailureCode::foreign_process));
    report.provider = AgentProvider::unknown;
    agents.report(model.panes, other_client.session(), report);
    other_client.receive<RequestCompleted>();
  }

  void testEvidencePrecedence() {
    Agent codex{{.id = 1, .generation = 1}};

    codex.observeProcess(ProcessIdentity{41, 1, 1, 0}, AgentProvider::codex, {100, 100});
    check(codex.status == AgentStatus::unknown);
    codex.report(ReportAgent{.provider = AgentProvider::codex, .state = AgentReportState::working, .event = "Tool running"}, {200, 200});
    check(codex.status == AgentStatus::working);
    check(!codex.observeScreen({AgentProvider::codex, AgentStatus::ready, 94, true, true}, {200, 201}));
    check(codex.status == AgentStatus::working);

    codex.report(ReportAgent{.provider = AgentProvider::codex, .state = AgentReportState::settling}, {300, 300});
    check(!codex.observeScreen({AgentProvider::codex, AgentStatus::ready, 94, true, true}, {300, 299}));
    check(codex.observeScreen({AgentProvider::codex, AgentStatus::ready, 94, true, true}, {300, 301}));
    check(codex.status == AgentStatus::done && codex.source == AgentSource::screen);
    check(codex.confidence == 94 && codex.expires_at == 1'800'300);

    codex.report(ReportAgent{.state = AgentReportState::working}, {400, 400});
    check(!codex.evidence.screen);
    check(!codex.report(ReportAgent{.state = AgentReportState::continuing}, {401, 401}));
    const auto original_time = codex.observed_at;

    check(codex.report(ReportAgent{.state = AgentReportState::continuing}, {300'401, 300'401}));
    check(codex.observed_at == original_time && codex.expires_at == 900'401);
    check(codex.report(ReportAgent{.state = AgentReportState::exited}, {300'500, 300'500}));
    check(codex.status == AgentStatus::unknown && codex.source == AgentSource::foreground_process);

    Agent cursor{{.id = 2, .generation = 1}};

    cursor.observeProcess(ProcessIdentity{42, 1, 1, 0}, AgentProvider::cursor, {100, 100});
    cursor.report(ReportAgent{.provider = AgentProvider::cursor, .state = AgentReportState::working}, {200, 200});
    cursor.observeScreen({AgentProvider::unknown, AgentStatus::blocked, 88}, {300, 300});
    check(cursor.status == AgentStatus::blocked && cursor.authority == AgentAuthority::obscured);
    check(cursor.blocked_reason == AgentBlockedReason::other && cursor.event.view().empty());
    cursor.report(ReportAgent{.state = AgentReportState::ready}, {400, 400});
    check(cursor.status == AgentStatus::blocked);
    cursor.report(ReportAgent{.state = AgentReportState::working}, {500, 500});
    check(cursor.status == AgentStatus::working && cursor.authority == AgentAuthority::active);

    Agent claude{{.id = 3, .generation = 1}};

    claude.observeProcess(ProcessIdentity{43, 1, 1, 0}, AgentProvider::claude, {100, 100});
    claude.observeScreen({AgentProvider::claude, AgentStatus::working, 78}, {200, 200});
    check(!claude.observeScreen({AgentProvider::claude, AgentStatus::ready, 90, true, false}, {300, 300}));
    claude.report(ReportAgent{.provider = AgentProvider::claude, .state = AgentReportState::waiting}, {400, 400});
    check(!claude.report(ReportAgent{.state = AgentReportState::idle}, {500, 500}));
    check(claude.report(ReportAgent{.state = AgentReportState::released}, {600, 600}));
    check(claude.status == AgentStatus::done);
    claude.setSession("old-session");
    claude.progress.apply(ReportAgentProgress{.final_message = "Preserved"});
    claude.setSession("new-session");
    check(claude.progress.finalMessage() == "Preserved");
    claude.reportTitle("Previous agent title");
    claude.observeProcess(ProcessIdentity{44, 1, 2, 0}, AgentProvider::codex, {700, 700});
    check(claude.session.view().empty() && claude.progress.finalMessage().empty());
    check(claude.status == AgentStatus::unknown);
    check(claude.title.view().empty());
    check(claude.description_phase == DescriptionPhase::waiting_query);
  }

  void testDescriptions(ConcurrentMemory& memory) {
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/unused-description-test.sock"}};
    resources::Workspaces workspaces{memory};
    ClientLayouts layouts{memory};
    resources::Agents agents{memory};

    agents.enableDescriptions(true);
    ClientPeer reporter{memory, model, clients, ClientRole::control};
    const ds::Array<std::string_view, 1> arguments{"/bin/cat"};
    const std::string_view prompt = "Fix parser\r";
    ds::Array<std::uint64_t, 9> identities;

    for (auto& identity : identities.viewMut()) {
      workspaces.createWorkspace(model, panes, clients, reporter.session().id, CreateWorkspace{.request_id = 1, .size = {80, 24, 8, 16}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
      identity = reporter.receive<PaneOpened>().pane_id;
      const auto pane = telar::runtime::requireTerminal(model.panes, identity);

      agents.report(model.panes, reporter.session(), ReportAgent{.request_id = 1, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .state = AgentReportState::ready});
      reporter.receive<RequestCompleted>();
      agents.observeInput(pane.core, {reinterpret_cast<const Byte*>(prompt.data()), prompt.size()});
      check(agents.find(pane.core.id, pane.core.generation)->description_phase == DescriptionPhase::waiting_work);
      agents.report(model.panes, reporter.session(), ReportAgent{.request_id = 1, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .state = AgentReportState::working});
      reporter.receive<RequestCompleted>();
    }

    check(agents.find(identities.front(), telar::runtime::requireTerminal(model.panes, identities.front()).core.generation)->title_state == AgentTitleState::pending);
    check(agents.find(identities.back(), telar::runtime::requireTerminal(model.panes, identities.back()).core.generation)->description_phase == DescriptionPhase::waiting_work);
    auto request = agents.nextDescription();

    check(request && request->query.view() == "Fix parser");
    check(!agents.nextDescription());
    DescriptionResult result{.identity = request->identity, .status = DescriptionStatus::success};

    result.title.assign("Generated title");
    ++result.identity.generation;
    check(!agents.completeDescription(result));
    result.identity = request->identity;
    ++result.identity.revision;
    check(!agents.completeDescription(result));
    result.identity = request->identity;
    result.identity.session.atMut(0) ^= 1;
    check(!agents.completeDescription(result));
    result.identity = request->identity;
    const auto title = agents.completeDescription(result);

    check(title && title->title.view() == "Generated title");
    check(!agents.completeDescription(result));
    check(agents.find(request->identity.pane, request->identity.generation)->title_source == AgentTitleSource::generated);

    request = agents.nextDescription();
    check(request.hasValue());
    check(agents.find(identities.back(), telar::runtime::requireTerminal(model.panes, identities.back()).core.generation)->title_state == AgentTitleState::pending);
    agents.reportTitle(model.panes, reporter.session(), ReportAgentTitle{.request_id = 1, .pane_id = request->identity.pane, .pane_generation = request->identity.generation, .title = "Agent title"});
    reporter.receive<RequestCompleted>();
    result.identity = request->identity;
    check(!agents.completeDescription(result));
    check(agents.find(request->identity.pane, request->identity.generation)->title.view() == "Agent title");
    agents.reportTitle(model.panes, reporter.session(), ReportAgentTitle{.request_id = 1, .pane_id = request->identity.pane, .pane_generation = request->identity.generation, .title = {}});
    reporter.receive<RequestCompleted>();
    check(agents.find(request->identity.pane, request->identity.generation)->description_phase == DescriptionPhase::finished);

    request = agents.nextDescription();
    check(request.hasValue());
    result.identity = request->identity;
    result.status = DescriptionStatus::timeout;
    const auto failed = agents.completeDescription(result);

    check(failed && failed->state == AgentTitleState::failed && failed->title.view().empty());
  }

  void testAgents() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;

    testScreenEvidence(memory);
    testReportsAndIdentity(memory);
    testReporterCredentials(memory);
    testDescriptions(memory);
  }

  template <typename Operation>
  void expectCode(FailureCode code, Operation operation) {
    bool refused = false;

    try {
      operation();
    } catch (const RequestError& error) {
      refused = error.code() == code;
    }

    check(refused);
  }

  void testDescentVerifyRefusals() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    NativeEventLoop<ConcurrentMemory> native_poller{memory};
    dispatch::Polled<NativeEventLoop<ConcurrentMemory>, dispatch::Entries> poller{native_poller};
    resources::Panes panes{memory, poller, limits, resources::panes::LaunchOptions{.socket = "/tmp/unused-agent-test.sock"}};
    resources::Workspaces workspaces{memory};
    TestProcessInspector inspector;
    resources::Agents agents{memory};
    resources::panes::Descents<decltype(inspector)> verification{inspector};
    ClientPeer reporter{memory, model, clients, ClientRole::control};
    const ds::Array<std::string_view, 1> arguments{"/bin/cat"};

    workspaces.open(model, panes, clients, reporter.session().id, OpenPane{.request_id = 1, .size = {80, 24, 8, 16}, .launch = Launch{.cwd = "/tmp", .arguments = arguments}});
    const auto opened = reporter.receive<PaneOpened>();
    const auto pane = telar::runtime::requireTerminal(model.panes, opened.pane_id);
    const ReportAgent report{.request_id = 4, .pane_id = pane.core.id, .pane_generation = pane.core.generation, .provider = AgentProvider::claude, .state = AgentReportState::working};

    reporter.session().peer_identity = inspector.current;
    verifyAndWait(verification, model, clients, reporter, VerifyPaneDescent{2, pane.core.id, pane.core.generation});
    check(reporter.receive<RequestCompleted>().request_id == 2);

    // A client whose process cannot be named is refused, and loses what it verified before.
    reporter.session().peer_identity.reset();
    expectCode(FailureCode::foreign_process, [&] {
      verification.verify(model.panes, reporter.session(), VerifyPaneDescent{3, pane.core.id, pane.core.generation});
    });

    expectCode(FailureCode::foreign_process, [&] {
      agents.report(model.panes, reporter.session(), report);
    });

    expectCode(FailureCode::pane_not_found, [&] {
      verification.verify(model.panes, reporter.session(), VerifyPaneDescent{5, pane.core.id + 100, 1});
    });

    // A pane whose process exited is gone for verification.
    pane.core.exit_status = 0;
    expectCode(FailureCode::pane_not_found, [&] {
      verification.verify(model.panes, reporter.session(), VerifyPaneDescent{6, pane.core.id, pane.core.generation});
    });
  }

  const telar::testing::Case case_agents{"agents.agents", testAgents};
  const telar::testing::Case case_descent_verify_refusals{"agents.descent_verify_refusals", testDescentVerifyRefusals};
  const telar::testing::Case case_progress_and_prompt_budget{"agents.progress_and_prompt_budget", testProgressAndPromptBudget};
  const telar::testing::Case case_evidence_precedence{"agents.evidence_precedence", testEvidencePrecedence};

}
