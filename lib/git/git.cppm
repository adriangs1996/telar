export module telar.git;

import std;
import telar.base.memory.allocators;
import telar.platform.primitives;
export import :format;
import :config;
import :objects;
import :history;
import telar.sys.posix;
export import :worktree;
import telar.base.ds;
import telar.tbc;

// A native, read-only reader of a repository's state: the branch, its
// upstream and divergence, and the counts git status reports. It never runs
// git or any other program, never runs hooks and never honours config that
// runs code; every byte it reads from the repository is untrusted.

export namespace telar::git {

  enum class RepositoryState : std::uint8_t {
    none, // no repository contains the directory
    ready,
    not_owned,   // owned by another user: git's safe.directory default refuses it
    unsupported, // a repository version, extension or ref storage this reader lacks
    invalid,     // a malformed .git file, git directory or config
    unknown,     // a system error or a resource limit
  };

  enum class HeadState : std::uint8_t {
    unknown,
    branch,   // on `branch`, at `head_id`
    unborn,   // on `branch`, which has no commit yet
    detached, // at `head_id`
  };

  enum class UpstreamState : std::uint8_t {
    none,     // no branch.<name>.merge, or detached
    tracking, // `upstream_name` at `upstream_id`
    gone,     // configured, but its remote-tracking ref does not exist
    unknown,
  };

  enum class Accuracy : std::uint8_t {
    exact,
    unknown,        // unreadable data or a limit reached
    unsupported,    // a format this reader lacks, such as a split index
    not_applicable, // a bare repository, or no upstream
  };

  // Work one read did; cached parts cost nothing.
  struct ReadWork {
    std::uint64_t objects_read = 0;
    std::uint64_t commits_read = 0;
    std::uint64_t trees_read = 0;
    std::uint64_t entries_checked = 0;
    std::uint64_t files_hashed = 0;
    std::uint64_t bytes_hashed = 0;
  };

  struct Status {
    explicit Status(Memory& memory);

    RepositoryState repository = RepositoryState::none;
    ObjectFormat format = ObjectFormat::sha1;
    bool bare = false;
    bool linked_worktree = false;

    HeadState head = HeadState::unknown;
    ds::String<Memory> branch; // short name, such as "main"; empty when detached
    ObjectId head_id;

    UpstreamState upstream = UpstreamState::none;
    ds::String<Memory> upstream_name; // short name, such as "origin/main"
    ObjectId upstream_id;

    Accuracy divergence = Accuracy::not_applicable;
    std::uint32_t ahead = 0;
    std::uint32_t behind = 0;

    Accuracy staged = Accuracy::not_applicable;   // HEAD against the index
    Accuracy unstaged = Accuracy::not_applicable; // the index against the work tree
    ChangeCounts changes;

    ReadWork work;
  };

}

namespace telar::git {

  enum class Discovered : std::uint8_t {
    repository,
    none,
    not_owned,
    invalid,
    error,
  };

  // What discovery opens: the work tree, none for a bare repository, the git directory and the
  // common directory.
  struct Discovery {
    FileDescriptor worktree;
    FileDescriptor gitdir;
    FileDescriptor common;
  };

  enum class RefLookup : std::uint8_t {
    found,
    missing,
    invalid,
  };

  struct RepositoryConfig {
    unsigned version = 0;
    ObjectFormat format = ObjectFormat::sha1;
    bool worktree_config = false;
    bool unsupported = false;
    bool bare = false;
    bool file_mode = true;
    bool symlinks = true;
    bool has_worktree = false;
  };

  // The inputs whose fingerprints decide whether a cached part is current.
  struct Inputs {
    Fingerprint head;
    Fingerprint config;
    Fingerprint worktree_config;
    Fingerprint packed_refs;
    Fingerprint branch;
    Fingerprint upstream;
    Fingerprint shallow;

    friend bool operator==(const Inputs&, const Inputs&) = default;
  };

}

export namespace telar::git {

