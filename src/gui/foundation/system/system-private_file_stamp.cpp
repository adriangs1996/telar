module telar.gui.foundation.system;

import std;
import telar.sys.posix;
import telar.base.ds;

namespace telar::gui::inline foundation::inline system {

  ds::Option<PrivateFileStamp> PrivateFileStamp::read(const char* path) noexcept {
    struct stat status{};
    [[tbc::unsafe("path is the C string this function takes, and lstat writes only status")]] const auto failed = ::lstat(path, &status) != 0;
    if (failed) {
      return {};
    }

#ifdef __APPLE__
    const auto modified = status.st_mtimespec;
    const auto changed = status.st_ctimespec;
#else
    const auto modified = status.st_mtim;
    const auto changed = status.st_ctim;
#endif

    return PrivateFileStamp{
        .device = static_cast<std::uint64_t>(status.st_dev),
        .inode = static_cast<std::uint64_t>(status.st_ino),
        .size = static_cast<std::uint64_t>(status.st_size),
        .links = static_cast<std::uint64_t>(status.st_nlink),
        .modified_seconds = modified.tv_sec,
        .modified_nanoseconds = modified.tv_nsec,
        .changed_seconds = changed.tv_sec,
        .changed_nanoseconds = changed.tv_nsec,
        .mode = static_cast<std::uint32_t>(status.st_mode),
        .owner = static_cast<std::uint32_t>(status.st_uid),
    };
  }

}
