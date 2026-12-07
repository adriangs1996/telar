#ifdef __clangd__
// Keep textual ABI declarations and module imports in one clangd parse.
static_assert(true);
#endif

#include <cassert>
#include <cerrno>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

import std;
import telar.base.memory.allocators;

import telar.git.checkout;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.testing;
import telar.testing.test_memory;
import telar.runtime.server.tests.client_peer;
import telar.runtime.resources.workspaces.git;
import telar.wire.runtime;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.slot_store;
import telar.runtime.workspaces.git_probe;
import telar.base.ds;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

namespace {

  using telar::testing::check;

  using namespace telar;
  using namespace telar::runtime;

  void testHeadFiles() {
    check(GitHead::parse(" ref: refs/heads/feature/topic\r\n") == "feature/topic");
    check(GitHead::parse("ref: refs/tags/release\n") == "refs/tags/release");
    check(GitHead::parse("0123456789abcdef\n") == "01234567");
    check(GitHead::parse(" \r\n").empty());

    ds::Array<char, 64> pattern;

    std::strcpy(pattern.dataMut(), "/tmp/telar-head-test.XXXXXX");
    check(::mkdtemp(pattern.dataMut()) != nullptr);
    const std::filesystem::path root{pattern.data()};

    std::filesystem::create_directory(root / ".git");
    std::filesystem::create_directory(root / "nested");
    std::ofstream{root / ".git/HEAD"} << "ref: refs/heads/main\n";
    GitHead reader;

    check(reader.read(root.string()) == "main");
    check(!reader.read((root / "nested").string()));
    std::filesystem::rename(root / ".git", root / "metadata");
    std::ofstream{root / ".git"} << " gitdir: metadata \r\n";
    check(reader.read(root.string()) == "main");
    std::ofstream{root / ".git"} << "gitdir: " << (root / "metadata").string() << '\n';
    check(reader.read(root.string()) == "main");

    std::filesystem::remove(root / "metadata/HEAD");
    check(::mkfifo((root / "metadata/HEAD").c_str(), 0600) == 0);
    check(!reader.read(root.string()));
    std::filesystem::remove(root / "metadata/HEAD");
    std::ofstream{root / "metadata/HEAD"} << std::string(8192, 'a');
    check(reader.read(root.string()) == "aaaaaaaa");
    std::filesystem::remove(root / ".git");
    check(::mkfifo((root / ".git").c_str(), 0600) == 0);
    check(!reader.read(root.string()));
    std::filesystem::remove_all(root);
  }

  void testRepositoryFacts() {
    using namespace std::literals;
    const auto facts = GitRepositoryFacts::parse("global\0filter.trusted.clean\nrun\0local\0filter.local.required\ntrue\0worktree\0filter.local.process\nrun\0local\0remote.origin.promisor\nfalse\0"sv);

    check(facts && facts->driver_count == 1 && facts->drivers[0] == "local" && facts->may_fetch);
    check(!GitRepositoryFacts::parse("local\0filter.bad=name.clean\nrun\0"sv));
    check(!GitRepositoryFacts::parse("local\0unterminated"sv));
    check(GitRepositoryFacts::parse("local\0filter..clean\nrun\0"sv)->drivers[0].empty());
    check(!GitRepositoryFacts::parse("global\0remote.origin.promisor\ntrue\0"sv)->may_fetch);

    std::string listing;

    for (unsigned driver = 0; driver < 9; ++driver) {
      listing += "local"sv;
      listing += '\0';
      listing += "filter.driver" + std::to_string(driver) + ".required\ntrue";
      listing += '\0';
    }

    check(!GitRepositoryFacts::parse(listing));
  }

  class ControlledGitProbe {
  public:
    using Request = WorkspaceGitRequest;
    using Result = WorkspaceGitResult;

    Result observe(const Request& request) noexcept {
      std::unique_lock lock{mutex};

      started = request.identity;
      ready.wait(lock, [&] {
        return released || stopped;
      });

      auto result = next;

      result.identity = request.identity;
      return result;
    }

    void stop() noexcept {
      const std::lock_guard lock{mutex};

      stopped = true;
      ready.notify_one();
    }

    void release() {
      const std::lock_guard lock{mutex};

      released = true;
      ready.notify_one();
    }

    std::mutex mutex;
    std::condition_variable ready;
    std::atomic<std::uint64_t> started{0};
    bool released = false;
    bool stopped = false;
    Result next;
  };

