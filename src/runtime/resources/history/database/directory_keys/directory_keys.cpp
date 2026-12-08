module telar.runtime.resources.history.database.directory_keys;

import std;
import telar.sys.posix;
import telar.platform.thread;
import telar.base.ds;

namespace telar::runtime::resources::history::database {

  std::string_view writtenDirectory(std::string_view path) noexcept {
    while (path.size() > 1 && path.ends_with('/')) {
      path.remove_suffix(1);
    }

    return path;
  }

  tbc::val_a<std::string_view> resolveDirectoryKey(tbc::val_a<std::string_view> path, tbc::mut_a<ds::Array<char, PATH_MAX>> buffer) noexcept {
    ds::Array<char, PATH_MAX> terminated{};

    if (path.starts_with('/') && path.size() < terminated.size() && !path.contains('\0')) {
      std::ranges::copy(path, terminated.dataMut());
      terminated.atMut(path.size()) = '\0';
      [[tbc::unsafe("terminated ends in the NUL written above, and buffer holds the PATH_MAX bytes realpath writes at most")]] const char* resolved = ::realpath(terminated.data(), buffer.dataMut());
      if (resolved != nullptr) {
        return std::string_view{buffer.data()};
      }
    }

    return writtenDirectory(path);
  }

  namespace {

    // The keys' share outlives them while a detached helper waits on a hung mount, so it lives in
    // memory that outlives every thread: the process's allocator, which never goes.
    SystemAllocator& processMemory() noexcept {
      static SystemAllocator memory;

      return memory;
    }

  }

  DirectoryKeys::State::State(ConcurrentMemory& memory)
      : cached(memory) {}

  DirectoryKeys::Shared::Shared(ConcurrentMemory& memory)
      : state(memory) {}

  DirectoryKeys::DirectoryKeys(ConcurrentMemory& memory, DirectoryResolver resolver)
      : shared_(ds::makeArc<Shared>(processMemory(), memory)) {
    [[tbc::unsafe("the helper borrows memory, which outlives the keys, through its capture and the cache: a helper the destructor detaches touches it only under mutex while stopping is unset, and the destructor sets stopping and empties the cache under mutex before the keys go. The Arc borrows the process's allocator, which never goes")]] {
      helper_ = startThread("start history directory resolver", [&memory, shared = shared_, resolver] {
        resolve(memory, *shared, resolver);
      });
    }
  }

  DirectoryKeys::~DirectoryKeys() {
    const auto& shared = *shared_;
    bool busy = false;

    {
      const std::scoped_lock lock{shared.mutex};

      shared.state.stopping = true;
      busy = shared.state.busy;
      // A helper that outlives the keys would free these last, after their memory.
      const auto dropped = std::move(shared.state.cached);
    }

    shared.asked.notify_one();
    // A helper stuck on a hung mount cannot be joined. It shares only what it holds a share of,
    // and once it wakes it sees it should stop and touches nothing else.
    if (busy) {
      helper_.detach();
    } else {
      helper_.join();
    }
  }

  void DirectoryKeys::forget() noexcept {
    const auto& shared = *shared_;
    const std::scoped_lock lock{shared.mutex};

    shared.state.cached.clear();
  }

  void DirectoryKeys::cache(ConcurrentMemory& memory, State& state, std::string_view path, std::string_view key) {
    if (state.cached.size() >= maximum_cached) {
      state.cached.clear();
    }

    state.cached.assign(ds::String<ConcurrentMemory>{memory, path}, Cached{.key = ds::String<ConcurrentMemory>{memory, key}, .resolved = Clock::now()});
  }

  void DirectoryKeys::key(std::string_view path, FixedText<PATH_MAX>& out) {
    // No directory has a path this long: it is keyed by nothing, so no scope matches it.
    if (path.size() >= PATH_MAX) {
      out.assign({});
      return;
    }

    // Only an absolute path names a directory to resolve.
    if (!path.starts_with('/') || path.contains('\0')) {
      out.assign(writtenDirectory(path));
      return;
    }

    const auto& shared = *shared_;
    std::unique_lock lock{shared.mutex};
    auto& state = shared.state;

    if (const auto* found = state.cached.find(path); found != nullptr && Clock::now() - found->resolved < lifetime) {
      out.assign(found->key.view());
      return;
    }

    // While the helper resolves another path, which may hang, this one is keyed as written.
    if (state.busy || state.stopping) {
      out.assign(writtenDirectory(path));
      return;
    }

    state.asking.assign(path);
    state.busy = true;
    const auto ticket = ++state.asked_count;

    shared.asked.notify_one();
    const bool answered = shared.answered.wait_for(lock, patience, [&] {
      return state.answered_count >= ticket;
    });

    out.assign(answered ? state.answer.view() : writtenDirectory(path));
  }

  void DirectoryKeys::resolve(ConcurrentMemory& memory, const Shared& shared, DirectoryResolver resolver) noexcept {
    auto& state = shared.state;
    std::uint64_t handled = 0;

    for (;;) {
      FixedText<PATH_MAX> path;

      {
        std::unique_lock lock{shared.mutex};

        shared.asked.wait(lock, [&] {
          return state.stopping || state.asked_count != handled;
        });

        if (state.stopping) {
          return;
        }

        handled = state.asked_count;
        path = state.asking;
      }

      ds::Array<char, PATH_MAX> buffer; // NOLINT(cppcoreguidelines-pro-type-member-init): resolveDirectoryKey writes what it views
      const auto resolved = resolver(path.view(), buffer);

      {
        const std::scoped_lock lock{shared.mutex};

        if (state.stopping) {
          state.busy = false;
          return;
        }

        try {
          state.answer.assign(resolved);
          cache(memory, state, path.view(), resolved);
        } catch (...) { // NOLINT(bugprone-empty-catch): a key that cannot be kept is resolved again next time
        }

        state.answered_count = handled;
        state.busy = false;
      }

      shared.answered.notify_all();
    }
  }

}
