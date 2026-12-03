module telar.platform.primitives;

import std;
import telar.tbc;
import telar.base.text;
import telar.platform.error;
import telar.sys.posix;
import telar.base.ds;
#ifdef __APPLE__
import telar.sys.apple;
#else
import telar.sys.linux_api;
#endif

namespace telar::runtime {

  FileDescriptor::~FileDescriptor() {
    reset();
  }

  FileDescriptor& FileDescriptor::operator=(FileDescriptor&& other) noexcept {
    if (this != &other) {
      reset(other.release());
    }

    return *this;
  }

  void FileDescriptor::reset(int descriptor) noexcept {
    if (descriptor_ >= 0) {
      [[tbc::unsafe("descriptor_ is a descriptor this object owns, closed once as it is replaced")]] {
        ::close(descriptor_);
      }
    }

    descriptor_ = descriptor;
  }

  FileDescriptor duplicateCloseOnExec(int descriptor, int minimum) {
    [[tbc::unsafe("F_DUPFD_CLOEXEC takes the int passed and touches no memory; the kernel checks the descriptor")]] const int copied = ::fcntl(descriptor, F_DUPFD_CLOEXEC, minimum); // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
    if (copied < 0) {
      throw SystemError{"duplicate close-on-exec descriptor"};
    }

    return FileDescriptor{copied};
  }

  void setNonblocking(int descriptor) {
    [[tbc::unsafe("F_GETFL and F_SETFL take and return ints and touch no memory; the kernel checks the descriptor")]] {
      const int flags = fcntl(descriptor, F_GETFL);                                       // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
      if (flags < 0 || fcntl(descriptor, F_SETFL, combineFlags(flags, O_NONBLOCK)) < 0) { // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
        throw SystemError{"set nonblocking descriptor"};
      }
    }
  }

  void setCloseOnExec(int descriptor) {
    [[tbc::unsafe("F_GETFD and F_SETFD take and return ints and touch no memory; the kernel checks the descriptor")]] {
      const int flags = fcntl(descriptor, F_GETFD);                                       // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
      if (flags < 0 || fcntl(descriptor, F_SETFD, combineFlags(flags, FD_CLOEXEC)) < 0) { // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
        throw SystemError{"set close-on-exec descriptor"};
      }
    }
  }

}

namespace telar::runtime {

  void randomBytes(std::span<std::byte> bytes) noexcept {
#ifdef __linux__
    while (!bytes.empty()) {
      [[tbc::unsafe("getrandom writes at most bytes.size() bytes at bytes.data() and returns how many")]] const auto count = ::getrandom(bytes.data(), bytes.size(), 0);
      if (count < 0) {
        if (sys::lastError() == EINTR) {
          continue;
        }

        std::abort();
      }

      bytes = bytes.subspan(static_cast<std::size_t>(count));
    }
#else
    [[tbc::unsafe("arc4random_buf writes exactly bytes.size() bytes at bytes.data()")]] {
      ::arc4random_buf(bytes.data(), bytes.size());
    }
#endif
  }

}

namespace telar::runtime {

  MappedRegion::MappedRegion(int descriptor, std::size_t length, int protection) noexcept {
    [[tbc::unsafe("mmap given a null hint maps fresh pages and changes no memory of this process")]] void* address = ::mmap(nullptr, length, protection, MAP_SHARED, descriptor, 0);
    if (address != MAP_FAILED) {
      // mmap returns the `length` bytes it mapped as a bare pointer.
      [[tbc::unsafe("a successful mmap maps length bytes at address, which this object owns until it unmaps them")]] {
#pragma clang unsafe_buffer_usage begin
        bytes_ = {static_cast<std::uint8_t*>(address), length};
#pragma clang unsafe_buffer_usage end
      }
    }
  }

  MappedRegion::~MappedRegion() {
    reset();
  }

