module;
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>

module telar.sys.socket;

import std;

// The parentheses keep each name from expanding as the macro the body calls.
[[tbc::unsafe("CMSG_DATA's precondition: header lies within a control buffer, which the offset past its aligned size stays in or one past; the raw pointer it hands out is dereferenced only in the caller's unsafe region")]] unsigned char*(CMSG_DATA)(cmsghdr * header) noexcept {
  // The system macro offsets the header pointer.
#pragma clang unsafe_buffer_usage begin
  return CMSG_DATA(header);
#pragma clang unsafe_buffer_usage end
}

[[tbc::unsafe("CMSG_FIRSTHDR's precondition: message's control buffer is null or holds msg_controllen bytes, which the macro compares with a header's size; the raw pointer it hands out, or null, is dereferenced only in the caller's unsafe region")]] cmsghdr*(CMSG_FIRSTHDR)(msghdr * message) noexcept {
  return CMSG_FIRSTHDR(message);
}

// musl's macro compares a length with a pointer difference.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wsign-compare"

[[tbc::unsafe("CMSG_NXTHDR's precondition: header lies within message's control buffer of msg_controllen bytes, so the macro reads its length and offsets it within the buffer, or yields null past its end; the raw pointer is dereferenced only in the caller's unsafe region")]] cmsghdr*(CMSG_NXTHDR)(msghdr * message, cmsghdr* header) noexcept {
  // The system macro offsets the header pointer.
#pragma clang unsafe_buffer_usage begin
  return CMSG_NXTHDR(message, header);
#pragma clang unsafe_buffer_usage end
}

#pragma clang diagnostic pop

[[tbc::unsafe("every member of in6_addr's union is an array of integers over the same sixteen bytes, so the macro reads the address through any of them")]] bool(IN6_IS_ADDR_LINKLOCAL)(const in6_addr* address) noexcept {
  return IN6_IS_ADDR_LINKLOCAL(address);
}

[[tbc::unsafe("every member of in6_addr's union is an array of integers over the same sixteen bytes, so the macro reads the address through any of them")]] bool(IN6_IS_ADDR_MULTICAST)(const in6_addr* address) noexcept {
  return IN6_IS_ADDR_MULTICAST(address);
}

[[tbc::unsafe("the macro reads the address's bytes as four-byte integers, through in6_addr's union of integer arrays or a cast of their address that the union aligns and -fno-strict-aliasing lets alias")]] bool(IN6_IS_ADDR_UNSPECIFIED)(const in6_addr* address) noexcept {
  return IN6_IS_ADDR_UNSPECIFIED(address);
}

[[tbc::unsafe("the macro reads the address's bytes as four-byte integers, through in6_addr's union of integer arrays or a cast of their address that the union aligns and -fno-strict-aliasing lets alias, and __builtin_constant_p in its byte swap only asks the compiler whether a value is constant")]] bool(IN6_IS_ADDR_V4MAPPED)(const in6_addr* address) noexcept {
  return IN6_IS_ADDR_V4MAPPED(address);
}

namespace telar::sys {

  int socket(int domain, int type, int protocol) noexcept {
    [[tbc::unsafe("socket takes three integers and reads no memory")]] {
      return ::socket(domain, type, protocol);
    }
  }

  int listen(int descriptor, int backlog) noexcept {
    [[tbc::unsafe("listen takes two integers and reads no memory")]] {
      return ::listen(descriptor, backlog);
    }
  }

  int shutdown(int descriptor, int how) noexcept {
    [[tbc::unsafe("shutdown takes two integers and reads no memory")]] {
      return ::shutdown(descriptor, how);
    }
  }

  ssize_t send(int descriptor, std::span<const std::uint8_t> bytes, int flags) noexcept {
    [[tbc::unsafe("send reads at most bytes.size() bytes of bytes")]] {
      return ::send(descriptor, bytes.data(), bytes.size(), flags);
    }
  }

  ssize_t send(int descriptor, std::span<const std::byte> bytes, int flags) noexcept {
    [[tbc::unsafe("send reads at most bytes.size() bytes of bytes")]] {
      return ::send(descriptor, bytes.data(), bytes.size(), flags);
    }
  }

  ssize_t recv(int descriptor, std::span<std::uint8_t> buffer, int flags) noexcept {
    [[tbc::unsafe("recv writes at most buffer.size() bytes into buffer")]] {
      return ::recv(descriptor, buffer.data(), buffer.size(), flags);
    }
  }

  ssize_t recv(int descriptor, std::span<std::byte> buffer, int flags) noexcept {
    [[tbc::unsafe("recv writes at most buffer.size() bytes into buffer")]] {
      return ::recv(descriptor, buffer.data(), buffer.size(), flags);
    }
  }

  std::string_view formatAddress(in_addr address, std::span<char> buffer) noexcept {
    if (buffer.empty()) {
      return {};
    }

    [[tbc::unsafe("inet_ntop reads the in_addr and writes a NUL-terminated string of at most buffer.size() bytes")]] const auto* text = ::inet_ntop(AF_INET, &address, buffer.data(), static_cast<socklen_t>(buffer.size()));

    return text == nullptr ? std::string_view{} : std::string_view{text};
  }

  std::string_view formatAddress(in6_addr address, std::span<char> buffer) noexcept {
    if (buffer.empty()) {
      return {};
    }

    [[tbc::unsafe("inet_ntop reads the in6_addr and writes a NUL-terminated string of at most buffer.size() bytes")]] const auto* text = ::inet_ntop(AF_INET6, &address, buffer.data(), static_cast<socklen_t>(buffer.size()));

    return text == nullptr ? std::string_view{} : std::string_view{text};
  }

}
