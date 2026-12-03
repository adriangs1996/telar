module;
#include <cerrno>
#include <climits>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

module telar.sys.posix;

import std;

namespace telar::sys {

  namespace {

    // glibc's strerror_r returns the message, POSIX's writes it into the buffer and returns 0. Each
    // branch returns what the call gives, so the message borrows only the buffer it was handed.
    template <auto strerror>
    [[tbc::unsafe("strerror_r writes at most size bytes into buffer, the size errorText's caller gives for it")]] const char* textOf(int code, char* buffer, std::size_t size) noexcept {
      // strerror_r writes at most the size it is given.
#pragma clang unsafe_buffer_usage begin
      if constexpr (std::is_pointer_v<decltype(strerror(code, buffer, size))>) {
        return strerror(code, buffer, size);
      } else {
        return strerror(code, buffer, size) == 0 ? buffer : "Unknown error";
      }
#pragma clang unsafe_buffer_usage end
    }

  }

  [[tbc::unsafe("errno is the calling thread's own variable, whose address the C library's errno function returns, never null")]] int lastError() noexcept {
    return errno;
  }

  [[tbc::unsafe("errno is the calling thread's own variable, whose address the C library's errno function returns, never null")]] void setLastError(int code) noexcept {
    errno = code;
  }

  const char* errorText(int code, char* buffer, std::size_t size) noexcept {
    [[tbc::unsafe("textOf writes at most size bytes into buffer, which errorText's contract says holds them")]] {
      return textOf<::strerror_r>(code, buffer, size);
    }
  }

  const char* errorName(int code, const char* fallback) noexcept {
    switch (code) {
    case ENOENT:
      return "FileNotFound";
    case ECONNREFUSED:
      return "ConnectionRefused";
    case EACCES:
    case EPERM:
      return "AccessDenied";
    case ENOTDIR:
      return "NotDir";
    case ENAMETOOLONG:
      return "NameTooLong";
    case ELOOP:
      return "SymLinkLoop";
    case EEXIST:
      return "PathAlreadyExists";
    case ENOSPC:
      return "NoSpaceLeft";
    case EINVAL:
      return "InvalidArgument";
    case EIO:
      return "InputOutput";
    case ENOMEM:
    case ENOBUFS:
      return "SystemResources";
    case EBADF:
      return "InvalidDescriptor";
    default:
      return fallback;
    }
  }

  ssize_t read(int descriptor, std::span<std::uint8_t> buffer) noexcept {
    [[tbc::unsafe("read writes at most buffer.size() bytes into buffer")]] {
      return ::read(descriptor, buffer.data(), buffer.size());
    }
  }

  ssize_t read(int descriptor, std::span<char> buffer) noexcept {
    [[tbc::unsafe("read writes at most buffer.size() bytes into buffer")]] {
      return ::read(descriptor, buffer.data(), buffer.size());
    }
  }

  ssize_t read(int descriptor, std::span<std::byte> buffer) noexcept {
    [[tbc::unsafe("read writes at most buffer.size() bytes into buffer")]] {
      return ::read(descriptor, buffer.data(), buffer.size());
    }
  }

  ssize_t pread(int descriptor, std::span<std::uint8_t> buffer, off_t offset) noexcept {
    [[tbc::unsafe("pread writes at most buffer.size() bytes into buffer")]] {
      return ::pread(descriptor, buffer.data(), buffer.size(), offset);
    }
  }

  ssize_t pread(int descriptor, std::span<char> buffer, off_t offset) noexcept {
    [[tbc::unsafe("pread writes at most buffer.size() bytes into buffer")]] {
      return ::pread(descriptor, buffer.data(), buffer.size(), offset);
    }
  }

  ssize_t pread(int descriptor, std::span<std::byte> buffer, off_t offset) noexcept {
    [[tbc::unsafe("pread writes at most buffer.size() bytes into buffer")]] {
      return ::pread(descriptor, buffer.data(), buffer.size(), offset);
    }
  }

  ssize_t write(int descriptor, std::span<const std::uint8_t> bytes) noexcept {
    [[tbc::unsafe("write reads at most bytes.size() bytes of bytes")]] {
      return ::write(descriptor, bytes.data(), bytes.size());
    }
  }

  ssize_t write(int descriptor, std::span<const char> bytes) noexcept {
    [[tbc::unsafe("write reads at most bytes.size() bytes of bytes")]] {
      return ::write(descriptor, bytes.data(), bytes.size());
    }
  }

  ssize_t write(int descriptor, std::span<const std::byte> bytes) noexcept {
    [[tbc::unsafe("write reads at most bytes.size() bytes of bytes")]] {
      return ::write(descriptor, bytes.data(), bytes.size());
    }
  }

  ssize_t write(int descriptor, std::string_view text) noexcept {
    [[tbc::unsafe("write reads at most text.size() bytes of text")]] {
      return ::write(descriptor, text.data(), text.size());
    }
  }

  int poll(std::span<pollfd> entries, int timeout) noexcept {
    [[tbc::unsafe("poll reads and writes entries.size() pollfds of entries")]] {
      return ::poll(entries.data(), static_cast<nfds_t>(entries.size()), timeout);
    }
  }

  int fstat(int descriptor, struct stat& status) noexcept {
    [[tbc::unsafe("fstat fills status, the caller's struct stat")]] {
      return ::fstat(descriptor, &status);
    }
  }

  int flock(int descriptor, int operation) noexcept {
    [[tbc::unsafe("flock takes two integers and reads no memory")]] {
      return ::flock(descriptor, operation);
    }
  }

  bool isatty(int descriptor) noexcept {
    [[tbc::unsafe("isatty takes a descriptor and reads no memory")]] {
      return ::isatty(descriptor) != 0;
    }
  }

  int pipe(std::span<int, 2> descriptors) noexcept {
    [[tbc::unsafe("pipe writes two descriptors into the 2-element span")]] {
      return ::pipe(descriptors.data());
    }
  }

  int gethostname(std::span<char> name) noexcept {
    if (name.empty()) {
      setLastError(EINVAL);
      return -1;
    }

    [[tbc::unsafe("gethostname writes at most name.size() bytes into name, and the last byte is NUL-terminated")]] const int result = ::gethostname(name.data(), name.size());

    name.back() = '\0';
    return result;
  }
}
