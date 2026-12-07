export module telar.runtime.resources.files.content;

import std;
import telar.runtime.dispatch;
import telar.runtime.transport.connection;
import telar.wire.files;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

export namespace telar::runtime::resources::files {

  // The bytes of a file of this machine, a chunk at a time, for a window that takes them to
  // another machine. Each chunk is read from the file its listing named, or not at all.
  class Content {
  public:
    static constexpr std::string_view owner = "files";
    static constexpr dispatch::Place place = dispatch::Place::disk;

    explicit Content(ConcurrentMemory& memory);

    // Sends the FileChunk at `request.offset`. Fails (DiskError) for a path that is not
    // absolute, what is no regular file or is reached through a link, a file that is no longer
    // the one `request.identity` names, and an offset past its end.
    [[nodiscard]] dispatch::DiskResult<> read(const ReadFile& request, EncodedReply<ConcurrentMemory>& reply);

  private:
    // Sends what the link at `path_` says, as one chunk that ends it.
    void readLink(const ReadFile& request, EncodedReply<ConcurrentMemory>& reply);

    // The chunk being read, kept from one request to the next.
    ds::Vec<Byte, ConcurrentMemory> chunk_;
    ds::String<ConcurrentMemory> path_;
  };

  // What the files' entries read of a file, each failure in the signature: files::Content, or
  // what a test stands in for it.
  template <typename Contents>
  concept Reading = requires(Contents& contents, const ReadFile& read, EncodedReply<ConcurrentMemory>& reply) {
    { contents.read(read, reply) } -> std::same_as<dispatch::DiskResult<>>;
  };

  static_assert(Reading<Content>);

}
