module telar.runtime.host.local_listener;

import std;
import telar.sys.socket;

import telar.platform.net;
import telar.platform.error;
import telar.platform.primitives;
import telar.platform.fs;
import telar.sys.posix;
import telar.base.ds;

namespace telar::runtime {

  namespace {

    // Only the owner may read or write the socket and its lock.
    constexpr mode_t owner_only_mode = 0600;
    // The permission bits of the group and of everyone else.
    constexpr mode_t shared_mode_bits = 0077;
    constexpr int listen_backlog = 32;

    [[tbc::unsafe("a sockaddr_un starts with the family the socket calls read first, and its callers pass sizeof(sockaddr_un) as the length")]] const sockaddr* genericAddress(const sockaddr_un& address) noexcept {
      return reinterpret_cast<const sockaddr*>(&address); // NOLINT(cppcoreguidelines-pro-type-reinterpret-cast): the socket API passes every address family as a sockaddr
    }

    // Whether accept found no connection to take yet. POSIX lets EWOULDBLOCK differ from EAGAIN,
    // though Linux and macOS spell one error twice.
    bool nothingPending(int error) noexcept {
      constexpr bool distinct_would_block = EWOULDBLOCK != EAGAIN;

      return error == EAGAIN || (distinct_would_block && error == EWOULDBLOCK) || error == EINTR;
    }

    // Whether accept failed for want of a descriptor or memory, which closing others gives back.
    bool exhausted(int error) noexcept {
      return error == EMFILE || error == ENFILE || error == ENOBUFS || error == ENOMEM;
    }

    constexpr auto exhausted_rest = std::chrono::milliseconds{100};

    // Readies an accepted connection for the event loop; false when its peer may not connect.
    bool admit(int connection, LocalPeerPolicy policy) {
      const auto peer = peerCredentials(connection);
      if (!peer || (peer->user != ::geteuid() && (policy != LocalPeerPolicy::same_user_or_root || peer->user != 0))) {
        return false;
      }

      setCloseOnExec(connection);
      setNonblocking(connection);
      try {
        suppressSocketSignals(connection);
      } catch (const SystemError& error) {
        // macOS takes no socket option on a connection whose peer closed before it was accepted,
        // though what the peer sent is still there to read: a helper that writes its capture and
        // goes. The connection keeps the SO_NOSIGPIPE it inherited from the listener, so it is
        // read, and a write to it fails with EPIPE.
        if (error.code() != EINVAL) {
          throw;
        }

        return socketSignalsSuppressed(connection);
      }

      return true;
    }

  }

  LocalListener::LocalListener(std::string_view path, ds::Function<void()> locked) {
    const auto separator = path.rfind('/');
    if (path.empty() || path.front() != '/' || path.size() >= path_.size() || separator == path.size() - 1) {
      throw SystemError{"invalid absolute runtime socket path", EINVAL};
    }

    std::ranges::copy(path, path_.viewMut().begin());
    const auto parent = openPrivateParent(path);

    constexpr std::string_view lock_suffix = ".lock";
    // Zeroed, so the path ends terminated.
    ds::Array<char, sizeof(sockaddr_un::sun_path) + lock_suffix.size() + 1> lock_path{};

    std::ranges::copy(path, lock_path.viewMut().begin());
    std::ranges::copy(lock_suffix, lock_path.viewMut().subspan(path.size()).begin());
    [[tbc::unsafe("lock_path is zeroed and longer than path and the suffix, so it ends with a NUL, and open with O_CREAT reads its mode argument")]] {
      lock_.reset(::open(lock_path.data(), combineFlags(O_RDWR, O_CREAT, O_CLOEXEC, O_NOFOLLOW), owner_only_mode)); // NOLINT(cppcoreguidelines-pro-type-vararg): open's C signature is variadic
    }

    struct stat lock_info{};
    [[tbc::unsafe("fstat fills lock_info, a local struct stat, from lock_, which is checked open first")]] const bool described = lock_ && ::fstat(lock_.get(), &lock_info) == 0;
    if (!described) {
      throw SystemError{"open runtime socket lock"};
    }

    if (!S_ISREG(lock_info.st_mode) || lock_info.st_uid != ::geteuid() || lock_info.st_nlink != 1 || (lock_info.st_mode & shared_mode_bits) != 0) {
      throw SystemError{"unsafe runtime socket lock", EACCES};
    }

    [[tbc::unsafe("flock takes the descriptor lock_ owns and a flag, and reads no memory")]] const bool owned = ::flock(lock_.get(), combineFlags(LOCK_EX, LOCK_NB)) == 0;
    if (!owned) {
      throw SystemError{"runtime is already running"};
    }

    if (locked) {
      locked();
    }

    sockaddr_un address{};

    address.sun_family = AF_UNIX;
    // The address is zeroed, so the path ends terminated.
    std::ranges::copy(path, std::span{address.sun_path}.begin());
    removeStaleSocket(address);
    [[tbc::unsafe("socket takes three integers and reads no memory")]] {
      socket_.reset(::socket(AF_UNIX, SOCK_STREAM, 0));
    }

    if (!socket_) {
      throw SystemError{"create runtime socket"};
    }

    setCloseOnExec(socket_.get());
    setNonblocking(socket_.get());
    // Each connection accepted inherits it from the listener on macOS, one whose peer has closed
    // among them, which takes no option of its own.
    suppressSocketSignals(socket_.get());
    [[tbc::unsafe("bind reads sizeof(address) bytes of address, a local sockaddr_un")]] const bool bound = ::bind(socket_.get(), genericAddress(address), sizeof(address)) == 0;
    if (!bound) {
      throw SystemError{"bind runtime socket"};
    }

    struct stat socket_info{};
    [[tbc::unsafe("path_ holds a path shorter than itself and starts zeroed, so it ends with a NUL; lstat fills socket_info, a local struct stat")]] const bool inspected = ::lstat(path_.data(), &socket_info) == 0;
    if (!inspected) {
      throw SystemError{"inspect runtime socket"};
    }

    device_ = socket_info.st_dev;
    inode_ = socket_info.st_ino;
    bound_ = true;

    [[tbc::unsafe("path_ ends with a NUL, the path being shorter than it, and listen reads no memory")]] const bool listening = ::chmod(path_.data(), owner_only_mode) == 0 && ::listen(socket_.get(), listen_backlog) == 0;
    if (!listening) {
      const int failure = sys::lastError();

      cleanup();
      throw SystemError{"listen on runtime socket", failure};
    }
  }

