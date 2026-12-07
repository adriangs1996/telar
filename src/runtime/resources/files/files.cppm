export module telar.runtime.resources.files;

import std;

import telar.runtime.resources.files.content;
import telar.runtime.resources.files.directory;
import telar.runtime.resources.files.changer;
import telar.runtime.resources.files.repository;
import telar.runtime.resources.files.touches;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

export namespace telar::runtime::resources {

  // The explorer's requests on the files of this machine, answered on one worker's thread: a
  // listing waits for no text search, and a directory that takes long to read holds no pane back.
  class Files {
  public:
    explicit Files(ConcurrentMemory& memory);

    // Answers the request `payload` encodes: a listing, a measure, a repository's changes or worktrees, a
    // preview, or a change to the files.
    void process(std::span<const Byte> payload, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context = {});

    // Who touched which file: the runtime notes there what its panes do, from its own thread.
    [[nodiscard]] files::Touches& touches() noexcept;

  private:
    files::Directory directory_;
    files::Content content_;
    files::Repository repository_;
    files::Changer changer_;
    files::Touches touches_;
    // Where a request's operations are decoded.
    ds::Vec<Byte, ConcurrentMemory> decode_;
  };

}