  // Reads repository state for one caller at a time; it is not thread-safe.
  // It keeps the parsed config, packed-refs, index and commit-graph, the last
  // divergence and the HEAD-to-index comparison between reads, and rereads
  // each only when its file's fingerprint changes.
  //
  //   telar::SystemAllocator system;
  //   telar::MemoryAdapter memory{system};
  //   telar::git::StatusReader reader{memory};
  //   const auto &status = reader.read("/home/user/project");
  //   if (status.repository == telar::git::RepositoryState::ready && status.head == telar::git::HeadState::branch) {
  //     // status.branch, status.ahead, status.changes.unstaged_modified...
  //   }
  //
  // Send, as Rust's `unsafe impl Send` would say: one thread may build a reader that another then
  // uses. The constructor takes a ConcurrentMemory, which any thread may call, and every other
  // member is the reader's alone: values, the descriptors it opened, ds containers that allocate
  // from that memory, zlib's stream, whose state points only into the Inflater that holds it, and
  // commit positions that point into the graph's own layers. No member refers to a thread's state
  // or to another object's data, and the reader cannot move, so what points into it stays valid on
  // any thread. Not Sync: read() writes what the const queries read.
  class [[tbc::send]] StatusReader {
  public:
    explicit StatusReader(ConcurrentMemory& memory, Limits limits = {});

    StatusReader(const StatusReader&) = delete;
    StatusReader& operator=(const StatusReader&) = delete;
    StatusReader(StatusReader&&) = delete;
    StatusReader& operator=(StatusReader&&) = delete;
    ~StatusReader() = default;

    // Reads the repository that contains `directory`, an absolute path. Never
    // throws: failures and limits show as unknown parts of the status.
    const Status& read(std::string_view directory) noexcept;

    // Reads only what read() reads to find the repository and its refs: no divergence, and no
    // comparison of the index with HEAD or the working tree, whose counts keep their last
    // values. Enough for branches(), remoteBranches(), tags(), remotes() and stashes().
    const Status& refs(std::string_view directory) noexcept;

    [[nodiscard]] const Status& status() const noexcept;

    // The remotes the repository's config names, from the last read().
    template <typename Visit>
    [[tbc::generic]] void remotes(Visit&& visit) noexcept {
      // Stays generic over the caller's visitor, which the reader calls through a function pointer.
      using Target = std::remove_reference_t<Visit>;

      auto&& visitor = std::forward<Visit>(visit);

      visitRemotes(tbc::raw(const_cast<std::remove_const_t<Target>*>(std::addressof(visitor))), [](void* target, std::string_view name) {
        [[tbc::unsafe("target is the visitor's address, which visitRemotes hands back unchanged while it runs")]] {
          (*static_cast<Target*>(target))(name);
        }
      });
    }

    // stash@{0} to stash@{N}: one per line of the stash's reflog, newest first, at most `limit`.
    [[nodiscard]] std::size_t stashes(std::size_t limit) const noexcept;

    // The local branches of the repository the last read() found: loose refs under refs/heads,
    // then packed ones, each a valid ref name, at most `limit` of them, a name possibly twice.
    // Reads only what it lists; nothing is followed out of the git directory.
    template <typename Visit>
    [[tbc::generic]] void branches(std::size_t limit, Visit&& visit) const noexcept {
      references("refs/heads", limit, std::forward<Visit>(visit));
    }

    // The remote-tracking branches, as remote/branch, the same way; a remote's HEAD is not one.
    template <typename Visit>
    [[tbc::generic]] void remoteBranches(std::size_t limit, Visit&& visit) const noexcept {
      references("refs/remotes", limit, std::forward<Visit>(visit));
    }

    // The tags, the same way.
    template <typename Visit>
    [[tbc::generic]] void tags(std::size_t limit, Visit&& visit) const noexcept {
      references("refs/tags", limit, std::forward<Visit>(visit));
    }

    // Whether HEAD, the index, the config, packed-refs, the branch or upstream
    // refs or the shallow file changed since the last read, with one fstatat
    // each and nothing read. Edits to tracked files do not change these: only
    // read() sees them. It assumes the directory still belongs to the same
    // repository; a new or removed .git below it shows only on the next read().
    [[nodiscard]] bool changed() const noexcept;

  private:
    void visitRemotes(void* target, void (*visit)(void*, std::string_view)) noexcept;

    // The refs under `space` (refs/heads, refs/remotes or refs/tags), named without it.
    template <typename Visit>
    [[tbc::generic]] void references(std::string_view space, std::size_t limit, Visit&& visit) const noexcept {
      // Stays generic over the caller's visitor, which the reader calls through a function pointer.
      using Target = std::remove_reference_t<Visit>;

      auto&& visitor = std::forward<Visit>(visit);

      visitReferences(space, limit, tbc::raw(const_cast<std::remove_const_t<Target>*>(std::addressof(visitor))), [](void* target, std::string_view name) {
        [[tbc::unsafe("target is the visitor's address, which visitReferences hands back unchanged while it runs")]] {
          (*static_cast<Target*>(target))(name);
        }
      });
    }