  void LocalListener::removeStaleSocket(const sockaddr_un& address) {
    struct stat existing{};
    [[tbc::unsafe("path_ ends with a NUL, the constructor's path being shorter than it, and lstat fills existing, a local struct stat")]] const bool inspected = ::lstat(path_.data(), &existing) == 0;
    if (!inspected) {
      if (sys::lastError() == ENOENT) {
        return;
      }

      throw SystemError{"inspect existing runtime socket"};
    }

    if (!S_ISSOCK(existing.st_mode) || existing.st_uid != ::geteuid()) {
      throw SystemError{"runtime endpoint is not an owned socket", EACCES};
    }

    [[tbc::unsafe("socket takes three integers and reads no memory")]] const FileDescriptor probe{::socket(AF_UNIX, SOCK_STREAM, 0)};
    if (!probe) {
      throw SystemError{"probe runtime socket"};
    }

    setNonblocking(probe.get());
    [[tbc::unsafe("connect reads sizeof(address) bytes of address, the caller's sockaddr_un")]] const bool connected = ::connect(probe.get(), genericAddress(address), sizeof(address)) == 0;
    if (connected || sys::lastError() != ECONNREFUSED) {
      throw SystemError{"runtime endpoint is in use", EADDRINUSE};
    }

    struct stat current{};
    [[tbc::unsafe("path_ ends with a NUL, and lstat fills current, a local struct stat")]] const bool reinspected = ::lstat(path_.data(), &current) == 0;
    if (!reinspected || current.st_dev != existing.st_dev || current.st_ino != existing.st_ino) {
      throw SystemError{"runtime endpoint changed during recovery", EAGAIN};
    }

    [[tbc::unsafe("path_ ends with a NUL, the constructor's path being shorter than it")]] const bool removed = ::unlink(path_.data()) == 0;
    if (!removed) {
      throw SystemError{"remove stale runtime socket"};
    }
  }

  LocalListener::~LocalListener() {
    cleanup();
  }

  void LocalListener::cleanup() noexcept {
    if (!bound_) {
      return;
    }

    struct stat current{};

    [[tbc::unsafe("path_ ends with a NUL, the constructor's path being shorter than it, and lstat fills current, a local struct stat")]] {
      if (::lstat(path_.data(), &current) == 0 && current.st_dev == device_ && current.st_ino == inode_) {
        ::unlink(path_.data());
      }
    }

    bound_ = false;
  }

  int LocalListener::descriptor() const noexcept {
    return socket_.get();
  }

  int LocalListener::waitDescriptor() const noexcept {
    if (resting_until_ != std::chrono::steady_clock::time_point{} && std::chrono::steady_clock::now() < resting_until_) {
      return -1;
    }

    return socket_.get();
  }

  FileDescriptor LocalListener::accept(LocalPeerPolicy policy) {
    [[tbc::unsafe("accept is given no address buffer, so it writes no memory")]] FileDescriptor connection{::accept(socket_.get(), nullptr, nullptr)};
    if (!connection) {
      const auto error = sys::lastError();
      if (nothingPending(error)) {
        return connection;
      }

      if (exhausted(error)) {
        resting_until_ = std::chrono::steady_clock::now() + exhausted_rest;
        return connection;
      }

      throw SystemError{"accept runtime client", error};
    }

    resting_until_ = {};

    if (!admit(connection.get(), policy)) {
      connection.reset();
    }

    return connection;
  }

  std::string_view LocalListener::path() const noexcept {
    return path_.data();
  }

}