  using GitService = resources::workspaces::Git<ControlledGitProbe&>;

  void collect(RuntimeModel& model, GitService& service, GitService::Clock::time_point now) {
    pollfd completion{.fd = service.descriptor(), .events = POLLIN, .revents = 0};

    check(::poll(&completion, 1, 1000) == 1);
    for (unsigned attempt = 0; attempt < 1000; ++attempt) {
      service.collect(model, now);
      if (::poll(&completion, 1, 0) == 0) {
        return;
      }

      std::this_thread::yield();
    }

    check(false);
  }

  void testObservationLifecycle() {
    telar::testing::TestMemory adapter;
    ConcurrentMemory& memory = adapter;
    RuntimeModel model{memory};
    Clients clients{memory};
    resources::Limits limits;
    ControlledGitProbe probe;
    GitService service{limits, probe};
    auto first = ds::makeBox<Workspace>(memory, memory, WorkspaceSpec{.id = 7, .path = "/first", .name = "first"});
    auto second = ds::makeBox<Workspace>(memory, memory, WorkspaceSpec{.id = 9, .path = "/second", .name = "second"});
    auto& workspace = *first;

    model.workspaces.insert(7, std::move(first));
    model.workspaces.insert(9, std::move(second));
    auto now = GitService::Clock::time_point{std::chrono::seconds{100}};

    probe.next.present = true;
    probe.next.branch.assign("main");
    probe.next.dirty = true;
    probe.release();
    service.tick(model, now);
    collect(model, service, now);
    check(workspace.git_branch.view() == "main" && workspace.git_dirty && model.workspace_revision == 2);
    check(workspace.git_checked_at == now);

    service.tick(model, now);
    collect(model, service, now);
    check(probe.started == 9 && model.workspaces.find(9)->git_dirty && model.workspace_revision == 3);
    check(service.tick(model, now + std::chrono::seconds{1}) == std::chrono::seconds{4});
    model.workspaces.erase(9);
    ++model.workspace_revision;

    probe.next.branch.assign("changed");
    probe.next.dirty.reset();
    probe.next.timed_out = true;
    now += GitService::probe_interval;
    service.tick(model, now);
    collect(model, service, now);
    check(workspace.git_dirty && workspace.git_branch.view() == "changed" && workspace.git_timed_out);
    const auto changed_revision = model.workspace_revision;

    now += GitService::probe_interval;
    service.tick(model, now);
    collect(model, service, now);
    check(model.workspace_revision == changed_revision);

    ClientPeer client{memory, model, clients, ClientRole::control};

    limits.deliver(model.limits, clients);
    limits.query(client.session(), QueryLimits{.request_id = 1});
    auto recorded = client.receive<LimitList>();

    check(recorded.entries.size() == 1 && recorded.entries[0].hits == 1);
    check(recorded.entries[0].reach.name == "gitstatus.status_timeout" && recorded.entries[0].reach.route.empty());

    probe.next.timed_out = false;
    probe.next.dirty = false;
    now += GitService::probe_interval;
    service.tick(model, now);
    collect(model, service, now);
    check(!workspace.git_dirty && !workspace.git_timed_out);
    probe.next.timed_out = true;
    now += GitService::probe_interval;
    service.tick(model, now);
    collect(model, service, now);
    limits.deliver(model.limits, clients);
    limits.query(client.session(), QueryLimits{.request_id = 2});
    recorded = client.receive<LimitList>();
    check(recorded.entries.size() == 1 && recorded.entries[0].hits == 2);

    probe.next.present = false;
    probe.next.timed_out = false;
    now += GitService::probe_interval;
    service.tick(model, now);
    collect(model, service, now);
    check(workspace.git_branch.view().empty() && !workspace.git_dirty);

    {
      const std::lock_guard lock{probe.mutex};

      probe.released = false;
    }

    now += GitService::probe_interval;
    service.tick(model, now);
    model.workspaces.erase(7);
    const auto revision_before_completion = model.workspace_revision;

    probe.release();
    collect(model, service, now);
    check(model.workspace_revision == revision_before_completion);
  }

  const telar::testing::Case case_head_files{"workspace_git.head_files", testHeadFiles};
  const telar::testing::Case case_repository_facts{"workspace_git.repository_facts", testRepositoryFacts};
  const telar::testing::Case case_observation_lifecycle{"workspace_git.observation_lifecycle", testObservationLifecycle};

}
