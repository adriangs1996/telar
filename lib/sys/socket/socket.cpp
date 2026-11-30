module;
#include <netinet/in.h>
#include <sys/socket.h>

module telar.sys.socket;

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
