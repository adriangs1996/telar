module telar.runtime.host.descriptor_path;

import telar.sys.posix;
#ifdef __APPLE__
import telar.sys.apple;
#endif

import telar.platform.error;
import telar.base.ds;

namespace telar::runtime {

  namespace {

    // The path the open file `descriptor` has now, written terminated into `path`; false, with
    // errno set, when the system cannot tell or the path does not fit.
    bool resolve(int descriptor, ds::Array<char, PATH_MAX>& path) noexcept {
#ifdef __APPLE__
      [[tbc::unsafe("F_GETPATH takes a buffer of MAXPATHLEN bytes, PATH_MAX on macOS, and path is an array of PATH_MAX")]] {
        return ::fcntl(descriptor, F_GETPATH, path.dataMut()) == 0; // NOLINT(cppcoreguidelines-pro-type-vararg): fcntl's C signature is variadic
      }
#elifdef __linux__
      // The prefix with its NUL, a sign and the digits10 + 1 digits of any int.
      ds::Array<char, sizeof("/proc/self/fd/") + std::numeric_limits<int>::digits10 + 2> link{};

      [[tbc::unsafe("snprintf writes at most link.size() bytes into link, sized for the prefix, any int and the NUL")]] {
        std::snprintf(link.dataMut(), link.size(), "/proc/self/fd/%d", descriptor);
      }

      [[tbc::unsafe("link is terminated by snprintf, and readlink writes at most path.size() bytes into path")]] const auto length = ::readlink(link.dataMut(), path.dataMut(), path.size());
      if (length <= 0) {
        return false;
      }

      if (static_cast<std::size_t>(length) >= path.size()) {
        sys::setLastError(ENAMETOOLONG);
        return false;
      }

      path.atMut(static_cast<std::size_t>(length)) = '\0';
      return true;
#else
      static_cast<void>(descriptor);
      static_cast<void>(path);
      sys::setLastError(ENOTSUP);
      return false;
#endif
    }

  }

  ds::Array<char, PATH_MAX> descriptorPath(int descriptor) {
    ds::Array<char, PATH_MAX> path{};
    if (!resolve(descriptor, path)) {
      throw SystemError{"Resolve open file path"};
    }

    return path;
  }

}