    void visitReferences(std::string_view space, std::size_t limit, void* target, void (*visit)(void*, std::string_view)) const noexcept;
    void reset(RepositoryState state);

    // Drops every cache that belongs to the previous repository.
    void forget() noexcept;

    [[nodiscard]] Inputs probe() const noexcept;
    [[nodiscard]] Fingerprint referenceFingerprint(std::string_view name) const noexcept;
    // Everything read() reads, or with `refs_only` only what refs() does.
    void readRepository(std::string_view directory, bool refs_only = false);

    // Walks up from `directory` as git's setup_git_directory does: a .git
    // directory or "gitdir:" file, else the directory itself as a bare git
    // directory. It stops at the filesystem root or a filesystem boundary.
    Discovered discover(std::string_view directory, Discovery& found) const;

    // The repository a .git entry of `current` names; none when it has none, or it is a directory
    // that does not look like a git directory, so the walk goes on.
    ds::Option<Discovered> discoverDotGit(FileDescriptor& current, const struct stat& current_status, Discovery& found) const;

    // A "gitdir:" file in `current`, whose owner discovery checked.
    Discovered readGitFile(FileDescriptor& current, Discovery& found) const;

    // Ownership first, then git's is_git_directory: a valid HEAD, and objects/
    // and refs/ in the common directory a linked worktree's commondir names.
    Discovered checkGitDirectory(int directory, FileDescriptor& common) const;

    RepositoryState openConfiguredWorktree();

    // core.* and extensions.* from <common>/config, then config.worktree when
    // extensions.worktreeConfig asks for it. include and includeIf are ignored.
    RepositoryState loadConfig();

    // A core.* variable; false when its value is malformed.
    bool coreVariable(const ConfigEntry& entry, bool worktree_file);

    void extension(const ConfigEntry& entry);
    void readReferences();
    void resolveReferences();

    // branch.<name>.remote and .merge, mapped through remote.<remote>.fetch.
    void readUpstream();

    // branch.<name>.remote and .merge of the current branch: true when both are set, false when the
    // branch has no upstream, none when a config file or a value is malformed.
    ds::Option<bool> branchUpstream(PathName& remote, PathName& merge);

    // The remote-tracking ref `merge` maps to through remote.<remote>.fetch, or `merge` itself for
    // the remote "."; false when no refspec maps it, none when the config cannot be parsed.
    ds::Option<bool> trackingReference(const PathName& remote, const PathName& merge, PathName& tracking);

    // A loose ref, following symbolic refs, else packed-refs.
    RefLookup resolve(std::string_view name, ObjectId& id, Fingerprint* identity);

    // "<hex> <name>" lines of packed-refs; peeled "^<hex>" lines follow tags.
    RefLookup packedReference(std::string_view name, ObjectId& id) const;

    void readDivergence();
    void readChanges();
    bool compareStaged();

    Memory& memory_;
    Limits limits_;
    Status status_;
    FileDescriptor worktree_;
    FileDescriptor gitdir_;
    FileDescriptor common_;
    Fingerprint gitdir_identity_;
    Fingerprint common_identity_;
    Inputs inputs_;
    RepositoryConfig config_;
    RepositoryState config_state_ = RepositoryState::ready;
    bool config_loaded_ = false;
    bool staged_current_ = false;
    Accuracy staged_result_ = Accuracy::unknown;
    bool packed_loaded_ = false;
    bool refs_current_ = false;
    ReadStatus packed_state_ = ReadStatus::missing;
    ObjectDatabase objects_;
    CommitGraph graph_;
    ShallowCommits shallow_;
    DivergenceWalk walk_;
    Index index_;
    StagedComparison staged_;
    UnstagedComparison unstaged_;
    bool divergence_current_ = false;
    ObjectId divergence_left_;
    ObjectId divergence_right_;
    Accuracy divergence_result_ = Accuracy::unknown;
    Divergence divergence_;
    ObjectId staged_head_;
    Fingerprint staged_index_;
    ChangeCounts staged_counts_;
    ds::String<Memory> config_bytes_;
    ds::String<Memory> worktree_config_bytes_;
    ds::String<Memory> config_scratch_;
    ds::String<Memory> packed_refs_;
    ds::String<Memory> head_reference_;
    ds::String<Memory> upstream_reference_;
    ds::String<Memory> commit_;
    ds::String<Memory> symbolic_{memory_};
    ds::String<Memory> configured_worktree_{memory_};
    ds::Vec<ObjectId, Memory> parents_;
  };

}
