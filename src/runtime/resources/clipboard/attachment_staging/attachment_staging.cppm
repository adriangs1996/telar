export module telar.runtime.resources.clipboard.attachment_staging;

import std;
import telar.runtime.dispatch;
import telar.base.ds;
import telar.platform.primitives;
import telar.runtime.state.memory.clients;
import telar.wire.clipboard;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::clipboard {

  // The images windows paste into the agents of this machine's panes, staged as files only the
  // user may read, so that an agent given one's path takes it as a pasted image. An agent reads
  // the clipboard of the machine it runs on, which on another machine than the window's holds no
  // image. One image arrives at a time, chunk by chunk on the runtime's thread: each chunk is one
  // write to a file the runtime made. The last few images stay; the oldest goes when another
  // arrives, and all go with the runtime.
  class AttachmentStaging {
  public:
    static constexpr std::string_view owner = "clipboard";
    static constexpr dispatch::Place place = dispatch::Place::memory;

    using Clock = std::chrono::steady_clock;

    // How long an image may wait for its next chunk before it is abandoned.
    static constexpr auto idle_timeout = std::chrono::seconds{30};
    // How many images stay staged, enough for the prompts the window's shelves show.
    static constexpr std::size_t retained = 16;
    static constexpr std::string_view prefix = "telar-clipboard-";
    static constexpr std::string_view extension = ".png";

    // Stages into `directory`, an absolute directory only the user may enter, and removes what a
    // runtime before this one left there. Empty, or a directory that cannot be opened as one,
    // stages nothing and refuses every image.
    explicit AttachmentStaging(std::string_view directory) noexcept;
    ~AttachmentStaging();

    AttachmentStaging(const AttachmentStaging&) = delete;
    AttachmentStaging& operator=(const AttachmentStaging&) = delete;
    AttachmentStaging(AttachmentStaging&&) = delete;
    AttachmentStaging& operator=(AttachmentStaging&&) = delete;

    // A transfer whose owner left, closed or went idle ends before the request is weighed.
    void stage(const Clients& clients, ClientSession& client, const StageAttachment& request);
    void expire(const Clients& clients, Clock::time_point now) noexcept;

  private:
    // `prefix`, a random UUID, `extension` and the terminator.
    static constexpr std::size_t uuid_bytes = 36;
    static constexpr std::size_t name_bytes = prefix.size() + uuid_bytes + extension.size() + 1;
    static constexpr std::size_t path_bytes = 4096;

    using Name = ds::Array<char, name_bytes>;

    void begin(const ClientSession& client, const StageAttachment& request);
    void append(std::span<const Byte> bytes);
    // Keeps the image that arrived whole, in the place of the oldest when all are taken, and
    // returns its name.
    std::string_view finish() noexcept;
    // Ends the transfer; one that did not finish takes its file with it.
    void abandon() noexcept;
    void removeStale() noexcept;

    ds::Array<char, path_bytes> directory_path_{};
    std::size_t directory_length_ = 0;
    FileDescriptor directory_;

    FileDescriptor file_;
    Name name_{};
    std::uint64_t owner_ = 0;
    std::uint64_t generation_ = 0;
    std::uint64_t transfer_ = 0;
    std::uint64_t offset_ = 0;
    std::uint64_t total_ = 0;
    Clock::time_point expires_;

    // The images staged, oldest first from `oldest_`.
    ds::Array<Name, retained> staged_{};
    std::size_t staged_count_ = 0;
    std::size_t oldest_ = 0;
  };

}
