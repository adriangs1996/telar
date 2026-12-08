export module telar.runtime.resources.files;

import std;

import telar.runtime.dispatch;

import telar.runtime.resources.files.content;
import telar.runtime.resources.files.directory;
import telar.runtime.resources.files.changer;
import telar.runtime.resources.files.repository;
import telar.runtime.resources.files.touches;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.files;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

export namespace telar::runtime::resources {

  // The explorer's requests on the files of this machine, answered on one worker's thread: a
  // listing waits for no text search, and a directory that takes long to read holds no pane back.
  class Files {
  public:
    // A worker's thread answers them, and another reaches the touches, which lock their own.
    static constexpr std::string_view owner = "files";
    static constexpr dispatch::Place place = dispatch::Place::disk;

    explicit Files(ConcurrentMemory& memory);

    // Sends the RepositoryWorktrees of the repository `request.path` is in, for the worktrees.
    [[nodiscard]] dispatch::DiskResult<> listWorktrees(const QueryWorktrees& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context);

    // Who touched which file: the runtime notes there what its panes do, from its own thread.
    [[nodiscard]] files::Touches& touches() noexcept;

    // The part of the files an entry declared it writes.
    template <typename Grant>
      requires std::same_as<Grant, dispatch::Writes<files::Directory>>
    [[tbc::generic]] inline files::Directory& lend() noexcept {
      return directory_;
    }

    template <typename Grant>
      requires std::same_as<Grant, dispatch::Writes<files::Content>>
    [[tbc::generic]] inline files::Content& lend() noexcept {
      return content_;
    }

    template <typename Grant>
      requires std::same_as<Grant, dispatch::Writes<files::Repository>>
    [[tbc::generic]] inline files::Repository& lend() noexcept {
      return repository_;
    }

    template <typename Grant>
      requires std::same_as<Grant, dispatch::Writes<files::Changer>>
    [[tbc::generic]] inline files::Changer& lend() noexcept {
      return changer_;
    }

    template <typename Grant>
      requires std::same_as<Grant, dispatch::Writes<files::Touches>>
    [[tbc::generic]] inline files::Touches& lend() noexcept {
      return touches_;
    }

    template <typename Grant>
      requires std::same_as<Grant, dispatch::Calls<Files>>
    [[tbc::generic]] inline Files& lend() noexcept {
      return *this;
    }

  private:
    files::Directory directory_;
    files::Content content_;
    files::Repository repository_;
    files::Changer changer_;
    files::Touches touches_;
  };

  // What the worktrees ask of the files, each failure in the signature: resources::Files, or what
  // a test stands in for it.
  template <typename Repositories>
  concept WorktreeListing = requires(Repositories& files, const QueryWorktrees& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    { files.listWorktrees(request, reply, context) } -> std::same_as<dispatch::DiskResult<>>;
  };

  static_assert(WorktreeListing<Files>);

}