  MappedRegion& MappedRegion::operator=(MappedRegion&& other) noexcept {
    if (this != &other) {
      reset();
      bytes_ = std::exchange(other.bytes_, {});
    }

    return *this;
  }

  bool MappedRegion::protect(int protection) noexcept {
    [[tbc::unsafe("bytes_ is this object's own mapping, or empty, and mprotect changes the access to those pages only")]] {
      return ::mprotect(bytes_.data(), bytes_.size(), protection) == 0;
    }
  }

  void MappedRegion::reset() noexcept {
    if (!bytes_.empty()) {
      [[tbc::unsafe("bytes_ is the mapping this object made and owns, unmapped once and cleared after")]] {
        ::munmap(bytes_.data(), bytes_.size());
      }

      bytes_ = {};
    }
  }

  tbc::val_a<const char*> copyGraphicsName(std::span<const std::uint8_t> decoded, tbc::val_a<std::span<std::uint8_t>> destination) noexcept {
    if (decoded.empty() || decoded.size() >= destination.size() || std::ranges::find(decoded, 0) != decoded.end()) {
      return nullptr;
    }

    std::ranges::copy(decoded, destination.begin());
    destination[decoded.size()] = 0;

    [[tbc::unsafe("char may alias the bytes of destination, which hold the name and its NUL")]] {
      return reinterpret_cast<const char*>(destination.data()); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): shm_open takes the name as char, which may alias its bytes
    }
  }

  tbc::val_a<const char*> decodeGraphicsName(std::string_view encoded, tbc::val_a<std::span<std::uint8_t>> destination) noexcept {
    if (destination.empty()) {
      return nullptr;
    }

    const auto length = base64::decode(encoded, destination.first(destination.size() - 1));
    if (!length || *length == 0) {
      return nullptr;
    }

    if (const auto name = destination.first(*length); std::ranges::find(name, 0) != name.end()) {
      return nullptr;
    }

    destination[*length] = 0;

    [[tbc::unsafe("char may alias the bytes of destination, which hold the name and its NUL")]] {
      return reinterpret_cast<const char*>(destination.data()); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): shm_open takes the name as char, which may alias its bytes
    }
  }

  FileDescriptor GraphicsChildSharedMemory::open(std::string_view encoded_name, std::span<std::uint8_t> name) noexcept {
    const auto* decoded = decodeGraphicsName(encoded_name, name);
    [[tbc::unsafe("decoded is null, or a name terminated within name's bytes, which shm_open reads")]] FileDescriptor descriptor{decoded == nullptr ? -1 : ::shm_open(decoded, O_RDONLY, 0)};

    [[tbc::unsafe("F_SETFD takes an int and touches no memory, on the descriptor this object owns")]] {
      if (descriptor && ::fcntl(descriptor.get(), F_SETFD, FD_CLOEXEC) != 0) { // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
        descriptor.reset();
      }
    }

    return descriptor;
  }

  FileDescriptor GraphicsChildSharedMemory::openDecoded(std::span<const std::uint8_t> decoded_name, std::span<std::uint8_t> name) noexcept {
    const auto* decoded = copyGraphicsName(decoded_name, name);
    [[tbc::unsafe("decoded is null, or a name terminated within name's bytes, which shm_open reads")]] FileDescriptor descriptor{decoded == nullptr ? -1 : ::shm_open(decoded, O_RDONLY, 0)};

    [[tbc::unsafe("F_SETFD takes an int and touches no memory, on the descriptor this object owns")]] {
      if (descriptor && ::fcntl(descriptor.get(), F_SETFD, FD_CLOEXEC) != 0) { // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
        descriptor.reset();
      }
    }

    return descriptor;
  }

  bool GraphicsChildSharedMemory::read(int descriptor, std::span<std::uint8_t> output, std::uint64_t offset) noexcept {
    if (output.empty()) {
      return true;
    }

#ifdef __APPLE__
    // Darwin POSIX shared-memory descriptors do not support pread. Copy via
    // the kernel so invalid backing pages return an error instead of delivering
    // SIGBUS while the runtime dereferences a peer-controlled mapping.
    [[tbc::unsafe("sysconf takes a constant and returns a value")]] const auto page = ::sysconf(_SC_PAGESIZE);
    if (page <= 0) {
      return false;
    }

    const auto page_bytes = static_cast<std::uint64_t>(page);
    const auto aligned = offset / page_bytes * page_bytes;
    const auto delta = static_cast<std::size_t>(offset - aligned);
    if (aligned > static_cast<std::uint64_t>(std::numeric_limits<off_t>::max()) || output.size() > std::numeric_limits<std::size_t>::max() - delta) {
      return false;
    }

    const auto length = output.size() + delta;
    [[tbc::unsafe("mmap given a null hint maps fresh pages and changes no memory of this process")]] void* mapping = ::mmap(nullptr, length, PROT_READ, MAP_SHARED, descriptor, static_cast<off_t>(aligned));
    if (mapping == MAP_FAILED) {
      return false;
    }

    mach_vm_size_t copied = 0;
    [[tbc::unsafe("the source, delta bytes into the length bytes mapped, holds output.size() bytes, as output does")]] const auto result = ::mach_vm_read_overwrite(::mach_task_self(), std::bit_cast<mach_vm_address_t>(mapping) + delta, output.size(), std::bit_cast<mach_vm_address_t>(output.data()), &copied);

    [[tbc::unsafe("mapping is the length bytes mapped above, unmapped once, and nothing points into it")]] {
      ::munmap(mapping, length);
    }

    return result == KERN_SUCCESS && copied == output.size();
#else
    std::size_t filled = 0;

    while (filled < output.size()) {
      if (offset > static_cast<std::uint64_t>(std::numeric_limits<off_t>::max()) - filled) {
        return false;
      }

      const auto count = ::pread(descriptor, output.data() + filled, output.size() - filled, static_cast<off_t>(offset + filled));
      if (count < 0 && sys::lastError() == EINTR) {
        continue;
      }

      if (count <= 0) {
        return false;
      }

      filled += static_cast<std::size_t>(count);
    }

    return true;
#endif
  }

  void GraphicsChildSharedMemory::release(std::string_view encoded_name) noexcept {
    ds::Array<std::uint8_t, PATH_MAX + 1> name{};
    const auto descriptor = open(encoded_name, name.viewMut());
    if (descriptor) {
      [[tbc::unsafe("open succeeded, so name holds the decoded name and its NUL, which char may alias")]] {
        ::shm_unlink(reinterpret_cast<const char*>(name.data())); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): shm_open takes the name as char, which may alias its bytes
      }
    }
  }

  namespace {

    template <typename Call>
    auto withTerminatedPath(std::string_view path, Call&& call) noexcept -> decltype(call(static_cast<const char*>(nullptr))) {
      using Result = decltype(call(static_cast<const char*>(nullptr)));

      if (path.contains('\0')) {
        sys::setLastError(EINVAL);
        return static_cast<Result>(-1);
      }

      if (path.size() >= PATH_MAX) {
        sys::setLastError(ENAMETOOLONG);
        return static_cast<Result>(-1);
      }

      ds::Array<char, PATH_MAX> storage{};

      std::ranges::copy(path, storage.viewMut().begin());
      return std::forward<Call>(call)(storage.data());
    }

  }

  int statPath(std::string_view path, struct stat& status) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path and status is the caller's struct stat")]] {
        return ::stat(terminated, &status);
      }
    });
  }

  int lstatPath(std::string_view path, struct stat& status) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path and status is the caller's struct stat")]] {
        return ::lstat(terminated, &status);
      }
    });
  }

  int fstatAtPath(int directory, std::string_view path, struct stat& status, int flags) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path and status is the caller's struct stat")]] {
        return ::fstatat(directory, terminated, &status, flags);
      }
    });
  }

  int openPath(std::string_view path, int flags, mode_t mode) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path; mode is passed only when creating a file")]] {
        return (static_cast<unsigned>(flags) & static_cast<unsigned>(O_CREAT)) != 0 ? ::open(terminated, flags, mode) : ::open(terminated, flags); // NOLINT(cppcoreguidelines-pro-type-vararg): POSIX open is variadic
      }
    });
  }

  int openAtPath(int directory, std::string_view path, int flags, mode_t mode) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path; mode is passed only when creating a file")]] {
        return (static_cast<unsigned>(flags) & static_cast<unsigned>(O_CREAT)) != 0 ? ::openat(directory, terminated, flags, mode) : ::openat(directory, terminated, flags); // NOLINT(cppcoreguidelines-pro-type-vararg): POSIX openat is variadic
      }
    });
  }

  int unlinkPath(std::string_view path) noexcept {
    return withTerminatedPath(path, [](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::unlink(terminated);
      }
    });
  }

  int unlinkAtPath(int directory, std::string_view path, int flags) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::unlinkat(directory, terminated, flags);
      }
    });
  }

  int mkdirPath(std::string_view path, mode_t mode) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::mkdir(terminated, mode);
      }
    });
  }

  int mkdirAtPath(int directory, std::string_view path, mode_t mode) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::mkdirat(directory, terminated, mode);
      }
    });
  }

  // NOLINTNEXTLINE(bugprone-easily-swappable-parameters): source path, then destination path
  int renamePath(std::string_view source, std::string_view destination) noexcept {
    return withTerminatedPath(source, [&](const char* terminated_source) noexcept {
      return withTerminatedPath(destination, [&](const char* terminated_destination) noexcept {
        [[tbc::unsafe("withTerminatedPath NUL-terminated both paths")]] {
          return ::rename(terminated_source, terminated_destination);
        }
      });
    });
  }

  int renameAtPath(int source_directory, std::string_view source, int destination_directory, std::string_view destination) noexcept {
    return withTerminatedPath(source, [&](const char* terminated_source) noexcept {
      return withTerminatedPath(destination, [&](const char* terminated_destination) noexcept {
        [[tbc::unsafe("withTerminatedPath NUL-terminated both paths")]] {
          return ::renameat(source_directory, terminated_source, destination_directory, terminated_destination);
        }
      });
    });
  }

  int accessPath(std::string_view path, int mode) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::access(terminated, mode);
      }
    });
  }

  int accessAtPath(int directory, std::string_view path, int mode, int flags) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::faccessat(directory, terminated, mode, flags);
      }
    });
  }

  int chmodPath(std::string_view path, mode_t mode) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::chmod(terminated, mode);
      }
    });
  }

  int chdirPath(std::string_view path) noexcept {
    return withTerminatedPath(path, [](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::chdir(terminated);
      }
    });
  }

  int rmdirPath(std::string_view path) noexcept {
    return withTerminatedPath(path, [](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path")]] {
        return ::rmdir(terminated);
      }
    });
  }

  bool realpathOf(std::string_view path, std::span<char, PATH_MAX> out) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path and out holds PATH_MAX bytes")]] {
        return ::realpath(terminated, out.data()) != nullptr ? 0 : -1;
      }
    }) == 0;
  }

  ssize_t readlinkPath(std::string_view path, std::span<char> out) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path and readlink writes at most out.size() bytes")]] {
        return ::readlink(terminated, out.data(), out.size());
      }
    });
  }

  ssize_t readlinkAtPath(int directory, std::string_view path, std::span<char> out) noexcept {
    return withTerminatedPath(path, [&](const char* terminated) noexcept {
      [[tbc::unsafe("withTerminatedPath NUL-terminated the path and readlinkat writes at most out.size() bytes")]] {
        return ::readlinkat(directory, terminated, out.data(), out.size());
      }
    });
  }

}
