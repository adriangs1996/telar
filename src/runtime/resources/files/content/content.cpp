module telar.runtime.resources.files.content;

import std;
import telar.sys.posix;
import telar.platform.primitives;
import telar.runtime.resources.files.identity;
import telar.runtime.transport.connection;
import telar.wire.files;
import telar.wire.vocabulary;
import telar.base.memory.allocators;
import telar.base.ds;

namespace telar::runtime::resources::files {

  Content::Content(ConcurrentMemory& memory)
      : chunk_(memory),
        path_(memory) {}

  dispatch::DiskResult<> Content::read(const ReadFile& request, EncodedReply<ConcurrentMemory>& reply) {
    return dispatch::onDisk([&] {
      if (!request.path.starts_with('/')) {
        throw RequestError{FailureCode::invalid_request, "A file is read by its absolute path"};
      }

      path_.assign(request.path);
      if (request.link) {
        readLink(request, reply);
        return;
      }

      // Without following a link, and without waiting on a pipe that took the file's name.
      const FileDescriptor file{openPath(path_.view(), combineFlags(O_RDONLY, O_NOFOLLOW, O_NONBLOCK, O_CLOEXEC))};
      struct stat status{};
      const bool regular = file && sys::fstat(file.get(), status) == 0 && S_ISREG(status.st_mode);
      if (!regular) {
        throw RequestError{FailureCode::invalid_request, "The path is no file this account may read"};
      }

      // A file written since it was listed would arrive as part of one and part of another.
      if (!names(status, request.identity)) {
        throw RequestError{FailureCode::invalid_request, "The file changed since it was listed"};
      }

      const auto size = static_cast<std::uint64_t>(std::max<off_t>(0, status.st_size));
      if (request.offset > size) {
        throw RequestError{FailureCode::invalid_request, "The file ends before that offset"};
      }

      const auto wanted = std::min<std::uint64_t>({request.limit, FileLimits::chunk_bytes, size - request.offset});
      std::size_t held = 0;

      chunk_.resize(static_cast<std::size_t>(wanted));
      while (held < chunk_.size()) {
        const auto rest = chunk_.viewMut().subspan(held);
        const auto count = sys::pread(file.get(), rest, static_cast<off_t>(request.offset + held));
        if (count < 0 && sys::lastError() == EINTR) {
          continue;
        }

        if (count <= 0) {
          break;
        }

        held += static_cast<std::size_t>(count);
      }

      if (held < chunk_.size()) {
        throw RequestError{FailureCode::invalid_request, "The file was cut short while it was read"};
      }

      reply.send(FileChunk{
          .request_id = request.request_id,
          .offset = request.offset,
          .size = size,
          .end = request.offset + held >= size,
          .bytes = chunk_.view().first(held),
      });
    });
  }

  void Content::readLink(const ReadFile& request, EncodedReply<ConcurrentMemory>& reply) {
    struct stat status{};

    if (lstatPath(path_.view(), status) != 0 || kindOf(status.st_mode) != FileKind::link) {
      throw RequestError{FailureCode::invalid_request, "The path is no link this account may read"};
    }

    if (!names(status, request.identity)) {
      throw RequestError{FailureCode::invalid_request, "The link changed since it was listed"};
    }

    chunk_.resize(FileLimits::path_bytes);

    const auto length = readlinkPath(path_.view(), ds::asCharsMut(chunk_.viewMut()));
    // One that fills the room may be longer than it: a text cut short is another link.
    if (length <= 0 || static_cast<std::size_t>(length) >= chunk_.size()) {
      throw RequestError{FailureCode::invalid_request, "The link says more than a path holds"};
    }

    const auto held = static_cast<std::size_t>(length);

    reply.send(FileChunk{
        .request_id = request.request_id,
        .offset = 0,
        .size = held,
        .end = true,
        .bytes = chunk_.view().first(held),
    });
  }

}
